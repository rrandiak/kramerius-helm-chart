# Gateway policy package

`gwctl` manages gateway policy in PostgreSQL. `gwctl migrate` creates the versioned schema;
`export`, `validate`, `diff`, and `apply -f policy.yaml` handle declarative configuration.
`ban add|list|revoke|history` manages ban events; `rule move` and `profile move` preserve
match order. `allow add|list|remove` manages CIDR or header-fingerprint exceptions.
`gwctl autoban run --mode dryrun|enforce` reads candidate JSON lines from stdin,
checks allowlist and escalation history, and in enforce mode inserts temporary
`source=auto` policy rows and audit events through the restricted writer role. A first
occurrence (ladder step 0) is stored as an already expired `source=auto` row (audit action
`ban.record`): it blocks nothing and is the history the next detection escalates from.
Dry run writes nothing, so it always reports step 0.
`import --from-redis` imports `gw:state` without modifying Redis. `snapshot` prints the
compiled gateway contract. `publish --force` and `status` use Redis `gw:snapshot` and
`gw:snapshot:version`; status reports whether Redis matches the current compiled policy.

The snapshot contains `peak`, active `bans` as `bans: {cidrs: [...], fingerprints: [...]}`,
ordered `profiles`, `global_rules`, `profile_rules`, `needs_username`, and split `allowlist`.
Each ban entry has `target`, `source` (`operator` or `auto`), `kind` (`ban` or `throttle`),
and `expires_at` (ISO 8601 UTC, or `null` for no expiry). Each ban list is sorted by `target`.
Rules and profiles retain their PostgreSQL `position` order. Serialization uses sorted JSON keys.
Connect with `GWCTL_DATABASE_URL` or `--database-url`; Redis commands use
`GWCTL_REDIS_URL`. Set `--actor` to override `$USER@<kubectl context or hostname>`.

Run unit checks with `make check`; run Postgres integration checks with `make test-db`.

## `gwctl serve`

The chart runs `gwctl serve` as the policy service. It applies the idempotent
schema migration at startup, accepts Slack commands at `/slack/commands`, and
publishes the compiled snapshot from PostgreSQL to Redis on
`PUBLISH_INTERVAL_SECONDS` (default 5). It compares canonical snapshot JSON
using SHA-256 and increments `gw:snapshot:version` only when the content
changes. A missing Redis snapshot is restored even if the hash key remains.

The service uses Python's standard-library `http.server`; Redis and PostgreSQL
use the package's pinned clients. `/health` is ready only when both stores are
reachable and a publish succeeded within three intervals. Slack request
signatures use the raw request body and five-minute timestamp window; team and
user allow-lists follow the previous management service's behavior. Ban audit
actors are `slack:<team>/<user>`.
