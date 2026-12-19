# Gateway policy package

`gwctl` manages gateway policy in PostgreSQL. `gwctl migrate` creates the versioned schema;
`export`, `validate`, `diff`, and `apply -f policy.yaml` handle declarative configuration.
`ban add|list|revoke|history` manages ban events; `rule move` and `profile move` preserve
match order. `allow add|list|remove` manages CIDR or header-fingerprint exceptions.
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
