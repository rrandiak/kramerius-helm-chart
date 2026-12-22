# Gateway files (`files/gateway/`)

Source artefacts for the Kramerius **edge gateway** (OpenResty/Lua) and the **management client** (Bottle/Python). The Helm chart embeds these files into ConfigMaps.

---

## Two halves

| Half | Role | Pod |
|------|------|-----|
| **OpenResty / Lua** | Enforce bans, rate limits and download quotas, route to Kramerius Public/Curator on the API host, emit structured access logs. | `gateway-openresty` |
| **Management client** (legacy) | Web UI + optional Slack slash commands for the `gw:state` policy in Redis. Off by default; the rollback path for the policy store, planned for removal in 2.0.0. | `gateway-management-client` |

The policy store that replaces the management client lives in [`policy/`](policy/README.md)
(`gwctl`, `gateway-policy-service`).

---

## Management backend (`management.py`)

Single-file [Bottle](https://bottlepy.org/) application (vendored, no framework install needed).

### Authentication

None in the app: internal auth is deliberately disabled, and access control is expected
at the ingress (an OIDC proxy or IP allowlist on `networking.gatewayManager`). Only the
Slack endpoint checks a credential, the Slack request signature.

### Redis storage

State is stored in Redis under three keys:

| Key | Value |
|-----|-------|
| `gw:state` | Full gateway state as a JSON blob (`State.to_dict()`) |
| `gw:version` | INCR counter — incremented on every write; OpenResty polls this to detect changes cheaply |
| `gw:removed_bans` | JSON array of soft-deleted ban audit records |

All three keys are written atomically in a single pipeline on every save. OpenResty reads `gw:version` on each poll tick; it only fetches `gw:state` when the version changes.

### Data model

| Entity | Fields |
|--------|--------|
| **Peak schedule** | `from_hour`, `to_hour` (0–23, must differ) |
| **Access rule** | `name`, `endpoints[]`, `user_refs[]`, `rl_window/peak/off` (req count), `dl_window/peak/off` (bytes) |
| **User profile** | `name`, `ip` (CIDR), `username`, `headers{}` |
| **Ban** | `target` (IP/CIDR), `reason` (≥ 4 chars), `banned_at`, `expires_at` (ISO-8601 UTC; absent = permanent) |

Rules and users are identified by **list index**, and their order is significant: the first
matching profile names the client, and rules are tried in order. Renaming a user profile
automatically updates all rule references.

### Routes

| Method | Path | Description |
|--------|------|-------------|
| GET | `/` | Dashboard (`tab=rules\|users\|bans`) |
| POST | `/ui/peak/save` | Save peak schedule |
| POST | `/ui/rule/add`, `/ui/rule/create`, `/ui/rule/save`, `/ui/rule/remove` | Edit rules |
| POST | `/ui/rule/move`, `/ui/rule/move-to` | Reorder rules |
| POST | `/ui/user/add`, `/ui/user/save`, `/ui/user/remove` | Edit user profiles |
| POST | `/ui/user/move`, `/ui/user/move-to` | Reorder user profiles |
| POST | `/ui/bans/add`, `/ui/bans/delete` | Add or remove a ban |
| POST | `/slack/commands` | Slack slash command handler (signature-verified) |
| GET | `/healthz` | `{"status":"ok"}` |

### Slack commands

Enabled when `SLACK_SIGNING_SECRET` is set; `SLACK_ALLOWED_TEAMS` / `SLACK_ALLOWED_USERS`
optionally restrict who may use them.

| Command | Effect |
|---------|--------|
| `ban <ip> [duration] <reason>` | Add IP/CIDR ban; duration `30m`, `24h`, `7d` or `permanent`, default `BAN_DEFAULT_TTL` |
| `unban <ip>` | Remove ban |
| `bans` | List all active bans |
| `limits` | Summary of all rules |
| `peak` | Show current peak window |
| `help` | List commands |

### Environment variables

| Variable | Required | Description |
|----------|----------|-------------|
| `REDIS_HOST` | yes | Redis hostname. In-cluster: `gateway-redis.<namespace>.svc.cluster.local`. |
| `REDIS_PORT` | no | Redis port. Defaults to `6379`. |
| `REDIS_PASSWORD` | no | Redis password. Leave unset if Redis runs without auth. |
| `SLACK_SIGNING_SECRET` | no | Slack app signing secret. Required only when Slack slash commands are used. |
| `SLACK_ALLOWED_TEAMS`, `SLACK_ALLOWED_USERS` | no | Comma-separated Slack team / user IDs. |
| `BAN_DEFAULT_TTL` | no | Lifetime of a ban added without one (`gateway.bans.defaultTtl`, default `24h`). |
| `USER_RESOLUTION_ENABLED` | no | `true` when `gateway.userResolution.enabled`; the UI warns about `username` profiles otherwise. |

The chart also injects `MANAGEMENT_API_SECRET`, which nothing reads.

Volume mounts expected by the chart:

| Mount | Purpose |
|-------|---------|
| `/app` | All gateway source files (this directory, read-only). |

---

## Management frontend (`dashboard.html`, `dashboard.css`)

Server-rendered HTML via Bottle's `SimpleTemplate`. CSS is injected **inline** at render time (no CDN, no external requests):

- `water.css` — vendored [water.css](https://watercss.kognise.dev/) dark theme (base styles).
- `dashboard.css` — custom overrides and layout rules (tables, edit rows, peak form, flash messages).

### UI structure

Three tabs, all in a single page with server-side tab switching:

**Access rules** (`?tab=rules`)
- Peak hours form (From / To, 0–23, must differ).
- Rules table: name, endpoints, matched users, rate-limit config, download-limit config.
- Each row has an inline edit form (collapsed by default). Clicking _Edit_ or adding a new rule opens the edit form for that row only.
- Edit row contains: rule name, endpoint checkboxes (grouped by section from `endpoints.txt`), user checkboxes, rate-limit fieldset, download-limit fieldset, and a Save / Cancel / Remove bar.

**Users** (`?tab=users`)
- User profiles table: name, IP/CIDR, username, HTTP headers.
- Inline edit form: name (required), IP/CIDR, username, headers (one `Header: value` per line).
- At least one of IP/CIDR, username, or a header must be set.

**Bans** (`?tab=bans`)
- Add-ban form: IP/CIDR target + reason (≥ 4 chars).
- Bans table: target, reason, timestamp (formatted to local time by JS).
- Remove link per row.

### Edit row mechanics

When a row is opened after a server action (add/save/remove), the server embeds `style="display:table-row"` directly in the relevant `<tr>` — no JS required for the initial state. The `openEdit` / `closeEdit` JS functions handle interactive toggling (only one row open at a time).

---

## OpenResty / Nginx / Lua

`sticky_balancer.lua` pins each client to one Kramerius **backend pod** by rendezvous
(highest-random-weight) hashing on the client IP over the pods of the backend's headless
Service; adding or removing a pod moves only that pod's clients. It is controlled by
`gateway.sessionAffinity`. Spreading clients over **gateway replicas** is the ingress
controller's job (`networking.api.clientAffinity`), and GCRA charges are synchronized
between replicas either way.

| File | Purpose |
|------|---------|
| `nginx.conf` | Helm-templated server config. Declares `lua_shared_dict` for rate and download counters. One default server block for the public/curator API host. |
| `gateway_common.lua` | Shared helpers: client IP resolution, header fingerprint, path-template → regex compilation, profile and rule matching, CIDR checks, ban expiry. |
| `gateway_config.lua` | Polls Redis for policy changes (`gw:version` → `gw:state`, or `gw:snapshot:version` → `gw:snapshot` with the policy store). Preprocesses the JSON into Lua tables used by the ratelimiter. |
| `ratelimiter.lua` | Access phase: allowlist, bans, profile and rule match, GCRA request limits (`gateway_rl`); header and body filters for the download quota (`gateway_dl`) and the 429 body. |
| `sticky_balancer.lua` | Balancer phase: picks the backend pod (rendezvous hashing, failover to the next-ranked pod). |
| `response_cache.lua`, `cache_memory_body.lua` | Optional response cache (`gateway.caching`). |
| `ratelimit_config.lua` | Generated by Helm — bakes in Redis, polling and peer-sync settings. |
| `peer_sync.lua` | Tracks allowed GCRA charges and periodically sends bounded batches to discovered gateway peers. |

---

## Other files

| File | Purpose |
|------|---------|
| `endpoints.txt` | Catalog of API path templates, one per line, grouped under `# Section Name` comments. Loaded at management startup; used for endpoint checkbox validation. |
| `bottle.py` | Vendored Bottle 0.14-dev — no pip install required for the framework itself. |
| `water.css` | Vendored water.css (dark) — embedded inline; no CDN dependency. |
| `requirements.txt` | `redis` — the only runtime pip dependency. |
| `migrate-gw-state.sh` | Operator-run, one-time import of `gw:state` into the policy store; see `templates/gateway/README.md`. |
| `policy/` | Source of the `kramerius-gateway-policy` image (`gwctl`, `gateway-policy-service`, auto-ban); not embedded in ConfigMaps. |

---

## How the Helm chart uses these files

| Helm template | Embedded files |
|---------------|----------------|
| `configmap-management-client.yaml` | `management.py`, `dashboard.html`, `dashboard.css`, `endpoints.txt`, `water.css` |
| `configmap-management-client-vendor.yaml` | `bottle.py` |
| `configmap-nginx.yaml` | `nginx.conf` (processed via Helm `tpl`) |
| `configmap-lua.yaml` | all `*.lua` files above, plus the rendered `ratelimit_config.lua` and cache config |
| `configmap-errors.yaml` | `429.body`, `429.titles` |
| `redis-deployment.yaml` | `redis-start.sh` |

---

## Local development

See [`dev/README.md`](../../dev/README.md) for the full local development setup (Docker Compose stack, environment variables, Redis state, and per-file descriptions of the dev directory).
