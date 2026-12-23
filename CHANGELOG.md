# Changelog

All notable changes to this chart are documented here. This project follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [1.4.4] - Unreleased

### Fixed

- Auto-ban in `enforce` mode never banned anything: the escalation step counts earlier `source=auto` rows, but a first occurrence (ladder step 0, record only) wrote none, so every detection stayed a first occurrence. The record is now stored as an already expired `source=auto` row (audit action `ban.record`); it never reaches the snapshot, and the next detection takes the first enforcing step of `gateway.autoBan.ladder` (`gateway.autoBan.mode`).

### Upgrade notes

The fix is in the policy image: build and push `kramerius-gateway-policy:1.4.4` (`make policy-release REGISTRY=…`) and set `gateway.image.policy.tag` to it (or leave it empty for the chart version). No schema change. Dry run is unchanged and still shows every decision at step 0; with `enforce`, a target detected in two consecutive runs gets its first ban (1 h with the default ladder) about five minutes after the first detection.

## [1.4.3] - 2026-12-23

### Added

- Added the `foreign-fleet` detector and an optional fingerprint ban trigger for it: one header fingerprint from hundreds of addresses an hour with no local presence (no cookies, no local address or browser language) and spread over many documents. On MZK it matched only crawlers, among them a headless Chrome on US residential proxies carrying about 30 % of all traffic. Self-declared and DNS-verified crawlers are skipped (`observability.detection.detectors.foreignFleet`, `gateway.autoBan.triggers.fleet.enabled`).
- Throttle decisions can carry their own rate (`rate_per_minute`), stored in the policy database and published in the snapshot; without one the gateway uses `gateway.autoBan.throttle` as before.
- Documented a dedicated rate-limit profile for Kramerius CDK: anonymous CDK readers carry no reader IP and share the CDK server's identity, so a crawl of the CDK site reaches Kramerius as CDK traffic (gateway README, "CDK reader IPs").

### Changed

- `header-cohort` and the cohort auto-ban trigger fire only when few of the cohort's IPs browse: a browser on the Kramerius client splits into several narrow fingerprints and matched before (`observability.detection.detectors.headerCohort.maxBrowsingPct`, `browseMinEndpoints`).
- `forged-ua` skips addresses that `fake-crawler` verified: Googlebot and Bingbot send Chrome-like UAs without client hints.

### Fixed

- `fake-crawler` called every Googlebot and Bingbot claim unverified: BusyBox `nslookup -type=PTR <ip>` does not reverse a bare address. The detector now asks for the `in-addr.arpa` / `ip6.arpa` name.
- ClickHouse and the OTel collector restarted on every chart release: their config checksums included the chart version label. They hash only the ConfigMap data now.
- An automatic CIDR throttle answered 403 instead of throttling.
- The `autoban` CronJob did not use `gateway.image.policy.pullSecret`, so with a private policy image its pods could not pull it on nodes without a cached copy (`gateway.autoBan.enabled`).

### Upgrade notes

The policy image changes: build and push `kramerius-gateway-policy:1.4.3` (`make policy-release REGISTRY=…`) and set `gateway.image.policy.tag` to it (or leave it empty for the chart version). The policy service adds the nullable `bans.rate_per_minute` column at start; 1.4.2 and 1.4.3 components work on the same database in either order. `fake-crawler` may keep firing for up to 24 hours on addresses cached as `nxdomain` by the old lookup; clear them with `ALTER TABLE default.crawler_verifications DELETE WHERE ptr = 'nxdomain'`. Run `gateway.autoBan.triggers.fleet` in `dryrun` first and review `default.gw_decisions`.

## [1.4.2] - 2026-12-23

### Fixed

- The gateway policy migration (`gwctl migrate`, run by `files/gateway/migrate-gw-state.sh` and at every policy service start) failed on CloudNativePG with `permission denied to create role`: it created and altered the `gateway_autoban` role, which PostgreSQL 16+ allows only a superuser, and the CNPG database owner is none. The chart now declares `gateway_autoban` as a CNPG managed role of `gateway-db` (no superuser, createdb, createrole, replication, bypassrls or inherit; login only with auto-ban on); the migration checks those attributes and only grants table privileges. With a superuser owner (`pg` mode) it still creates the role itself (`gateway.policyStore.database.provision`, `gateway.policyStore.enabled`, `gateway.autoBan.enabled`).
- `files/gateway/migrate-gw-state.sh` no longer needs a local `redis-cli` (it falls back to Docker, which `--image` already needs), and reports an unreachable `gateway-redis` with the kubectl context it used instead of failing later with `Connection refused`.

### Upgrade notes

The fix is in the policy image as well as the chart: build and push `kramerius-gateway-policy:1.4.2` (`make policy-release REGISTRY=…`) and point `gateway.image.policy.tag` at it before running the import or enabling the policy store. With `gateway-db` on CNPG, a `gateway.autoBan.existingSecret` must now be `kubernetes.io/basic-auth` with `username: gateway_autoban`; the chart-managed credential gets a second Secret, `gateway-autoban-login`, for that.

## [1.4.1] - 2026-12-23

### Fixed

- The `clickhouse-maintenance` hook failed on every run after the first when ClickHouse data is on NFS: `CREATE OR REPLACE VIEW` swaps the view in with `renameat2(RENAME_EXCHANGE)`, which NFS rejects, so the hook (and with it the ArgoCD sync) failed and the rest of `init.sql` was skipped. Views are now dropped and re-created (`observability.enabled`).

## [1.4.0] - 2026-12-23

### Added

- Added read-only ClickHouse MCP access with curated views and documented columns (`observability.mcp.enabled`).
- Added trace correlation, OTEL logs and metrics, configurable retention, and exact pre-sampling span metrics (`observability.otel.signals.*`, `observability.clickhouse.retention`).
- Added access-log client classification, privacy controls, and new analytics views (`observability.enabled`, `observability.clickhouse.anonymizeAfterDays`).
- Added scheduled SQL detection, transition audit, and optional Slack notifications (`observability.detection.enabled`).
- Added outside-in blackbox ingestion and detector support (`observability.blackbox.enabled`, `observability.detection.detectors.blackbox.enabled`).
- Added deploy markers and stalled-process detection (`observability.deployEvents.enabled`, `observability.detection.detectors.stalledProcess.enabled`).
- Added detector coverage for latency regressions, span fan-out, new exceptions, upstream skew, header cohorts, forged Chromium user agents, and fake crawlers (`observability.detection.detectors.*.enabled`).
- Added ClickHouse S3-compatible full and incremental backups (`observability.clickhouse.backup.enabled`).
- Added opt-in NetworkPolicies for data stores and MCP servers (`networkPolicies.enabled`).
- Added CPU-based public application autoscaling with readiness gating and disruption protection (`krameriusPublic.autoscaling.enabled`).
- Added per-pod GeoIP downloads, gateway HTTP probes, and node failure tolerations (`observability.enabled`, `gateway.nodeFailureTolerationSeconds`).
- Added a PostgreSQL policy store, snapshot publisher, `gwctl`, and Slack policy service (`gateway.policyStore.enabled`, `gateway.policyStore.database.provision`). The legacy management client stays available, off by default, as the rollback path and is planned for removal in 1.5.0 (`gateway.managementClient.enabled`).
- Added automatic temporary bans from detection decisions, with dry-run mode and an enforcement switch (`gateway.autoBan.enabled`, `gateway.autoBan.mode`).
- Added multi-replica gateways with bounded GCRA peer synchronization (`gateway.replicas`).
- Added kramerius-agents: the public MCP server over the Kramerius client API and the agent documents (`/llms.txt`, `/agents/…`), served through the gateway (`agents.enabled`, `agents.mcp.enabled`).
- Added a client header fingerprint on every access-log row (`hdr_fp`, `header_names`, Accept*, Sec-CH-UA*, Sec-Fetch-*) and logging of chosen extra headers (`gateway.accessLog.extraHeaders`, `gateway.accessLog.fingerprintIgnoreHeaders`).
- Added a terms-of-service `Link` header on every gateway response (`gateway.termsOfServiceUrl`).
- Added expiry to bans, with a default duration for bans added without one (`gateway.bans.defaultTtl`).
- Added `existingSecret` for the ClickHouse and HyperDX credentials (`observability.clickhouse.existingSecret`, `observability.hyperdx.existingSecret`).
- Added bounded default worker requests and limits (`workersDefaults.resources`).

### Changed

- Gateway backend pod selection uses rendezvous hashing on the client IP, so scaling Kramerius moves only the clients of added or removed pods (`gateway.sessionAffinity.enabled`).
- Gateway rate-limit state can be published as a versioned Redis snapshot from PostgreSQL; gateways continue serving the last snapshot during a policy database outage (`gateway.policyStore.enabled`).
- The ClickHouse maintenance hook now applies schema, column comments, curated views, MCP and detector roles, retention, and deploy metadata (`observability.enabled`).
- Worker groups inherit resource defaults unless overridden (`workersDefaults.resources`).
- The gateway Redis writes an append-only file, so an unclean stop no longer loses up to 15 minutes of `gw:state` (no value; existing RDB data is kept).
- kramerius-public and kramerius-curator get readiness probes by default (`krameriusPublic.readinessProbe`, `krameriusCurator.readinessProbe`); `TOMCAT_PASSWORD` is required.
- Kramerius images default to 7.2.5 (`appVersion`): kramerius, curator-worker, cdk-worker and public-worker. Process-manager 1.5.3 carries the matching process-platform fixes.
- Default images are pinned to exact versions, so every node runs the same build: OpenResty `1.27.1.2-13-alpine`, Redis `7.4.12-alpine`, Python `3.12.16-slim`, process-manager `1.5.3`, HyperDX `2.49.0`, MongoDB `7.0.50`, PostgreSQL `16.16` (`*.image.tag`, `databases.pg.version`).

### Fixed

- Responses that depend on the caller (requests with `Authorization` or `CDK-TOKEN-PARAMETERS`) are no longer stored in or served from a shared cache rule; only rules marked `shared` serve everyone (`gateway.caching.rules[].shared`).
- Added a CI validation gate for chart linting, profile/networking render combinations, config validation, and required-value failures (no runtime value required).
- Bounded detector queries and runs to avoid unbounded telemetry reads (`observability.detection.enabled`).
- Made detection and backup jobs pass through the ClickHouse NetworkPolicy when enabled (`networkPolicies.enabled`).
- Fixed gateway peer synchronization and policy import row handling (`gateway.replicas`, `gateway.policyStore.enabled`).
- `blackbox-vector` restarts when the ClickHouse credentials change; it read them only at start and kept the old password (`observability.blackbox.enabled`).
- Turning off the stalled-process detector no longer requires valid values for its time limits (`observability.detection.detectors.stalledProcess.enabled`).
- `gateway.sessionAffinity.enabled: false` now takes effect; the gateway previously kept client-IP affinity regardless and never used round-robin (`gateway.sessionAffinity.enabled`).

### Removed

- Removed the shared GeoIP data PVC and replaced it with per-pod ephemeral downloads (`observability.enabled`).
- Removed the legacy GeoIP download Job and CronJob (`observability.vector.geoip`).
- Removed the `clickhouse-init` Job and ConfigMap and the `clickhouse-ttl-90d` Job; the `clickhouse-maintenance` hook replaces them (`observability.enabled`).
- Removed unused chart values `gateway.rateLimits`, `gateway.downloadLimits`, and `gateway.rateLimitWhitelist`; render now rejects them.

## Upgrade notes

With unchanged values, Helm deletes the former `vector-data` PVC because it is no longer
rendered. It held GeoIP MMDB files only; gateway pods download those files into per-pod
`emptyDir` volumes. Helm also removes the former GeoIP Job, CronJob and `geoip-scripts` ConfigMap, and the
`clickhouse-init` Job and ConfigMap and `clickhouse-ttl-90d` Job, whose work the
`clickhouse-maintenance` hook now does on every install and upgrade. Values for those
removed resources are rejected by the new render guards.

Readiness probes now render for kramerius-public and kramerius-curator using the chart
defaults (Process Manager and workers keep none), so those pods leave Service endpoints while
they are not ready. The gateway pods also get readiness and liveness probes on `/_gw/healthz`. Both `krameriusPublic.env.TOMCAT_PASSWORD` and
`krameriusCurator.env.TOMCAT_PASSWORD` are required; missing or placeholder values fail the
render.

The unused `gateway.rateLimits`, `gateway.downloadLimits`, and
`gateway.rateLimitWhitelist` keys now fail rendering. Move policy management to the live
Redis state or the PostgreSQL policy store rather than carrying these ignored keys forward.

The ClickHouse maintenance Job adds columns to existing tables. The migration is additive;
existing rows remain queryable. Worker resource requests and limits now apply by default
through `workersDefaults.resources`, unless a group overrides them.

Kramerius moves from 7.2.0 to 7.2.5. 7.2.2 adds the `containsLicenses` field to
collections, which needs every collection reindexed. 7.2.4 can connect Keycloak to the
Kramerius core for user administration; that is opt-in and needs a Keycloak service account
and user events enabled. Release notes:
https://github.com/ceskaexpedice/kramerius/releases

### Manual policy-store migration (one-way)

The `gw:state` to PostgreSQL import is manual and one-way; Helm does not perform it.
Follow the runbook in [`templates/gateway/README.md`](templates/gateway/README.md) using
[`files/gateway/migrate-gw-state.sh`](files/gateway/migrate-gw-state.sh). Keep the policy
store disabled and set `gateway.policyStore.database.provision: true` to create its database
first, run the import, compare the compiled snapshot with the old Redis blob, verify profile
and rule order, then enable `gateway.policyStore.enabled` deliberately.
Do not treat this step as part of a routine chart upgrade.
