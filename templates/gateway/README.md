# Gateway

## Multiple replicas and GCRA peer sync

Client affinity uses rendezvous (highest-random-weight) hashing, so adding or
removing a gateway replica remaps only the clients assigned to that replica.
It is controlled by `gateway.sessionAffinity.enabled`.

Gateway replicas can be increased above one. Each pod keeps request-rate and download GCRA state in
its own shared dictionaries; workers send allowed charges to peer pods every `syncIntervalSeconds`.
The peers Service is headless and exposes only the internal sync port. Header fingerprints, profile
matching and allowlist decisions are evaluated locally from the Redis snapshot; only charges are
replicated. A single replica discovers no peers and sends no sync requests.

| Value | Default | Description |
|---|---:|---|
| `gateway.replicas` | `1` | Gateway pod count. Multiple pods require the gateway pod not to use an RWO volume. |
| `gateway.peerSync.syncIntervalSeconds` | `2` | Charge push interval. |
| `gateway.peerSync.peerRefreshSeconds` | `5` | Headless Service DNS refresh interval. |
| `gateway.peerSync.maxBatchKeys` | `5000` | Maximum keys in each sync request. |
| `gateway.peerSync.maxPendingKeys` | `20000` | Per-peer pending key cap; oldest charges are dropped beyond it. |
| `gateway.nodeFailureTolerationSeconds` | `30` | Delay before replacement after an unreachable node. |
| `gateway.podDisruptionBudget.minAvailable` | `1` | Minimum available pods during voluntary disruption; applies only above one replica. |

The public `/_gw/healthz` on port 80 remains the kubelet probe. Port 8081 has a separate sync
server and health endpoint and is not published by the public Service. Sync has bounded but
non-zero error: clients spread across replicas can exceed a limit by up to one sync interval;
unsent worker charges can be lost on exit; retry after a lost response may double-charge; and
merging after an idle period can be marginally stricter.

Ingress-nginx source-IP affinity defaults to enabled with `$remote_addr`. The controller must see
real client IPs; verify its Service uses `externalTrafficPolicy: Local` or equivalent proxy protocol
handling and compare client addresses at the controller with gateway access logs. Gateway API has no
standard source-IP hash policy; configure an implementation-specific policy if needed. Peer sync
preserves rate-limit correctness without affinity, subject to the sync interval bound above.

The gateway is the single entry point for all Kramerius HTTP traffic. It runs **OpenResty** (nginx + LuaJIT) and is responsible for request routing, access control enforcement (rate limits, download quotas), client identity resolution, and ban management.

The gateway defaults to one replica. Rate and download counters live in per-process Lua shared dicts (in-memory), with allowed GCRA charges synced between replicas when scaled out. **Redis** provides persistence for runtime configuration — limit rules, peak hours, and ban records — written there by the management client and picked up by the gateway automatically.

**Nothing about access control rules is configured through Helm values.** Rules (endpoint groups, user definitions, limits, peak hours, bans) are created and managed exclusively at runtime via the management client and API.

The **management client** is a Bottle app (module `management.py`) deployed alongside the gateway. It provides a browser dashboard and an optional **Slack slash command** handler at `POST /slack/commands`. Dependencies are installed on container startup (`pip install redis`). Runtime configuration is persisted to Redis.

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
flags cannot both be enabled. For an explicit rollback during this release,
set `gateway.policyStore.enabled: false` and restore the old
`gateway.managementClient.enabled` value. The old `gw:state` key remains
untouched.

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

`gwctl apply -f policy.yaml`, `gwctl ban add ...`, `gwctl ban list`,
`gwctl profile move ...`, and `gwctl publish --force` use the same connection.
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
are `gateway.slack.allowedTeams` and `gateway.slack.allowedUsers`. Slack ban
records are audited with `actor = slack:<team>/<user>` and use
`gateway.bans.defaultTtl` when no duration is supplied.

### Access logs (ClickStack)

With `observability.enabled=true`, the gateway writes JSON access lines to a shared in-memory file and its Vector sidecar sends them to ClickHouse. With observability disabled, nginx writes JSON access logs to stdout for an external collector. This chart does **not** deploy Elasticsearch, Kibana, or Filebeat.

## Position in the Stack

```mermaid
flowchart TD
  ING[Ingress / Gateway API] --> GW[OpenResty Gateway Pod
replicas from gateway.replicas]
  NGX[ConfigMap: gateway-openresty-nginx] --> GW
  LUA[ConfigMap: gateway-openresty-lua] --> GW
  ERR[ConfigMap: gateway-openresty-errors] --> GW
  RDS[Redis: gateway-redis
limit rules, peak hours, bans] --> GW
  GW -->|default route| PUB[kramerius-public]
  GW -->|curatorPathPrefix| CUR[kramerius-curator]

  MC[Management Client Pod
dashboard + Slack] --> GW
```

## Kubernetes Resources

| Resource | Name | Notes |
|---|---|---|
| Deployment | `gateway-openresty` | `gateway.replicas` (default 1) |
| Service | `gateway-openresty` | ClusterIP, port 80 |
| ConfigMap | `gateway-openresty-nginx` | Full `nginx.conf` including shared dict declarations |
| ConfigMap | `gateway-openresty-lua` | All Lua scripts: routing, identity resolution, rule evaluation, ban logic |
| ConfigMap | `gateway-openresty-errors` | 429 response body template and line-delimited titles for random 429 responses |
| ConfigMap | `gateway-redis-config` | Redis `redis.conf` (RDB snapshots, optional `requirepass`) |
| PersistentVolumeClaim | `gateway-redis-data` | Redis RDB snapshot storage |
| Service | `gateway-redis` | ClusterIP port 6379 |
| Deployment | `gateway-redis` | Single replica Redis instance |
| Deployment | `gateway-management-client` | Single replica; Python web app and CLI for managing rules, limits, peak hours, bans |
| Service | `gateway-management-client` | ClusterIP; web UI accessible within the cluster |
| ConfigMap | `gateway-management-client-app` | `management.py`, `requirements.txt`, `endpoints.txt`, `dashboard.html`, `bottle.py`, `water.css` (mounted as `/app`) |

## PVCs / Volumes

| Mount path in pod | Volume | Access mode | Purpose |
|---|---|---|---|
| `/data` | `gateway-redis-data` PVC | ReadWriteOnce | Redis RDB snapshot |

Redis is the persistent store for all runtime gateway configuration. The gateway polls `gw:version` (a cheap INCR counter) every `pollIntervalSeconds` seconds and only fetches the full `gw:state` JSON blob when the version changes — no restart required. Rate and download counters are kept in Lua shared dicts (in-memory), reset on pod restart, and synchronized as GCRA charges between replicas within the configured interval. The user lookup cache remains pod-local.

## Configuration

### Routing

The gateway handles two kinds of routing:

**Public/curator routing (default server block)** — requests on the API host are matched by path prefix. Paths starting with `gateway.curatorPathPrefix` go to **kramerius-curator**; all other requests go to **kramerius-public**. Rate limiting and download quotas apply here.

```yaml
gateway:
  curatorPathPrefix: "/search/api/admin/"
```

**kramerius-agents** — with `agents.enabled`, the MCP endpoint and the agent documents (`/mcp`, `/llms.txt`, `/agents/`, `/openapi.json` and the two `openapi.json`/`swagger.json` paths agents guess under `/search/api/client/v7.0/`) go to the `kramerius-agents` Service instead, through the same rate limits and access logs. See [`../agents/README.md`](../agents/README.md).

**Virtual host routing** — process-manager, gateway-management-client, and hyperdx each receive traffic forwarded by the Ingress/Gateway API controller based on `Host` header. Authentication for these backends is configured via ingress controller annotations in the respective `ingress.*` or `gatewayApi.*` values — the gateway itself applies only rate limiting on the main API host.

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
- Cache entries are pod-local (single-replica by design for this gateway).

### Access Control Rules (managed via client)

Access control rules are **not part of the Helm deployment**. They are created and updated through the management client and stored in Redis. The gateway reads the current rule set from Redis on each poll tick.

A rule combines:
- **Name** — identifier used in management API calls and logs
- **Endpoint patterns** — 0 to N URL patterns; `*` matches exactly one path segment; empty means the rule applies to all endpoints
- **Users** — 0 to N named client definitions; empty means the rule applies to all clients
- **Rate limit** — optional; max requests per time window, with optional peak/off-peak values
- **Download limit** — optional; max bytes per time window, with optional peak/off-peak values

#### Rule Evaluation Order

For each request, the gateway resolves which rule and user entry apply:

1. **Endpoint matching** — endpoint patterns are evaluated from most specific to least specific:
   - Exact paths (no wildcards) first
   - Then by descending segment count
   - First matching pattern wins. A rule with no endpoints is a catch-all and matches any request.
2. **User matching within the matched rule** — evaluated in priority order:
   1. If a bearer token is present and `userResolution` is enabled: match by `username`
   2. Match by `headers` (all specified headers must be present with the given values)
   3. Match by `ip` (CIDR or exact IP)
   - The first user entry that fully matches the request is used as the counter key for this rule.
   - If no user entry matches, the rule's limits apply globally (counter key is the rule name).

### Endpoint Wildcarding

`*` in an endpoint pattern matches exactly one path segment (the text between two `/` separators):

| Pattern | Matches | Does not match |
|---|---|---|
| `/*` | `/anything` | `/a/b` |
| `/iiif/*/full/*` | `/iiif/pid123/full/max` | `/iiif/pid123/other/full/max` |
| `/search/api/*/v7.0/*` | `/search/api/client/v7.0/search` | `/search/api/client/v7.0/a/b` |

### User Definitions

Each rule carries a list of named client definitions. A request is matched against each entry — if it matches, that entry's `name` is used as the per-client counter key for this rule. An empty user list means the rule applies to all clients.

Each user entry has a name and at least one identifying attribute:

| Attribute | Description |
|---|---|
| `ip` | IP address or CIDR the request must originate from. Resolved from `X-Forwarded-For` against `trustedProxyCidrs`. |
| `headers` | Map of header name → expected value. All specified headers must be present with the given values. |
| `username` | Resolved username from the bearer token. Requires `userResolution.enabled: true`. The lookup is a blocking HTTP call to Kramerius per uncached token (worst case `dnsTimeoutMs × dnsRetrans` plus `socketTimeoutMs`), so the gateway makes it only while at least one profile has a `username`; saving such a profile with `userResolution` off shows a warning in the management UI. |

Multiple attributes on one entry are combined with AND — the request must match all specified attributes.

### User Resolution

When a user entry uses `username`, the gateway inspects `Authorization: Bearer <token>` and calls Kramerius at the fixed endpoint `http://kramerius-public:8080/search/api/client/v7.0/user`. The `uid` field from the JSON response is used as the username. Resolved usernames are cached in-memory (Lua shared dict) for `cacheTtlSeconds` (default 5 minutes) and are not persisted across restarts.

```yaml
gateway:
  userResolution:
    enabled: false
    cacheTtlSeconds: 300     # 0 = no caching; cache resets on pod restart
```

### Management API

A single management API handles all runtime configuration: rule definitions (endpoint groups, user definitions, rate limits, download limits, peak hours) and ban management. All operations are protected by a shared secret.

```yaml
gateway:
  managementApi:
    secret: ""    # shared secret required for all management API calls
```

Management API operations:
- **Rules**: create/update/delete rules with endpoint groups, user definitions, and limits
- **Peak hours**: set the global peak hours window
- **Bans**: list active bans; ban an IP or CIDR with a reason and a duration (`30m`, `24h`, `7d` or `permanent`; default `gateway.bans.defaultTtl`, 24h); unban by IP or CIDR

Ban entries stored in Redis are objects with `target`, `reason`, `banned_at` and `expires_at` (ISO 8601 UTC; absent = permanent, which is what every ban created before expiry existed keeps). The gateway rejects all requests from banned IPs before rule evaluation, and applies expiry itself each time it polls Redis — a ban ends at most `pollIntervalSeconds` after its `expires_at`, whether or not the management client is running. The client moves expired bans to the "previously banned" list (`removed_by: expiry`) on its next save. An `expires_at` the gateway cannot parse keeps the ban in force and logs a warning.

### Management Client

The management client is a Bottle service (`Service` **gateway-management-client**, port `gateway.managementClient.port`, default 8080).

**Dashboard (session cookie after `/gateway/auth`)** — `GET /gateway`: edit peak windows, rules, users, and bans.

**Slack**: create a slash command (e.g. `/kramerius`) with Request URL `https://<host>/slack/commands` (reachable from Slack). Set `gateway.managementClient.slack.signingSecret` to the Slack app’s signing secret. Users can run `ban 1.2.3.4 spamming` (default duration), `ban 1.2.3.4 7d spamming`, `ban 1.2.3.4 permanent spamming`, `unban 1.2.3.4`, `bans`, `limits`, `peak`, `help` in the slash command text.

```yaml
gateway:
  managementClient:
    enabled: true
    port: 8080
    slack:
      signingSecret: ""        # Slack app signing secret for /slack/commands
    image:
      repository: python
      tag: "3.12-slim"
      pullPolicy: IfNotPresent
    resources:
      requests:
        cpu: 50m
        memory: 128Mi
      limits:
        cpu: 200m
        memory: 256Mi
```

### Redis Storage

Redis provides persistent storage for all runtime management state. It deploys unconditionally alongside the gateway. Connection details are baked into `ratelimit_config.lua` by Helm at render time — no runtime discovery.

```yaml
gateway:
  pollIntervalSeconds: 5    # how often the gateway checks gw:version for config changes
  redis:
    password: ""            # optional; leave empty for no auth
    image:
      repository: redis
      tag: "7-alpine"
    storage:
      storageClass: ""
      size: 1Gi
    resources:
      requests:
        cpu: 50m
        memory: 64Mi
      limits:
        cpu: 200m
        memory: 128Mi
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
allowlist is checked before any decision. An optional header-cohort trigger can
create fingerprint `throttle` decisions; it never bans an entire cohort.

The first detection in `repeatWindow` is recorded and notified without enforcement.
Later detections follow `ladder`, capped by `maxTtl`. `maxDecisionsPerRun`,
`maxTargetsActive`, and `killSwitch` stop enforcement when their safety limit is
reached. Every candidate, including dry-run and skipped candidates, is recorded
in ClickHouse `default.gw_decisions` with its evidence and rerunnable SQL.

Automatic decisions require both `gateway.policyStore.enabled` and
`observability.detection.enabled`. The detector uses the `detector` ClickHouse
credential and writes only the audit table; `gateway_autoban` is a restricted
PostgreSQL login provisioned by the policy service migration. Set a month aside in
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
| `gateway.autoBan.existingSecret` | `""` | Existing Secret with a `password` key for the restricted writer. |
| `gateway.autoBan.triggers.cohort.enabled` | `false` | Also evaluate header fingerprints for throttling. |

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
- **Logs.** Every access-log row has `rl_client`: the address used for rate limiting. It is empty for rows that skip rate limiting (internal sub-requests, config not loaded yet). In ClickHouse, CDK readers are rows where `rl_client != remote_addr`.

Upgrading an existing installation: the `clickhouse-init` Job does not run again on `helm upgrade`, so add the column by hand **before** rolling out the new gateway config:

```sql
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS rl_client String DEFAULT '';
```

## Resource Requests / Limits

### OpenResty

| | Request | Limit |
|---|---|---|
| CPU | `100m` | `1000m` |
| Memory | `128Mi` | `512Mi` |

Memory is dominated by Lua shared dict allocations (`rateLimit` 32 MB + `downloadQuota` 64 MB + misc 1 MB ≈ 97 MB). The 512 Mi limit provides comfortable headroom. OpenResty is an nginx event-loop process — steady-state CPU is low; the 1 CPU burst limit covers traffic spikes and Lua evaluation.

### Management Client

| | Request | Limit |
|---|---|---|
| CPU | `50m` | `200m` |
| Memory | `64Mi` | `128Mi` |

## Dependencies

| Component | How |
|---|---|
| **kramerius-public** | Upstream HTTP proxy for all non-admin requests on the API host |
| **kramerius-curator** | Upstream HTTP proxy for paths matching `curatorPathPrefix` |
| **process-manager** | Upstream for process-manager host (rate limiting not applied) |
| **gateway-management-client** | Upstream for gateway-manager host (rate limiting not applied) |
| **hyperdx** | Upstream for hyperdx host (requires `observability.enabled`) |
| **kube-dns** | Dynamic upstream hostname resolution in nginx |
| **Ingress / Gateway API** | Sends traffic to this Service; forwards `X-Forwarded-For` |
| **Redis** (`gateway-redis`) | Persistent storage for limit configuration and bans |
| **Kramerius Public** (optional) | Called per request (with in-memory caching) for bearer token → username resolution when `userResolution.enabled` |

## Notes

### Health probes and node failure

The Deployment probes `GET /_gw/healthz`, which returns a fixed response immediately without
consulting Redis or an upstream. It bypasses access-phase Lua and access logging, and is not
restricted by `gateway.trustedProxyCidrs`.
Liveness allows 60 seconds of consecutive failures before restarting the container.

| Value | Default | Meaning |
|---|---:|---|
| `gateway.nodeFailureTolerationSeconds` | `30` | Delay before Kubernetes evicts a gateway pod on an unreachable or not-ready node for replacement |

- The gateway does **not** perform TLS — TLS is terminated at the Ingress or Gateway API controller.
- The pod restarts on `helm upgrade` when gateway values, the files under `files/gateway/` it mounts (`nginx.conf`, Lua, error pages, `endpoints.txt`) or the Vector pipeline change.
- Rollouts use RollingUpdate with `maxSurge: 1, maxUnavailable: 0`, HTTP readiness and liveness probes on `/_gw/healthz`, a 5 s `preStop` delay, and graceful nginx shutdown (`QUIT`), so in-flight requests finish.
- With observability enabled, a gateway init container downloads the DB-IP GeoIP and ASN MMDBs into a per-pod `emptyDir`. Downloads are attempted at each pod start; failure does not block the gateway and GeoIP fields remain empty. If a database is absent, Vector starts with a rendered fallback pipeline that omits its table lookups. DB-IP publishes monthly. The former `vector-data` PVC is deleted on upgrade; it held only these MMDBs, which are downloaded again. Vector checkpoints are per-pod and its sink buffer is in memory.
- `gateway.nodeFailureTolerationSeconds` controls how long a pod remains bound to an unreachable or not-ready node before Kubernetes evicts it for replacement (default `30`).
- Vector is restarted inside its container when it exits, so a Vector failure never makes the gateway pod NotReady. Look for `vector exited with code` in the `vector` container log; the container restart count stays 0.
- Charts up to 1.3.3 kept a disk buffer on the shared PVC; two overlapping pods corrupted it (Vector panics with `skipping more than 2^64 events`). On those versions restart the gateway by scaling to 0 and back to 1, never with `kubectl rollout restart`. Recovery: scale to 0, delete `buffer/` on the PVC, scale to 1. After upgrading to 1.3.4 the leftover `buffer/` and `nginx_access/` directories became unused; the 1.4.0 upgrade removes that PVC after re-downloading its only remaining data, the GeoIP MMDBs.
- Rate and download counters reset on pod restart (in-memory Lua shared dicts). Limit configurations and bans survive restarts via Redis AOF persistence (`appendfsync everysec`: at most about a second of changes lost on an unclean stop).
- All access control rules are managed via the management client and API — never through `helm upgrade`. Adding, changing, or removing a rule does not require a redeployment.
- The `curatorPathPrefix` must match the path prefix known to the Kramerius Curator application. Changing it requires redeployment of both gateway and curator.
- `keepaliveRequests: 10000` caps memory growth in long-lived Lua contexts on busy connections.
- Username resolution uses the fixed internal URL `http://kramerius-public:8080/search/api/client/v7.0/user`; the `uid` field from the JSON response is the resolved username.
- Authentication for process-manager, gateway-management-client, and hyperdx is handled at the Ingress/Gateway API layer via annotations — not inside the gateway itself.
