# Gateway

The gateway is the single entry point for Kramerius API traffic on `networking.api.host`.
It runs **OpenResty** (nginx + LuaJIT) and handles routing, bans, rate limits, download
quotas, optional response caching and the access log.

Per request, `ratelimiter.on_access` (access phase) checks the allowlist, then bans, then
matches a profile and a rule and charges the GCRA rate limit. The download quota is
charged in the header filter from `Content-Length`. `sticky_balancer` then picks the
kramerius-public (or curator) pod.

**Access control is runtime policy, not Helm values.** Profiles, rules, peak hours,
bans and the allowlist live in Redis (or, with the policy store, in PostgreSQL) and
change without a redeploy. The removed `rateLimits` / `downloadLimits` /
`rateLimitWhitelist` values fail the render.

## Where policy comes from

| | Legacy (default in 1.4.0) | Policy store (`gateway.policyStore.enabled`) |
|---|---|---|
| Source of truth | Redis `gw:state` | PostgreSQL `gateway` database |
| Edited with | `gateway-management-client` web UI and its Slack command | `gwctl`, Slack via `gateway-policy-service`, auto-ban |
| Gateway reads | `gw:version` → `gw:state` | `gw:snapshot:version` → `gw:snapshot` |
| Bans | IP/CIDR, always 403 | IP/CIDR or header fingerprint; operator or automatic; ban or throttle |
| Allowlist | none | CIDRs and fingerprints that skip bans and limits |
| Audit | `gw:removed_bans` | `audit` table, soft-revoked bans |

The gateway polls every `gateway.pollIntervalSeconds` (default 5) and re-reads the
policy only when the version changes. It never connects to PostgreSQL. If Redis or the
publisher is down it keeps enforcing the policy it last loaded; before the first load it
lets traffic through.

The management client is **legacy**: it stays in 1.4.0 as the rollback path for the
policy store and is planned for removal in 1.5.0. `gateway.managementClient.enabled` and
`gateway.policyStore.enabled` cannot both be true.

## Access control model

Both sources describe the same model:

- **Profiles** are an ordered list; the first one that matches names the client. A
  profile matches on any combination of `ip` (one IP or CIDR), `username`, `headers`
  (exact values) and, with the policy store only, `hdr_fp` (header fingerprint); every
  attribute set must match. A profile with none set matches nothing.
- **Rules** carry endpoint templates, a request limit (`rl_window`, `rl_peak`, `rl_off`)
  and a download quota (`dl_window`, `dl_peak`, `dl_off`). A rule that references
  profiles applies to them; a rule with no profile references is **global**.
- **Matching:** the gateway looks for the first rule of the client's profile whose
  endpoints match the path, then falls back to the first matching global rule. Rules are
  tried in their configured order; an empty endpoint list matches every path. If no rule
  matches, the request is not limited.
- **Identity:** the counter key is the profile name, or the client IP when no profile
  matched, combined with the matched endpoint template. Everyone in one profile shares
  one bucket.
- **Peak hours** (`peak.from`–`peak.to`, gateway local hour) choose `*_peak` over `*_off`.
- **Burst:** `gateway.rateLimiting.rlBurst` / `dlBurst` (default `0.5`) let a client use
  that fraction of a window at once before the sustained rate applies.

Endpoint templates match the whole path; `{name}` matches exactly one segment:

| Template | Matches | Does not match |
|---|---|---|
| `/search/api/client/v7.0/search` | that path only | `/search/api/client/v7.0/search/x` |
| `/search/iiif/{pid}/info.json` | `/search/iiif/uuid:1/info.json` | `/search/iiif/a/b/info.json` |

`files/gateway/endpoints.txt` lists the templates the management UI offers.

## Bans

Bans are checked after the allowlist and before profile matching. Expiry is applied by
the gateway on every poll, so a ban ends at most one poll interval after its
`expires_at`, whether or not the client or publisher runs. A ban whose `expires_at`
cannot be parsed stays in force and logs a warning.

- **Legacy:** IP/CIDR bans with `target`, `reason`, `banned_at` and `expires_at`
  (absent = permanent), answered with 403. The management client moves expired bans to
  `gw:removed_bans` on its next save.
- **Policy store:** rows in the `bans` table, targeting a CIDR or a 32-hex header
  fingerprint, with `source` (`operator` or `auto`) and `kind` (`ban` or `throttle`).
  - Operator bans return 403 and win over automatic decisions for the same target.
  - Automatic `ban`: 429 with the normal 429 body, a temporary-restriction notice and
    `Retry-After` set to the remaining lifetime; logged as `actor=autoban`.
  - Automatic `throttle` (fingerprints): its own GCRA bucket (`gateway.autoBan.throttle`)
    on top of the normal rules; logged as `actor=autoban-throttle`.

`gateway.bans.defaultTtl` (default `24h`) is the lifetime of a Slack ban given without
one, in both modes.

## PostgreSQL policy store

The optional policy store keeps editable policy and its audit history in the
`gateway` PostgreSQL role. A small `gateway-policy-service` pod applies the
schema migration, handles Slack commands, and publishes the compiled policy
snapshot to Redis. OpenResty polls `gw:snapshot` and
`gw:snapshot:version`; it never connects to PostgreSQL. If PostgreSQL becomes
unavailable, the gateway continues enforcing the last snapshot while the
policy service becomes unready.

Enable it with `gateway.policyStore.enabled: true`. This setting creates the
`gateway` database role and replaces the management client at runtime. The two
flags cannot both be enabled.

| Value | Default | Purpose |
|---|---:|---|
| `gateway.policyStore.enabled` | `false` | Enable the database-backed publisher and `gw:snapshot` reader |
| `gateway.policyStore.database.provision` | `false` | Create the policy database before `enabled`, for the `gw:state` import |
| `gateway.policyStore.database.existingSecret` | `""` | Existing database Secret with `username` and `password` keys |
| `gateway.policyStore.publishIntervalSeconds` | `5` | Snapshot compile and publish interval |
| `gateway.image.policy.repository` | `kramerius-gateway-policy` | Policy CLI and service image repository |
| `gateway.image.policy.tag` | `""` | Empty uses `.Chart.Version` |
| `gateway.image.policy.pullPolicy` | `IfNotPresent` | Image pull policy |
| `gateway.image.policy.pullSecret` | `""` | Optional registry Secret |
| `gateway.bans.defaultTtl` | `24h` | Default Slack ban lifetime |

Operator policy edits use `gwctl` against PostgreSQL. Forward the generated
read-write service, then use the package image as a one-shot CLI:

```sh
kubectl -n kramerius port-forward svc/gateway-db-rw 15432:5432
docker run --rm -e GWCTL_DATABASE_URL='postgresql://gateway:<password>@host.docker.internal:15432/gateway' \
  registry.example.com/kramerius-gateway-policy:1.4.0 export
```

`gwctl apply -f policy.yaml`, `gwctl ban add|list|history|revoke`,
`gwctl allow add|list|remove`, `gwctl profile move ...`, and `gwctl publish --force`
use the same connection. See [`files/gateway/policy/README.md`](../../files/gateway/policy/README.md).

### Migrating from `gw:state`

The one-time migration from `gw:state` is explicit and never runs during an
upgrade. Keep `gateway.policyStore.enabled: false` until it is done: enabling
it first would publish an empty policy that the gateway then enforces.

1. Set `gateway.policyStore.database.provision: true` and upgrade. This creates
   the `gateway` database while the gateway still reads `gw:state` and the
   management client keeps running.
2. From an operator workstation with `kubectl` and either local `gwctl` or
   Docker available, run the wrapper. It creates the schema, then imports:

```sh
GATEWAY_DB_PASSWORD='<gateway role password>' \
  files/gateway/migrate-gw-state.sh kramerius <release> --image \
  registry.example.com/kramerius-gateway-policy:1.4.0
```

It port-forwards the `gateway-db-rw` and `gateway-redis` Services in that
namespace, asks before
importing, then prints a normalized legacy/compiled comparison and profile
order on both sides. Review the order and rule fields before changing values.
Use `--yes` only for an explicitly reviewed scripted run; `--direct` skips
port-forwarding and uses `GWCTL_DATABASE_URL` and `GWCTL_REDIS_URL` as set,
which is how to reach a `pg` or `external` database. The wrapper leaves
`gw:state` untouched.

3. After a successful review, set `gateway.policyStore.enabled: true`, set
   `gateway.managementClient.enabled: false`, and upgrade.

To roll back, set `enabled` back to `false` and restore the old management
client setting; the legacy Redis state remains available. Keep `provision:
true` while rolled back: with both switches off the chart stops rendering the
`gateway-db` Cluster, and Helm deletes it together with the imported policy.

### Slack route

Set `gateway.slack.enabled: true`, configure its signing secret (directly or
through `gateway.slack.existingSecret`), and set `networking.slack.host` plus
`networking.slack.tlsSecretName`. The chart exposes only the exact
`POST /slack/commands` path on that host. Optional team and user allow-lists
are `gateway.slack.allowedTeams` and `gateway.slack.allowedUsers`. Commands are
`ban <CIDR> [duration] <reason>`, `unban <CIDR>` and `status`. Slack ban
records are audited with `actor = slack:<team>/<user>` and use
`gateway.bans.defaultTtl` when no duration is supplied.

## Legacy management client

A Bottle app (`files/gateway/management.py`) behind the `gateway-management-client`
Service on `gateway.managementClient.port` (default 8080), exposed on
`networking.gatewayManager.host`. It is off by default.

- **Web UI** at `/`: peak hours, profiles (with order), rules and bans. Form posts go to
  `/ui/...`. The app has **no authentication of its own**: protect the host with
  ingress annotations (an OIDC proxy or an IP allowlist).
- **Slack** at `POST /slack/commands`, verified with
  `gateway.managementClient.slack.signingSecret` and optionally restricted by
  `allowedTeams` / `allowedUsers`. Commands: `ban <ip> [duration] <reason>` (`30m`,
  `24h`, `7d`, `permanent`; default `gateway.bans.defaultTtl`), `unban <ip>`, `bans`,
  `limits`, `peak`, `help`.
- `gateway.managementApi.secret` is still injected as `MANAGEMENT_API_SECRET` but
  nothing reads it; there is no JSON API.
- `gateway.managementClient.persistence.*` is not used; all state is in Redis.

Python dependencies are installed when the container starts (`pip install redis`); the
app, its templates and the vendored `bottle.py` come from ConfigMaps.

## Multiple replicas and GCRA peer sync

Gateway replicas can be increased above one. Each pod keeps request-rate and download GCRA state in
its own shared dictionaries; workers send allowed charges to peer pods every `syncIntervalSeconds`.
The peers Service is headless and exposes only the internal sync port. Header fingerprints, profile
matching and allowlist decisions are evaluated locally from the loaded policy; only charges are
replicated. A single replica discovers no peers and sends no sync requests.

| Value | Default | Description |
|---|---:|---|
| `gateway.replicas` | `1` | Gateway pod count. |
| `gateway.peerSync.syncIntervalSeconds` | `2` | Charge push interval. |
| `gateway.peerSync.peerRefreshSeconds` | `5` | Headless Service DNS refresh interval. |
| `gateway.peerSync.maxBatchKeys` | `5000` | Maximum keys in each sync request. |
| `gateway.peerSync.maxPendingKeys` | `20000` | Per-peer pending key cap; oldest charges are dropped beyond it. |
| `gateway.podDisruptionBudget.minAvailable` | `1` | Minimum available pods during voluntary disruption; applies only above one replica. |

Port 8081 has a separate sync server and health endpoint and is not published by the
public Service. Sync has bounded but non-zero error: clients spread across replicas can
exceed a limit by up to one sync interval; unsent worker charges can be lost on exit;
retry after a lost response may double-charge; and merging after an idle period can be
marginally stricter.

The ingress controller's source-IP affinity (`networking.api.clientAffinity`, see
[`../networking/README.md`](../networking/README.md#client-affinity)) keeps a client on
one gateway pod, which narrows that error. Peer sync keeps limits correct without it,
within the sync interval.

## Routing

**Backend selection.** Paths starting with `gateway.curatorPathPrefix` go to
**kramerius-curator**; all other requests go to **kramerius-public**. Rate limits and
download quotas apply to both.

```yaml
gateway:
  curatorPathPrefix: "/search/api/admin/"
```

**Pod selection.** `sticky_balancer` resolves the backend's headless Service every
`gateway.sessionAffinity.refreshIntervalSeconds` and picks a pod by rendezvous
(highest-random-weight) hashing on the client IP. One client keeps reaching the same
Kramerius pod; adding or removing a pod only moves the clients of that pod. A failed
connection is retried on the next-ranked pod. `gateway.sessionAffinity.enabled: false`
switches to round-robin across the pods.

**kramerius-agents** — with `agents.enabled`, the MCP endpoint and the agent documents (`/mcp`, `/llms.txt`, `/agents/`, `/openapi.json` and the two `openapi.json`/`swagger.json` paths agents guess under `/search/api/client/v7.0/`) are served by the gateway pod or sent to the `kramerius-agents` Service, through the same rate limits and access logs. See [`../agents/README.md`](../agents/README.md).

Process-manager, admin-client, the management client and HyperDX have their own hosts
and do not pass through the gateway; see [`../networking/README.md`](../networking/README.md).

## Configuration

### Access logs (ClickStack)

With `observability.enabled=true`, the gateway writes JSON access lines to a file in a per-pod `emptyDir` and its Vector sidecar sends them to ClickHouse. With observability disabled, nginx writes JSON access logs to stdout for an external collector.

### Terms of Service Link

```yaml
gateway:
  termsOfServiceUrl: "https://www.mzk.cz/podminky-uziti"
```

When set, every response on the API host carries
`Link: <https://www.mzk.cz/podminky-uziti>; rel="terms-of-service"` ([RFC 6903](https://www.rfc-editor.org/rfc/rfc6903)):
proxied, cached and gateway-generated ones (429, 502, 504) alike. API clients never
see the web client's consent dialog; the header tells them which terms apply. It is
added in the server-level `header_filter_by_lua_block`, not with `add_header`, which a
location with its own `add_header` (the `proxy_cache` locations) would drop. A Link
header from the upstream stays, and the same value is not added twice
(kramerius-agents sends it too). The URL must be http(s) without spaces, quotes or
angle brackets; anything else fails the render. Empty (default): no header.

### Response Caching

Gateway response caching is optional and configured through `gateway.caching.*`.
Caching decisions are made in OpenResty access phase (after limit checks), and
rules are matched by `pathTemplates` (same one-segment placeholder semantics
as other gateway path matching).

Supported cache backends:

- `proxy_cache` — nginx disk-backed cache (persistent only for pod lifetime)
- `lua_shared_dict` — in-memory cache in OpenResty shared dicts

#### How rule matching works

For each request:

1. Caching is skipped unless `gateway.caching.enabled=true`.
2. Request method must be in `gateway.caching.methods` (default `GET`, `HEAD`).
3. First matching rule by `pathTemplates` wins.
4. A per-user request — one carrying `Authorization` or `CDK-TOKEN-PARAMETERS`,
   from which Kramerius resolves the user and their licences — skips the rule
   entirely unless the rule has `shared: true`. The cache key holds no user, so
   without this one caller's response would be served to the next.
5. Backend behavior depends on `cacheType`:
   - `lua_shared_dict`: try memory hit; on miss, response may be stored in body filter.
   - `proxy_cache`: request is internally rerouted to generated `@gw_cache_*`
     location with nginx `proxy_cache`.

#### Key settings

| Key | Meaning |
|---|---|
| `gateway.caching.memory.maxEntryBytes` | Max body size stored in memory cache |
| `gateway.caching.memory.dictSize` | Body dict size for in-memory cache |
| `gateway.caching.memory.metaDictSize` | Metadata dict size (`hits`, timestamps) |
| `gateway.caching.proxyCache.inactive` | Nginx disk cache inactive retention |
| `gateway.caching.disk.emptyDirSizeLimit` | Pod disk budget for `proxy_cache` |
| `gateway.caching.rules[].minHits` | Minimum hits before storing response |
| `gateway.caching.rules[].ttl` | Cache TTL in seconds |
| `gateway.caching.rules[].cacheType` | `proxy_cache` or `lua_shared_dict` |
| `gateway.caching.rules[].shared` | `true`: one cache for every caller, logged in or not. Default `false`: per-user requests bypass the rule |

#### Example

```yaml
gateway:
  caching:
    enabled: true
    methods: [GET, HEAD]
    memory:
      dictSize: 64m
      metaDictSize: 8m
      maxEntryBytes: 2097152
    proxyCache:
      inactive: 7d
    disk:
      emptyDirSizeLimit: 8Gi
    rules:
      - pathTemplates:
          - "/search/api/{version}/search"
        cacheType: lua_shared_dict
        ttl: 60
        minHits: 2
      - pathTemplates:
          - "/search/img/{path}"
        cacheType: proxy_cache
        ttl: 86400
        minHits: 2
        keysZone: 32m
        maxSize: 2g
```

Notes:

- Cache key includes `method + host + full request URI` (including query string).
- `lua_shared_dict` is best for small hot responses; `proxy_cache` is better for
  larger/static responses.
- Cache entries are pod-local; each gateway replica fills its own cache.

### User Resolution

When a profile uses `username`, the gateway inspects `Authorization: Bearer <token>` and calls Kramerius at the fixed endpoint `http://kramerius-public:8080/search/api/client/v7.0/user`. The `uid` field from the JSON response is used as the username. Resolved usernames are cached in-memory (Lua shared dict) for `cacheTtlSeconds` (default 5 minutes) and are not persisted across restarts.

The lookup is a blocking HTTP call to Kramerius per uncached token (worst case `dnsTimeoutMs × dnsRetrans` plus `socketTimeoutMs`), so the gateway makes it only while at least one profile has a `username`.

```yaml
gateway:
  userResolution:
    enabled: false
    cacheTtlSeconds: 300     # 0 = no caching; cache resets on pod restart
```

### Error Pages

When a request is blocked by a rate limit or download quota, the gateway returns HTTP 429. Both conditions share the same response template. The body is assembled from placeholders at runtime:

```
{title}

{generic message — rate limit or download quota exceeded}

{error429Info}

{limits table}

{retry-after — how long until the window resets}

{API usage examples — bash and Python snippets showing how to detect 429 and back off}
```

The title is chosen at random from `gateway-openresty-errors` key `429.titles` (one title per line). The body template with placeholders is stored in key `429.body`.

`error429Info` provides per-deployment informational text (e.g. contact details). `error429IncludeLimits` controls whether the limits table is included in the response.

Automatic policy decisions are enforced from the compiled policy snapshot. An active
`source: auto, kind: ban` decision returns this same 429 response with `Retry-After`
set to its remaining lifetime and a temporary restriction notice. Operator bans
remain 403. A `source: auto, kind: throttle` fingerprint decision applies its own
GCRA request limit, shared between replicas through peer sync. Its response is 429
when the limit is reached.

| Value | Default | Description |
|---|---:|---|
| `gateway.autoBan.throttle.maxRequests` | `30` | Requests allowed per throttled fingerprint in the configured window |
| `gateway.autoBan.throttle.windowSeconds` | `60` | Window for the fingerprint throttle |

These settings affect active throttle decisions published by the policy store;
they do not create decisions. Automatic bans require an expiry for a meaningful
`Retry-After`; malformed or absent expiries remain enforced fail-closed and use a
60-second response hint.

### Automatic ban detection

The opt-in `autoban` CronJob compares completed access-log windows for clients that
continue at the same rate after receiving 429 responses. It groups by the limiter
identity (`actor` when present, otherwise `rl_client`) and writes `/32` client-IP
targets. Private addresses are excluded again by `gwctl`, and the policy-store
allowlist is checked before any decision. Two optional fingerprint triggers use the
detection queries of the same name: `cohort` creates `throttle` decisions for header cohorts
and never bans one, and `fleet` creates `ban` decisions for foreign fleets, whose fingerprints
no local visitor shares (429 with `Retry-After` until expiry).

The first detection in `repeatWindow` is recorded and notified without enforcement;
in `enforce` mode the record is an already expired `source=auto` ban, so the next
detection (one run later) takes the first enforcing ladder step. Later detections follow
`ladder`, capped by `maxTtl`. `dryrun` writes nothing to the policy database, so every
dry-run decision shows step 0 and the ladder cannot be previewed there. `maxDecisionsPerRun`,
`maxTargetsActive`, and `killSwitch` stop enforcement when their safety limit is
reached. Every candidate, including dry-run and skipped candidates, is recorded
in ClickHouse `default.gw_decisions` with its evidence and rerunnable SQL.

Automatic decisions require both `gateway.policyStore.enabled` and
`observability.detection.enabled`. The detector uses the `detector` ClickHouse
credential and writes only the audit table; `gateway_autoban` is a restricted
PostgreSQL login. On CNPG the chart declares it as a managed role of `gateway-db`
(no superuser, createdb, createrole, replication, bypassrls or inherit; login only with
auto-ban on), because the database owner is not a superuser and cannot create it; the
policy service migration checks those attributes and grants it SELECT on bans,
allowlist and schema_version and INSERT on bans and audit. With a superuser owner (`pg`
mode) the migration creates the role itself. Set a month aside in
`dryrun`, review the target and TTL distribution in `gw_decisions`, then switch to
`enforce` with a conservative decision cap.

| Value | Default | Description |
|---|---:|---|
| `gateway.autoBan.enabled` | `false` | Render the detector CronJob, audit table and restricted credentials. |
| `gateway.autoBan.mode` | `dryrun` | `dryrun` records and notifies; `enforce` writes temporary policy decisions. |
| `gateway.autoBan.schedule` | `*/5 * * * *` | Cron schedule; leave enough time for the 240-second job deadline. |
| `gateway.autoBan.trigger.min429` | `100` | Minimum 429 responses in each qualifying window. |
| `gateway.autoBan.trigger.backoffRatio` | `0.8` | Minimum post-429/pre-429 request-rate ratio. |
| `gateway.autoBan.trigger.windowMinutes` | `5` | Length of each access-log comparison window. |
| `gateway.autoBan.trigger.sustainedWindows` | `3` | Consecutive qualifying windows required. |
| `gateway.autoBan.repeatWindow` | `24h` | History interval used to choose the escalation step. |
| `gateway.autoBan.ladder` | `[0, 1h, 6h, 24h]` | Step 0 records only; later steps define temporary TTLs. |
| `gateway.autoBan.maxTtl` | `24h` | Hard maximum TTL even if a ladder step is longer. |
| `gateway.autoBan.maxDecisionsPerRun` | `20` | Run fuse; exceeding it enforces nothing in that run. |
| `gateway.autoBan.maxTargetsActive` | `500` | Maximum active automatic targets. |
| `gateway.autoBan.killSwitch` | `false` | When true, skips enforcement. |
| `gateway.autoBan.password` | `""` | Required password for `gateway_autoban` unless `existingSecret` is set. |
| `gateway.autoBan.existingSecret` | `""` | Existing Secret with a `password` key for the restricted writer. With `gateway-db` on CNPG it must be `kubernetes.io/basic-auth` with `username: gateway_autoban`, because CNPG sets the role password from it. |
| `gateway.autoBan.triggers.cohort.enabled` | `false` | Also evaluate header fingerprints for throttling. Requires `observability.detection.detectors.headerCohort.enabled`. |
| `gateway.autoBan.triggers.fleet.enabled` | `false` | Also ban foreign-fleet fingerprints. Requires `observability.detection.detectors.foreignFleet.enabled`. |

```yaml
gateway:
  error429Info: ""               # e.g. "Contact support@example.com to request higher limits."
  error429IncludeLimits: true    # include current limit values in 429 response body
```

### Proxy Timeouts

```yaml
gateway:
  proxy:
    connectTimeout: 10s
    sendTimeout: 120s
    readTimeout: 120s
```

### Trusted Proxies

Client IPs are resolved from `X-Forwarded-For` by walking the header right-to-left and skipping any IP within `trustedProxyCidrs`. The first non-trusted IP is treated as the real client IP.

```yaml
gateway:
  trustedProxyCidrs:
    - 10.0.0.0/8
    - 172.16.0.0/12
    - 192.168.0.0/16
```

### Access Log Fingerprint

Every access-log row carries the client's header fingerprint (`header_names`,
`hdr_fp`, `Accept*`, `Sec-CH-UA*`, `Sec-Fetch-*`, `X-Forwarded-For`, whether a
cookie was sent), computed in the access phase by
`gateway_common.set_header_fingerprint`, so rejected requests have it too. What
it is for and how to query it: [`../observability/README.md`](../observability/README.md#finding-botnets).

```yaml
gateway:
  accessLog:
    extraHeaders: [dnt, from, sec-gpc]   # logged into extra_headers (a Map)
    fingerprintIgnoreHeaders:            # headers your ingress adds; trailing * = prefix
      - host
      - x-forwarded-*
      # ...see values.yaml for the default list
```

| Key | Default | Description |
|---|---|---|
| `gateway.accessLog.extraHeaders` | `[]` | More request headers to log. Names are lower-cased; `authorization`, `proxy-authorization`, `cookie`, `cdk-token-parameters` and `x-kramerius-client-token` fail the render |
| `gateway.accessLog.fingerprintIgnoreHeaders` | ingress and tracing headers | Left out of `header_names` and `hdr_fp`. If your ingress or load balancer adds other headers, add them, or every client's fingerprint includes them |

### CDK reader IPs

Readers who come through Kramerius CDK all connect from the CDK server, so without help they share one rate-limit identity (usually a profile such as "Internal Network"). CDK forwards each reader's address in the `CDK-TOKEN-PARAMETERS` header as `…|header_ip_address=<ip>|…`; the gateway uses that address for rate limiting instead.

- **Trust rule.** The header is read only when the connecting address (`$remote_addr` after `real_ip`) is inside `trustedProxyCidrs`. From any other address it is ignored, so a client cannot pick a fresh identity per request. The value must be a literal IPv4 or IPv6 address; if it lists several, the first is used. Anything else falls back to the connecting address.
- **What uses it.** Ban check, profile matching, the rate key and the download key. Backend pinning (session affinity) still uses the connecting address.
- **CDK's own traffic.** Harvest and indexing requests carry no reader IP and keep the CDK server's identity, normally the internal profile.
- **IPv6 readers** are counted per address, but CIDR matching in bans and profile IPs (`ip_in_cidrs`) covers IPv4 only, so an IPv6 reader matches no CIDR ban or IP profile.
- **Capacity.** Anonymous CDK readers carry no reader IP (Kramerius sends `CDK-TOKEN-PARAMETERS` only for logged-in readers), so all of them share the CDK server's identity, and a crawl of the CDK site arrives as CDK traffic. A CDK passes a 429 through to its reader for that request; it does not reharvest or delete anything. Give the CDK its own profile and rule in the policy, so a surge through it is limited instead of competing with every other internal client in the "Internal Network" bucket (a profile matches only when all its conditions do; the rate key is the profile name):

  ```yaml
  # gwctl export > policy.yaml, add these, then gwctl diff -f policy.yaml && gwctl apply -f policy.yaml
  profiles:
    - name: CDK                          # before the profile covering the CDK addresses
      ip: 10.0.0.0/8
      headers: {User-Agent: CDK/1.0}
  rules:
    - name: CDK                          # before the Default rules
      profile_refs: [CDK]
      endpoints: []
      rl_window: 60
      rl_peak: 3000                      # MZK, December 2026: normal days peak below 2,700
      rl_off: 3000
      dl_window: 60
      dl_peak: 1073741824
      dl_off: 5368709120
  ```
- **Logs.** Every access-log row has `rl_client`: the address used for rate limiting. It is empty for rows that skip rate limiting (internal sub-requests, config not loaded yet). In ClickHouse, CDK readers are rows where `rl_client != remote_addr`.

On upgrade, the `clickhouse-maintenance` hook adds the `rl_client` column to existing tables (`ADD COLUMN IF NOT EXISTS`); no manual step is needed.

## Kubernetes Resources

| Resource | Name | Rendered when / notes |
|---|---|---|
| Deployment | `gateway-openresty` | always; `gateway.replicas` (default 1), OpenResty + Vector sidecar with observability |
| Service | `gateway-openresty` | ClusterIP, port 80 |
| Service | `gateway-openresty-peers` | headless, port 8081 (peer sync) |
| PodDisruptionBudget | `gateway-openresty` | `gateway.replicas > 1` |
| ConfigMap | `gateway-openresty-nginx` | `nginx.conf` including shared dict declarations |
| ConfigMap | `gateway-openresty-lua` | Lua modules and the rendered `ratelimit_config.lua` / cache config |
| ConfigMap | `gateway-openresty-errors` | 429 body template and line-delimited titles |
| Deployment, Service | `gateway-redis` | always; ClusterIP port 6379 |
| ConfigMap | `gateway-redis-config` | `redis.conf` (RDB + AOF, optional `requirepass`) and `start.sh` |
| PersistentVolumeClaim | `gateway-redis-data` | Redis data, ReadWriteOnce |
| Deployment, Service | `gateway-management-client` | `gateway.managementClient.enabled` (legacy) |
| ConfigMaps | `gateway-management-client-app`, `gateway-management-client-vendor` | same; `management.py`, `dashboard.html`, `dashboard.css`, `water.css`, `endpoints.txt`, and `bottle.py` |
| Deployment, Service | `gateway-policy-service` | `gateway.policyStore.enabled`; port 8080 |
| CNPG Cluster | `gateway-db` | `policyStore.enabled` or `policyStore.database.provision` (see [database](../database/README.md)) |
| CronJob, ConfigMap | `autoban` | `gateway.autoBan.enabled` (templates under `templates/observability/`) |
| Secret | `gateway-autoban`: restricted `gateway_autoban` credential | `gateway.autoBan.enabled` without `existingSecret` |
| Secret | `gateway-autoban-login`: the same credential as basic-auth, for the CNPG managed role | as above, with `gateway-db` on CNPG |

Redis keeps everything the legacy client and the publisher write. It runs RDB snapshots
plus AOF (`appendfsync everysec`), so at most about a second of changes is lost on an
unclean stop. Rate and download counters are not in Redis: they live in Lua shared
dicts, reset on pod restart, and are synced between replicas. The username cache is
pod-local.

## Resource Requests / Limits

| Container | CPU request / limit | Memory request / limit | Values |
|---|---|---|---|
| OpenResty | `100m` / `1000m` | `128Mi` / `512Mi` | `gateway.resources` |
| Redis | `50m` / `200m` | `64Mi` / `128Mi` | `gateway.redis.resources` |
| Management client | `50m` / `200m` | `128Mi` / `256Mi` | `gateway.managementClient.resources` |

OpenResty memory is dominated by the Lua shared dicts (`gateway.luaSharedDict`:
`rateLimit` 32 MB + `downloadQuota` 64 MB + `rateMisc` 1 MB ≈ 97 MB, plus the cache dicts
when `caching` uses `lua_shared_dict`).

## Dependencies

| Component | How |
|---|---|
| **kramerius-public** | Upstream for every API path outside `curatorPathPrefix`; pods found through its headless Service |
| **kramerius-curator** | Upstream for paths matching `curatorPathPrefix` |
| **kramerius-agents** | Upstream for `/mcp` when `agents.enabled` |
| **gateway-redis** | Policy (`gw:state` or `gw:snapshot`) |
| **Ingress / Gateway API** | Sends traffic to the `gateway-openresty` Service; forwards `X-Forwarded-For` |
| **kube-dns** | Backend pod and peer discovery, username-lookup host |
| **ClickHouse** | Access logs through the Vector sidecar, when `observability.enabled` |

## Notes

### Health probes and node failure

The Deployment probes `GET /_gw/healthz`, which returns a fixed response immediately without
consulting Redis or an upstream. It bypasses access-phase Lua and access logging, and is not
restricted by `gateway.trustedProxyCidrs`. Readiness runs every 2 s; liveness every 10 s,
restarting the container after 60 seconds of consecutive failures.

| Value | Default | Meaning |
|---|---:|---|
| `gateway.nodeFailureTolerationSeconds` | `30` | Delay before Kubernetes evicts a gateway pod on an unreachable or not-ready node for replacement |

- The gateway does **not** perform TLS — TLS is terminated at the Ingress or Gateway API controller.
- The pod restarts on `helm upgrade` when gateway values, the files under `files/gateway/` it mounts (`nginx.conf`, Lua, error pages) or the Vector pipeline change.
- Rollouts use RollingUpdate with `maxSurge: 1, maxUnavailable: 0`, the probes above, a 5 s `preStop` delay, and graceful nginx shutdown (`QUIT`), so in-flight requests finish.
- With observability enabled, a gateway init container downloads the DB-IP GeoIP and ASN MMDBs into a per-pod `emptyDir`. Downloads are attempted at each pod start; failure does not block the gateway and GeoIP fields remain empty. If a database is absent, Vector starts with a rendered fallback pipeline that omits its table lookups. DB-IP publishes monthly. The former `vector-data` PVC is deleted on upgrade; it held only these MMDBs, which are downloaded again. Vector checkpoints are per-pod and its sink buffer is in memory.
- Vector is restarted inside its container when it exits, so a Vector failure never makes the gateway pod NotReady. Look for `vector exited with code` in the `vector` container log; the container restart count stays 0.
- Charts up to 1.3.3 kept a disk buffer on the shared PVC; two overlapping pods corrupted it (Vector panics with `skipping more than 2^64 events`). On those versions restart the gateway by scaling to 0 and back to 1, never with `kubectl rollout restart`. Recovery: scale to 0, delete `buffer/` on the PVC, scale to 1. After upgrading to 1.3.4 the leftover `buffer/` and `nginx_access/` directories became unused; the 1.4.0 upgrade removes that PVC after re-downloading its only remaining data, the GeoIP MMDBs.
- The `curatorPathPrefix` must match the path prefix known to the Kramerius Curator application. Changing it requires redeployment of both gateway and curator.
- `keepaliveRequests: 10000` caps memory growth in long-lived Lua contexts on busy connections.
