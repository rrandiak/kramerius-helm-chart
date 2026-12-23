# Observability

Cross-cutting telemetry layer for logs, events, and analytics. Covers log
collection, aggregation, storage, and dashboarding for all runtime components
in the Kramerius stack.

**ELK (Elasticsearch / Kibana / in-chart Filebeat) has been removed from this chart.** **ClickStack** here means **Vector → ClickHouse → HyperDX**. Gateway access logs go to a file in the gateway pod that its Vector sidecar ships to ClickHouse; other pods log to stdout, which this chart does not collect. OTEL JVM telemetry always goes to the in-cluster OTEL Collector (`:4317`), which writes it to ClickHouse.

## Position in the Stack

### ClickStack (Vector + ClickHouse + HyperDX)

```mermaid
flowchart TD
  GW[Gateway Pod
nginx access log + traceparent] --> VEC[Vector sidecar
parse / GeoIP enrich / route]
  VEC --> CH[(ClickHouse
nginx_access_logs
otel_traces / otel_logs / otel_metrics_*)]

  TOM[Tomcat apps
OTEL javaagent
traces / logs / metrics] -->|OTLP gRPC :4317| COL[OTEL Collector
tail sampling on traces only]
  COL -->|clickhouse exporter :9000| CH

  CH --> HDX[HyperDX Deployment
dashboards / query UI]
  CH --> MCP[mcp-clickhouse
read-only MCP server
3 tools over SQL]
  HDX --> ING[Ingress
hyperdx.k7.example.com]
  MCP --> ING2[Ingress
mcp.k7.example.com]
```

The gateway propagates a `traceparent` built from `$request_id`, so
`nginx_access_logs.trace_id` joins to `otel_traces.TraceId` and `otel_logs.TraceId`.

## Kubernetes Resources

### ClickStack (Vector + ClickHouse + HyperDX)

| Resource | Name | Notes |
|---|---|---|
| StatefulSet | `clickhouse` | Columnar storage; partitioned tables |
| Deployment | `hyperdx` | Dashboard and query UI |
| Deployment | `otel-collector` | Optional OTLP trace processor and tail sampler |
| Deployment | `mcp-clickhouse` | Optional read-only MCP server over ClickHouse |
| ConfigMap | `vector-config` | VRL transform pipeline |
| ConfigMap | `otel-collector-config` | Collector pipeline (generated or custom) |
| Service | `clickhouse` | ClusterIP HTTP (8123) and native (9000) ports |
| Service | `hyperdx` | ClusterIP port 8080 |
| Service | `otel-collector` | ClusterIP OTLP gRPC (4317), when collector enabled |
| Service | `mcp-clickhouse` | ClusterIP port 8000, when MCP enabled |
| Secret | `mcp-clickhouse` | Bearer token + read-only ClickHouse password |
| Secret | `detection` | Detector ClickHouse password and optional webhook URL, when detection is enabled without an existing Secret |
| PersistentVolumeClaim | `clickhouse-data` | Analytics event storage |
| Job (hook) | `clickhouse-maintenance` | Every install and upgrade, idempotent: schema, column comments, curated views, `mcp_reader` role and `mcp` user, per-signal retention. See [ClickHouse maintenance job](#clickhouse-maintenance-job) |
| CronJob (optional) | `clickhouse-backup` | ClickHouse-native scheduled backups to S3-compatible storage |
| ConfigMap | `clickhouse-maintenance` | The SQL files and `clickhouse-maintenance.sh` the Job runs |
| CronJob | `detection` | Evaluates enabled SQL detectors on the configured schedule |
| ConfigMap | `detection` | Runner and SQL files for enabled detectors |

## PVCs / Volumes

### ClickStack

| Mount path in pod | Volume source | Access mode | Purpose |
|---|---|---|---|
| `/var/lib/clickhouse` | PVC `clickhouse-data` | ReadWriteOnce | ClickHouse table data and WAL |
| `/var/lib/vector-geoip` (read-only to Vector, gateway pod) | per-pod `emptyDir` | — | MMDB files downloaded by the gateway init container; an unavailable DB-IP download leaves it empty |
| `/var/lib/vector` (gateway pod) | `emptyDir` | — | Vector file checkpoints, private to each pod; the sink buffer is in memory |

These workloads are now templated behind `observability.enabled`. For production,
you can still choose operator-managed components, but this chart provides an
in-chart baseline deployment.

## Configuration

### ClickHouse backups

The optional backup CronJob uses the ClickHouse image already pinned in
`observability.clickhouse.image`. It writes a full backup every
`fullEveryDays` UTC days, anchored to Unix epoch day zero, at
`<url>/full-<YYYYMMDD>`; all other runs are written to
`<url>/incr-<YYYYMMDDTHHMMSSZ>` and reference that full path. These deterministic
date-derived paths avoid
bucket listing and marker state. Before each incremental, the Job uses
ClickHouse's `s3` table function to check for the base backup's table metadata
files; when none are found, the Job logs that fact and writes a full backup instead. Give the
bucket lifecycle policy responsibility for retention; the chart never deletes
backups.

| Value | Default | Meaning |
|---|---:|---|
| `observability.clickhouse.backup.enabled` | `false` | Enable the CronJob |
| `schedule` | `30 2 * * *` | Cron schedule |
| `url` | `""` | S3-compatible bucket/prefix, without a trailing slash |
| `existingSecret` | `""` | Optional Secret containing `access-key-id` and `secret-access-key` |
| `accessKeyId`, `secretAccessKey` | `""` | Credentials used when no existing Secret is supplied |
| `fullEveryDays` | `7` | Positive number of days between full backups |
| `tables` | `[]` | Tables in `default`; empty backs up the whole `default` database |

ClickHouse `BACKUP` has no query parameter mechanism for S3 credentials. The
script writes the statement to a mode-0600 temporary query file and passes it
with `--queries-file`; credentials are not placed in process arguments or
printed by the script. Prefer `existingSecret` in production. Incremental
backups depend on their corresponding full backup, so lifecycle rules must
expire a full and its incrementals together.

Restore while collectors are stopped so they do not recreate or write tables
during the restore. Use the same endpoint and credentials as the CronJob. For
one table, restore from the desired backup directory (the example uses an
incremental backup; ClickHouse follows its `base_backup` chain). Full backups
use `full-<YYYYMMDD>` and incrementals use `incr-<YYYYMMDDTHHMMSSZ>`:

```sql
RESTORE TABLE default.otel_traces
FROM S3('https://s3.example.org/bucket/kramerius-clickhouse/incr-20261220T023000Z',
        'ACCESS_KEY_ID', 'SECRET_ACCESS_KEY');
```

For everything in the backup:

```sql
RESTORE DATABASE default FROM S3('https://s3.example.org/bucket/kramerius-clickhouse/full-20261219',
                                 'ACCESS_KEY_ID', 'SECRET_ACCESS_KEY');
```

Run these through `clickhouse-client` from a protected query file, not with
credentials on the command line. Resume the collectors after the restore has
completed and verify their tables before re-enabling traffic.

### Durability

Two persistent volumes are outside the NFS snapshot story:

| Volume | Cost of loss |
|---|---|
| `clickhouse-data` | Months of telemetry disappear, including detector baselines and history used by the MCP client; it cannot be rebuilt. |
| `gateway-redis-data` | The operator-curated `gw:state` (bans, rules and profiles) is lost. Redis now migrates RDB data to AOF on first start; see `files/gateway/redis-start.sh`. |

Choose and record one approach for each: move it to a snapshotted storage
class, use the ClickHouse backup above where supported, or explicitly accept
the loss exposure. Redis AOF reduces the unclean-stop window but is not a
snapshot or an off-volume backup.

### ClickStack (Vector + ClickHouse + HyperDX)

The chart now renders baseline manifests for Vector + ClickHouse + HyperDX when
`observability.enabled=true`. `values.part.yaml` in this feature documents the
value structure used by those templates.

Key analytics dimensions targeted:
- Request rates (requests/second, windowed)
- HTTP status code distribution (2xx/3xx/4xx/5xx)
- HTTP method distribution
- Latency percentiles: p50, p95, p99
- Download volume (bytes sent) per endpoint
- Private vs. public IP classification (`is_private_ip`)
- Geographic enrichment: continent, country, city, organisation (`organization`)
- Referer and user-agent breakdowns
- SLA-style aggregations (error budget burn rate)

### Credentials

The ClickHouse admin credentials reach every consumer — ClickHouse itself,
HyperDX, the gateway's Vector sidecar, the OTEL collector and the maintenance
Job — through one Secret, `clickhouse-credentials`, with keys
`CLICKHOUSE_USER` and `CLICKHOUSE_PASSWORD`. Those are the names all of them
read natively: Vector and the collector substitute `${CLICKHOUSE_PASSWORD}` /
`${env:CLICKHOUSE_PASSWORD}` into their config, and `clickhouse client` reads
them itself, so no pod spec, ConfigMap or command line carries the password.
The HyperDX API key gets the same treatment in the `hyperdx` Secret
(`HYPERDX_API_KEY`).

```yaml
observability:
  clickhouse:
    existingSecret: clickhouse-admin   # keys CLICKHOUSE_USER, CLICKHOUSE_PASSWORD
  hyperdx:
    existingSecret: hyperdx-api        # key HYPERDX_API_KEY
```

Prefer `existingSecret` in production. A Secret the chart renders is still
stored, base64-encoded, in the `kubectl.kubernetes.io/last-applied-configuration`
annotation by client-side apply, so anyone who can read the Secret object's
metadata can read the password. Changing `user`/`password` in values rolls
every consumer through a checksum; after rotating an `existingSecret`, restart
ClickHouse, HyperDX, the collector and the gateway yourself.

### Retention

`observability.clickhouse.retentionDays` is the fallback; `retention` splits it per
signal, because one number is wrong in both directions once logs and metrics exist —
90 days of DEBUG logs is expensive, and 90 days of metrics is too short to compare
against last quarter.

```yaml
observability:
  clickhouse:
    retentionDays: 90      # fallback for anything not named below
    retention:
      accessLogs: 90
      traces: 14           # bulkiest signal; raw spans are for live investigation
      logs: 30
      metrics: 400         # cheap, and the only signal worth year-over-year
```

Omit a key to fall back to `retentionDays`; `0` is a valid explicit value and
removes the TTL. The collector creates the `otel_*` tables with these values, but it
only does so once, so `clickhouse-maintenance` re-applies them with `MODIFY TTL` to any
existing table whose TTL differs — the chart does not own the DDL of the
collector-created tables, so that is the only way to change their retention after
creation. Tables that already match are left alone, because `MODIFY TTL` rewrites every
part of the table.

Lowering a retention deletes the data now outside it on the next deploy.

### Outside-in blackbox probes

The optional `blackbox-vector` Deployment polls the configured external probe API and
stores one row per source and probe in `default.blackbox_measurements`. The shipped
`dk` source is botthecurator's `/api/client/dk/measurements` endpoint. Its `status`
value is preserved verbatim: `MOŽNÝ PROBLÉM` is the upstream probe's own judgment,
not a status derived by this chart. The rolling API window means polls overlap;
`ReplacingMergeTree` deduplicates identical `(source, probe, timestamp)` keys when
queried with `FINAL` (or through `v_blackbox`).

```yaml
observability:
  blackbox:
    enabled: true
    sources:
      - name: dk
        url: https://botthecurator.osdd.mzk.cz/api/client/dk/measurements
        intervalSecs: 60
        existingSecret: "" # optional Secret with key `token`
```

This feature is off by default because it depends on an external service and creates
outbound traffic. A source may use its own existing Secret for a bearer token. The
`blackbox` detector is separately disabled by default; enable it only after ingestion
is configured. It fires after `MOŽNÝ PROBLÉM` persists for `sustainedMinutes`, or when
T2 stays above `latencyFactor` times its 24-hour median for that interval. External
probe outages can make this detector noisy, so tune it against collected data first.

| Value | Default | Purpose |
|---|---:|---|
| `observability.blackbox.enabled` | `false` | Runs the one-replica Vector poller. |
| `observability.blackbox.sources[].name` | `dk` | Stable source label. |
| `observability.blackbox.sources[].url` | botthecurator API | JSON array endpoint. |
| `observability.blackbox.sources[].intervalSecs` | `60` | Poll cadence in seconds. |
| `observability.blackbox.sources[].existingSecret` | `""` | Optional Secret containing `token`. |
| `observability.clickhouse.retention.blackbox` | `90` | Measurement retention in days; `0` disables TTL. |
| `observability.detection.detectors.blackbox.enabled` | `false` | Enables the outside-in detector. |
| `observability.detection.detectors.blackbox.sustainedMinutes` | `10` | Required sustained status/latency duration. |
| `observability.detection.detectors.blackbox.latencyFactor` | `2` | T2 multiplier over its rolling 24-hour median. |

### GeoIP Enrichment

GeoIP enrichment is always active when `observability.enabled=true`. Two
[DB-IP free](https://db-ip.com/db/lite/ip-to-city) databases are downloaded
automatically each time a gateway pod starts:

| File | Source database | Fields populated |
|---|---|---|
| `/var/lib/vector-geoip/geoip.mmdb` | DB-IP City Lite | `continent_code`, `country_code`, `city_name` |
| `/var/lib/vector-geoip/asn.mmdb` | DB-IP ASN Lite | `organization` |

DB-IP publishes new databases monthly. Running pods keep the databases they downloaded at startup;
the next gateway pod start downloads the then-current month. If a download fails, the init
container logs the failure and the gateway still starts, with empty GeoIP fields. If either MMDB is
missing, Vector uses the rendered fallback pipeline, which omits the unavailable table lookups.
Private IPs skip the lookup entirely. Vector's access-log buffer is in memory and its file checkpoints live in a
per-pod `emptyDir`; there is no shared `vector-data` PVC.

The `nginx_access_logs` ClickHouse table schema:

```sql
CREATE TABLE default.nginx_access_logs
(
    timestamp                 DateTime64(3),
    remote_addr               String,
    is_private_ip             Bool                   DEFAULT false,
    request_method            LowCardinality(String),
    request_uri               String,
    path                      String,
    query_params              String                 DEFAULT '',
    endpoint                  LowCardinality(String) DEFAULT 'unknown',
    status                    UInt16,
    body_bytes_sent           UInt64,
    response_time_ms          UInt32,
    http_referer              String,
    http_user_agent           String,

    continent_code            LowCardinality(String) DEFAULT '',
    country_code              LowCardinality(String) DEFAULT '',
    city_name                 String                 DEFAULT '',
    organization              String                 DEFAULT '',
    actor                     LowCardinality(String) DEFAULT '',
    rl_client                 String                 DEFAULT '',  -- added in chart 1.3.3

    -- added in chart 1.4.0
    trace_id                  String                 DEFAULT '',
    upstream_response_time_ms UInt32                 DEFAULT 0,
    upstream_addr             String                 DEFAULT '',
    upstream_status           UInt16                 DEFAULT 0,
    cache_status              LowCardinality(String) DEFAULT '',

    -- client fingerprint, added in chart 1.4.0 (see "Finding botnets" below)
    request_length            UInt32                 DEFAULT 0,
    http_accept               LowCardinality(String) DEFAULT '',
    http_accept_language      LowCardinality(String) DEFAULT '',
    http_accept_encoding      LowCardinality(String) DEFAULT '',
    http_sec_ch_ua            LowCardinality(String) DEFAULT '',
    http_sec_ch_ua_mobile     LowCardinality(String) DEFAULT '',
    http_sec_ch_ua_platform   LowCardinality(String) DEFAULT '',
    http_sec_fetch_site       LowCardinality(String) DEFAULT '',
    http_sec_fetch_mode       LowCardinality(String) DEFAULT '',
    http_sec_fetch_dest       LowCardinality(String) DEFAULT '',
    http_x_forwarded_for      String                 DEFAULT '',
    has_cookie                Bool                   DEFAULT false,
    header_names              String                 DEFAULT '',
    hdr_fp                    LowCardinality(String) DEFAULT '',
    extra_headers             Map(LowCardinality(String), String) DEFAULT map()
    ,client_app               LowCardinality(String) DEFAULT '' -- self-declared
    ,ua_class                 LowCardinality(String) DEFAULT '' -- files/observability/ua-classes.txt
)
ENGINE = MergeTree()
PARTITION BY toDate(timestamp)
ORDER BY (timestamp, status)
TTL toDateTime(timestamp) + INTERVAL <retention.accessLogs> DAY;
```

`rl_client` is the address used for rate limiting: the reader IP from `CDK-TOKEN-PARAMETERS` when the
request came from a trusted proxy, otherwise `remote_addr` (empty for rows that skip rate limiting).

`remote_net` is computed by ClickHouse from `remote_addr` as an IPv4 `/24` or IPv6 `/48`.
`ua_class` uses the first case-insensitive match in `files/observability/ua-classes.txt`; it is based
only on the User-Agent string, so forged values get the class they claim. Compare it with `hdr_fp`
and the Sec-* fields. `client_app` records the self-declared `X-Kramerius-Client-App` header; it
identifies callers but grants no trust.

#### Personal data

An IP address and the request fingerprint beside it are personal data. Set
`observability.clickhouse.anonymizeAfterDays` to a whole number of days (0 disables clearing; the
minimum enabled value is 1 day). ClickHouse then resets `remote_addr`, `rl_client` and
`http_x_forwarded_for` to their defaults after that period. `remote_net`, ASN (`organization`),
country and `hdr_fp` remain for aggregate analysis. After the window, count clients with
`uniq(remote_net)` and `hdr_fp`, not `remote_addr`. Choosing N is the operator's legal decision;
the chart does not determine the applicable retention period.

### Finding botnets

A crawler fleet spread over thousands of addresses rotates IPs and User-Agents,
but not the HTTP library it runs on: the set of headers it sends and their exact
values stay the same. Every access-log row therefore carries the client's
fingerprint:

- `header_names` — the names of the headers the client sent, sorted, without
  those the ingress adds (`gateway.accessLog.fingerprintIgnoreHeaders`).
- `hdr_fp` — MD5 of `header_names` plus the exact `Accept`, `Accept-Language`
  and `Accept-Encoding`. The cohort key: same library, same configuration.
- `Accept*`, `Sec-CH-UA*` and `Sec-Fetch-*` verbatim. Current browsers send
  `Sec-Fetch-*` on every request and Chromium sends `Sec-CH-UA`; scripts almost
  never do, so a Chrome User-Agent without them is a forged one.
- `has_cookie` — whether a cookie was sent; its value is never logged.
- `http_x_forwarded_for` — the chain as received, to spot open proxies and
  forged headers. `request_length` — request size in bytes.
- `extra_headers` — any header listed in `gateway.accessLog.extraHeaders`, as a
  Map (`extra_headers['dnt']`). Credentials are refused at render time. A TLS
  fingerprint (JA3/JA4) can only be computed where TLS ends; if an edge in front
  forwards one as a header, list it here.

`v_header_cohorts_1h` groups by `hdr_fp` per hour with distinct IPs, ASNs,
countries, User-Agents and endpoints, plus the share rejected, with a cookie
and with `Sec-Fetch-*`:

```sql
SELECT hdr_fp, sum(requests) AS requests, max(ips) AS ips, max(asns) AS asns,
       any(sample_user_agent), any(header_names)
FROM default.v_header_cohorts_1h
WHERE hour >= now() - INTERVAL 1 DAY
GROUP BY hdr_fp
HAVING ips >= 100
ORDER BY ips DESC LIMIT 20;
```

One fingerprint shared by hundreds of addresses across many ASNs, with no cookie
and no `Sec-Fetch-*`, is a fleet. Many browsers share a fingerprint too, so
check that `endpoints` is narrow and `asns` broad before treating it as one.

Every column carries a `COMMENT` describing its unit and any caveat. That is not
decoration: `mcp-clickhouse`'s `list_tables` returns the comments, so they are the
only schema documentation an LLM client ever reads.


Dashboards in HyperDX are greenfield for this migration.

### OpenTelemetry — traces, logs and metrics

OTEL is configured under `observability.otel`. With
`observability.otel.collector.enabled=true`, agents export to the in-cluster
collector, which applies tail sampling to traces and forwards all three signals
to ClickHouse.

#### Signals

`observability.otel.signals` is the chart-wide default; each per-component block
may override any subset via its own `signals:` key (deep merge, component wins).
A single helper resolves both, so the three signals cannot drift between
components.

| Signal | Table | Default | Notes |
|---|---|---|---|
| traces | `otel_traces` | on | Tail-sampled in the collector |
| logs | `otel_logs` | off | Never sampled; largest volume increase available here |
| metrics | `otel_metrics_gauge`, `_sum`, `_histogram`, … | off | Cheapest signal; the only one worth a year of retention |

The collector renders a `logs` or `metrics` pipeline when **any** instrumented
component enables that signal — not only when the chart-wide default does.
Otherwise a per-component override would produce telemetry the collector then
drops.

Two things gate logs that are easy to miss:

- **`logging.properties` is the outer gate.** The appender instrumentation
  exports what the logging framework *emits*. This chart mounts
  `loggingProperties` (falling back to `defaultLoggingProperties`) over Tomcat's
  own `logging.properties`, and both default to `""` — an empty file. Until that
  is set to something sensible, `signals.logs.enabled: true` may produce very
  little. Check the `ScopeName` values in `otel_logs` on first deploy before
  narrowing anything.
- **Tomcat's own log files are not collected.** `/usr/local/tomcat/logs` is
  mounted to an NFS/PVC volume on public, curator, process-manager and every
  worker group, and nothing reads it. The OTEL appender route is the only path
  from JVM logs into ClickHouse in this chart.

#### Pre-sampling aggregates (spanmetrics)

`observability.otel.collector.spanMetrics.enabled` (default **true**) adds the
`spanmetrics` connector on a pipeline with **no sampler**, alongside the sampled
one that writes raw spans:

```
otlp ──┬─► memory_limiter ─► tail_sampling ─► batch ─► clickhouse      (otel_traces, sampled)
       └─► memory_limiter ─────────────────────────► spanmetrics ─┐
                                                                  ├─► clickhouse/metrics
                                          otlp metrics ───────────┘
```

This exists because tail sampling and counting are incompatible. The sampler
keeps all errors, all slow traces and a small percentage of the rest — correct
for triage, fatal for "how many storage reads does one request cause", which is
the shape of the bug class upstream #1339 belongs to. A generic SQL client has no
way to tell it is reading a sample.

Measured on a synthetic run of 402 spans through this exact config: `otel_traces`
received **2**, the connector counted **402**.

| Metric | Table | Type |
|---|---|---|
| `traces.span.metrics.calls` | `otel_metrics_sum` | Delta sum |
| `traces.span.metrics.duration` | `otel_metrics_histogram` | Delta histogram, **milliseconds** |

Details that matter when querying:

- **Delta temporality**, not cumulative — so an exact count over any window is a
  plain `sum()`, not a windowed difference.
- **Duration is in milliseconds.** `otel_traces.Duration` is nanoseconds.
- Dimensions are `service.name`, `span.name`, `span.kind`, `status.code` from the
  connector, plus whatever is listed in `spanMetrics.dimensions`. Each added
  dimension multiplies series cardinality — never add anything unbounded such as
  a URL or a PID.
- **Exemplars are on**, so a histogram bucket carries `TraceId`s pointing back at
  real spans in `otel_traces` while they are still inside the 14-day window.
- `Min`/`Max` are **not** populated on explicit-bucket histograms; those columns
  are always 0, which is why `v_span_latency_5m` has no max column. For the true
  tail use `v_slow_traces` — tail sampling keeps every slow trace, so it is the
  right table for the worst case and the wrong one for counting.

This is also what makes `retention.traces: 14` a safe trade: the exact aggregates
survive at `retention.metrics` (400 days) while raw spans expire.

`service.version` is set from each component's `image.tag`, and
`deployment.environment` from `observability.environment`. Both land as resource
attributes, which is what makes `v_release_compare` — "did this regression start
with the 7.2.2 rollout" — answerable in SQL.

#### Data flow

```mermaid
flowchart TD
  T[Tomcat pod
public / curator / process-manager / worker-*
OTEL javaagent] -->|OTLP gRPC :4317| C[OTEL Collector
otel-collector.<namespace>.svc.cluster.local:4317]
  C -->|clickhouse exporter TCP :9000| CH[ClickHouse
otel_traces table]
  CH --> H[HyperDX / direct ClickHouse SQL
trace explorer, latency percentiles, error rates]
```

JVM agents always export to the OTEL Collector (`otel-collector.<namespace>.svc.cluster.local:4317`).
The collector writes to ClickHouse via the contrib `clickhouse` exporter (TCP 9000), which creates
the `otel_traces` table automatically.

#### Prerequisites

1. **javaagents PVC configured** — the `storages.javaagents` volume must be
   configured and contain the OTEL agent jar. Without it the OTEL jar cannot be
   mounted into Tomcat pods.

2. **OTEL javaagent JAR in the javaagents PVC** — copy the
   `opentelemetry-javaagent.jar` (or whichever filename you set as
   `observability.otel.jarName`) into the PVC before enabling any component.
   The jar is mounted as a separate file alongside any other javaagents already
   present in the PVC.

3. **Collector required** — enable `observability.otel.collector.enabled=true`.
   Without the collector there is no path from JVM agents to ClickHouse.

#### Configuration

```yaml
observability:
  otel:
    # JAR filename inside the javaagents PVC (must be pre-populated).
    jarName: opentelemetry-javaagent.jar

    # Transport: grpc (default) or http/protobuf
    protocol: grpc

    collector:
      enabled: true
      # Tail-sampling tuning
      decisionWait: 10s
      numTraces: 50000
      expectedNewTracesPerSec: 1000
      latencyThresholdMs: 1000
      probabilisticPercentage: 10

    # Enable per component. Resource attributes are set automatically:
    #   otel.service.name  = component identifier (e.g. "kramerius-public")
    #   otel.service.instance.id = pod name (e.g. "kramerius-public-0")
    #   host.name = pod name (e.g. "kramerius-public-0")

    krameriusPublic:
      enabled: true
      # Restrict instrumentation to specific methods (optional).
      # Format: "fully.qualified.ClassName[method1,method2]"
      includeMethods: []

    krameriusCurator:
      enabled: true
      includeMethods: []

    processManager:
      enabled: false
      includeMethods: []

    # Worker groups: add an otel block per group entry in workerGroups.
    # Groups without an otel block fall back to workersDefault.
    workersDefault:
      enabled: false
      includeMethods: []
```

#### Service naming

Each enabled component is identified in traces by two resource attributes:

| Attribute | Value | Example |
|---|---|---|
| `service.name` | Fixed component label | `kramerius-public`, `worker-curator` |
| `service.instance.id` | Pod name (ordinal suffix) | `kramerius-public-0`, `worker-curator-1` |
| `host.name` | Pod name (ordinal suffix) | `kramerius-public-0`, `worker-curator-1` |

These are set via `-Dotel.*` JVM flags injected into `CATALINA_OPTS` (or
`JAVA_OPTS` for process-manager) by the chart — no manual configuration is
needed.

#### Tail sampling

Tail sampling is implemented in the in-cluster OTEL Collector pipeline
(`tail_sampling` processor). The generated baseline policy keeps:
- error traces
- slow traces (latency threshold)
- probabilistic sample of the rest

You can override the entire collector config via `observability.otel.collector.config`.

#### Querying traces in ClickHouse

Spans are written by the collector's `clickhouse` exporter to `default.otel_traces`.
(Not `system.opentelemetry_span_log` — that is ClickHouse's own internal span log for
queries against ClickHouse itself, and is unrelated to the JVM agents.)

```sql
-- Recent slow spans for kramerius-public. Duration is NANOSECONDS.
SELECT
    ServiceName,
    SpanName,
    SpanAttributes['http.url'] AS url,
    Duration / 1e6             AS duration_ms
FROM default.otel_traces
WHERE ServiceName = 'kramerius-public'
  AND Timestamp >= now() - INTERVAL 1 DAY
  AND Duration > 500000000
ORDER BY Timestamp DESC
LIMIT 50;

-- Error rate by component over the last hour.
-- Ratios are safe on a sampled table; raw counts are not.
SELECT
    ServiceName,
    countIf(StatusCode = 'STATUS_CODE_ERROR')      AS errors,
    count()                                        AS total,
    round(errors / total * 100, 2)                 AS error_pct
FROM default.otel_traces
WHERE Timestamp >= now() - INTERVAL 1 HOUR
GROUP BY ServiceName
ORDER BY error_pct DESC;
```

**`otel_traces` is tail-sampled** — all errors, all slow traces, and a small
percentage of the rest. Never count requests from it; count them from
`nginx_access_logs`, which is complete. The same warning is in the table's column
comments and in `default.schema_notes`, because a generic SQL client has no other
way to know.

### Correlating the gateway with the application

`nginx_access_logs.trace_id` joins to `otel_traces.TraceId` and `otel_logs.TraceId`.

The gateway's `$request_id` is already 16 random bytes hex-encoded — exactly a W3C
trace-id. `gateway_common.set_traceparent()` reads it once in the `access_by_lua`
phase and writes both `$trace_id` (logged) and `$traceparent` (sent upstream); the
javaagent's default propagator adopts that as the parent of every span it emits.

The single read matters. nginx only caches a variable it has *indexed* — one that
appears in a directive — and an uncached read of `$request_id` mints fresh random
bytes each time. Logging `$request_id` directly instead of `$trace_id` would work
only for as long as `$request_id` stayed in the `log_format`, and would break
silently otherwise.

Any `traceparent` the client sent is overwritten: at the edge it is untrusted input.

```sql
-- Gateway view and application view of the same request
SELECT
    a.timestamp, a.endpoint, a.status,
    a.response_time_ms          AS gateway_ms,
    a.upstream_response_time_ms AS app_ms,
    a.upstream_addr             AS served_by,
    t.SpanName, t.Duration / 1e6 AS span_ms
FROM default.nginx_access_logs AS a
LEFT JOIN default.otel_traces AS t ON t.TraceId = a.trace_id
WHERE a.timestamp >= now() - INTERVAL 1 HOUR
  AND a.trace_id != ''
ORDER BY a.response_time_ms DESC
LIMIT 20;
```

`response_time_ms - upstream_response_time_ms` separates "the app got slow" from
"the app is fine and requests are queueing at the gateway" — a different incident
with a different first move, and indistinguishable before 1.4.0.

## mcp-clickhouse — read-only MCP server

`observability.mcp.enabled=true` deploys
[`mcp-clickhouse`](https://github.com/ClickHouse/mcp-clickhouse), so an MCP client
(Claude Code, an IDE) can query the telemetry directly over streamable HTTP.

Image: `ghcr.io/clickhouse/mcp-clickhouse` — versioned tags, multi-arch. Not Docker
Hub `mcp/clickhouse`, which publishes only `latest` and lags a long way behind.

### The schema is the tool surface

The server exposes exactly **three** tools — `run_query`, `list_databases`,
`list_tables`. There is nowhere to put domain logic, so everything a client needs
to know has to live in ClickHouse itself:

| Mechanism | Created by | Why |
|---|---|---|
| `v_*` views | `clickhouse-maintenance` | Pin the schema so a client cannot invent columns; make the common question one cheap call |
| Column `COMMENT`s | `clickhouse-maintenance` | Returned verbatim by `list_tables`. Carry units (ms vs ns) and the sampling warning |
| `default.schema_notes` | `clickhouse-maintenance` | Time columns, join keys, units, retention, and "never count from `otel_traces`" |

Views that depend on collector-created tables (`otel_traces`, `otel_logs`) are
created only once those tables exist. The exporter creates them when the
collector starts, and `clickhouse-maintenance` waits for them
(`observability.clickhouse.maintenance.tableWaitSeconds`, default 300) before
creating the views; anything still missing is reported in its log and created
by the next deploy.

| View | Answers |
|---|---|
| `v_endpoint_latency_5m` | p50/p95/p99, request rate, error ratio per endpoint, 5-minute buckets |
| `v_error_budget` | Hourly failure ratio per endpoint |
| `v_upstream_balance` | Requests and latency per upstream pod — sticky-balancer hot-spotting |
| `v_cache_effectiveness` | Cache hit ratio per endpoint |
| `v_header_cohorts_1h` | Per header fingerprint and hour: distinct IPs, ASNs, User-Agents — botnet cohorts |
| `v_agent_traffic_1h` | Per hour, UA class, declared client app and surface: requests, distinct IPs, error ratio and p95 latency |
| `v_slow_traces(from, to)` | Root spans joined back to the complete access log on `trace_id` |
| `v_span_fanout(from, to)` | Spans and distinct span names per trace — the fan-out / N+1 detector |
| `v_span_latency_5m` | **Exact, pre-sampling** call counts and latency histogram per service × span × route |
| `v_span_call_rate` | **Exact** call and error counts per span |
| `v_release_compare` | Any span metric split by `service.version`, for before/after a deploy |
| `v_logs_errors` | `otel_logs` at ERROR and above, grouped by exception type |

`v_slow_traces` and `v_span_fanout` are parameterized views. Without a range they
would read `otel_traces` in full — a join's right side and a pre-aggregation see
no outer `WHERE` — so the range is a required argument:

```sql
SELECT * FROM default.v_slow_traces(from = '2026-11-20 10:00:00', to = '2026-11-20 11:00:00')
ORDER BY duration_ms DESC LIMIT 20;
```

### Access control

The server connects as a dedicated ClickHouse user, **not** the admin account the
rest of the stack uses:

- role `mcp_reader`: `GRANT SELECT` on `default` and `system`, with
  `system.users` revoked. Nothing else.
- settings profile `mcp_profile`: `max_execution_time`, `max_result_rows`,
  `max_result_bytes`, `max_rows_to_read`, `max_memory_usage` — as constraints
  (`MIN 1 MAX n`), so a query cannot lift them with `SETTINGS … = 0`, even when
  sent directly with the `mcp` credentials rather than through the MCP server.
- quota `mcp_quota`: 1000 queries and 1800 execution-seconds per hour.

The grants are the boundary. `CLICKHOUSE_ALLOW_WRITE_ACCESS=false` and the
per-query `readonly=1` the server sends are a second layer, and upstream is
explicit that they are best-effort.

The role needs SQL-driven access management, so the ClickHouse StatefulSet gets
`CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1` when MCP is enabled. Note the variable
name — the image entrypoint reads `CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT`, not
`CLICKHOUSE_ACCESS_MANAGEMENT`.

Profile, role and quota live in `mcp-access.sql`, a separate maintenance step
from the schema: `clickhouse client --queries-file` stops at the first failing
statement, so a failure there must not cost the views. Each object is created if
missing and then `ALTER`ed, so a changed `queryTimeout` reaches an existing
installation on the next deploy.

The `mcp` user itself is created by the `clickhouse-maintenance` Job, which
reads the password from the Secret rather than the ConfigMap, so it never
appears in plaintext alongside the DDL. It re-sets the password on every
deploy. Rotating the chart-managed password is a deploy anyway and also
restarts the mcp-clickhouse pod through its checksum; after rotating an
`existingSecret`, sync or upgrade the release and restart the Deployment.

### Host allowlist

`CLICKHOUSE_MCP_ALLOWED_HOSTS` is **mandatory**: the server binds `0.0.0.0` and
refuses to infer a public Host from a wildcard bind, so without it every request
is rejected with `421`. The chart emits loopback, the Service DNS names and
`networking.mcp.host`; add anything else to `observability.mcp.extraAllowedHosts`.
Only exact (`mcp.example.com`) and any-port (`localhost:*`) forms are accepted —
there is no wildcarding of the domain part.

### Probes

Unlike the other observability workloads this Deployment has probes, because
`/health` is unauthenticated, exempt from Host validation, and returns 503 when
ClickHouse is unreachable — so readiness reports a bad password as `NotReady`
instead of as a confusing tool error. Liveness is a TCP check, not `/health`:
restarting this pod does not fix a ClickHouse outage.

The readiness probe has one consequence for plain Helm: `helm install|upgrade
--wait` (and `--atomic`) waits for every Deployment to be Ready *before* running
post-install/post-upgrade hooks, while this pod becomes Ready only after the
`clickhouse-maintenance` hook has created the `mcp` user. On the first deploy
that enables MCP, run without `--wait`, or enable MCP in a second upgrade.
ArgoCD is unaffected: it runs the hook as a Sync hook.

### Connecting

By default the server is ClusterIP only:

```bash
kubectl port-forward svc/mcp-clickhouse 8000:8000
# then http://localhost:8000/mcp
```

With `networking.mcp.host` set, it is also exposed through an Ingress/HTTPRoute:

```bash
claude mcp add --transport http kramerius-ch \
  https://mcp.k7.example.com/mcp \
  --header "Authorization: Bearer $TOKEN"
```

The MCP endpoint is `/mcp`; `/health` is separate and needs no token.

### Security note

The chart has no ingress-level auth by design. When the MCP host is exposed, the
bearer token in `observability.mcp.authToken` is the only thing between the
internet and the telemetry database. To put an OIDC proxy in front, add the
auth-url / auth-signin annotations to `networking.mcp.annotations`.

## System log tables

ClickHouse keeps its own telemetry in `system.*` tables (`text_log`, `trace_log`,
`metric_log`, `asynchronous_metric_log`, `latency_log`, `query_log`, `part_log`, …).
The server image enables them and creates them **without a TTL**, so they grow without
bound. Two effects, both observed on this deployment:

- On an instance with little query traffic, the merges needed to maintain these tables
  become the dominant CPU consumer — a development instance holding 6 MiB of telemetry
  had accumulated **162 GiB** of `system.*` data and ran 30+ concurrent merges
  continuously, none of them touching actual data.
- `system.text_log` is a copy of the server log, and the image default log level is
  `trace`, so it grows fastest of all — ~6,500 rows/minute on an otherwise idle server.

`observability.clickhouse.systemLogs` renders `config.d/system-logs.xml` to bound them:

```yaml
observability:
  clickhouse:
    systemLogs:
      level: information     # image default is "trace"
      textLog: false         # renders <text_log remove="1"/>
      retention:             # days; 0 disables the TTL for that table
        traceLog: 3
        metricLog: 7
        asynchronousMetricLog: 7
        latencyLog: 7
        queryLog: 14
        partLog: 14
```

### Existing instances — one-time manual cleanup

**A `system_log` config only takes effect when ClickHouse CREATES the table.** Existing
tables keep the definition they were created with. On the first restart after these
values change, the server **renames** each mismatched table to `<name>_0` and creates a
fresh one. The renamed copy keeps all its data, receives no writes, and is covered by no
TTL. `<text_log remove="1"/>` similarly stops the server writing `text_log` but leaves
the existing table on disk.

The backlog of an existing instance therefore moves into those copies on the restart,
and dropping them is all the cleanup needed. The chart does not do this for you — it
drops tens of GiB, so it is a step to take deliberately, once, **after** the first
deploy that introduces `systemLogs` (and again after any later change to it, since that
renames the affected tables again):

```sql
-- 1. What is left over. Renamed copies end in _<N>; text_log is dead when textLog: false.
SELECT name, formatReadableSize(total_bytes) AS size
FROM system.tables
WHERE database = 'system'
  AND (match(name, '_log_[0-9]+$') OR name = 'text_log')
  AND engine LIKE '%MergeTree'
ORDER BY total_bytes DESC;

-- 2. Drop them. The copies are routinely above the 50 GB max_table_size_to_drop
--    guard, which is overridden for these statements only.
DROP TABLE system.text_log_0  SYNC SETTINGS max_table_size_to_drop = 0;
DROP TABLE system.trace_log_0 SYNC SETTINGS max_table_size_to_drop = 0;
-- ... one per row above; include system.text_log itself when textLog: false
```

If a table you expect in step 1 is missing, the server has not flushed to it since the
restart yet; `SYSTEM FLUSH LOGS` forces the rename. Server upgrades leave `_<N>` copies
behind the same way, so the same query finds those too.

Keep `query_log` and `part_log` unless disk is critical — they are the only record of
what the instance has actually been doing.

## Detection

Gateway automatic-ban detection is a separate, opt-in CronJob named `autoban`.
It uses the detector ClickHouse credential to read bounded access-log windows and
insert decisions into `default.gw_decisions`; the detector account receives INSERT
on that table only when `gateway.autoBan.enabled` is true. The policy store owns
the restricted PostgreSQL writer and enforcement state. See the [gateway automatic
ban configuration](../gateway/README.md#automatic-ban-detection) for values and
the month-long dry-run rollout.

When `observability.detection.enabled=true`, a CronJob runs each enabled SQL
detector on the configured schedule. The detector account can read telemetry and
write only `default.detections`; each notification includes the SQL that found
the condition. The runner sends messages only for `ok → firing` and
`firing → ok` transitions, so a continuing fault does not repeat every run.

### Roll out dry first

Keep `webhookUrl` empty for the first week. Evaluations still update
`default.detections`, while transitions are logged as `dry-run`; tune the
thresholds against those results before adding a Slack incoming webhook. A
webhook URL is a credential: store it in `observability.detection.existingSecret`
under `webhook-url`, or set `webhookUrl` and let the chart create the Secret.
The Secret also needs `clickhouse-password`; alternatively provide that value
directly through `clickhousePassword`. Rotating an externally managed Secret
requires restarting the CronJob's pods so the next run reads the new value.

| Detector | Source | Fires on |
|---|---|---|
| `latency-regression` | `nginx_access_logs` (five-minute buckets) | p99 above the average same hour-of-week slot from the prior three weeks for each sustained bucket. |
| `span-fanout` | `otel_metrics_sum` (spanmetrics call counts) | Exact calls per route request up by the configured percentage over the same 24 hours one week earlier. |
| `new-exception` | `v_logs_errors` | An exception type seen in the current hour and absent from the configured lookback. |
| `upstream-skew` | `v_upstream_balance` | A pod takes too large a fraction of requests, or gateway p95 exceeds upstream p95 by the queue threshold. |
| `header-cohort` | `nginx_access_logs` | One header fingerprint has many IPs and ASNs, few cookies, and a narrow endpoint set, and few of its IPs browse other endpoints. |
| `foreign-fleet` | `nginx_access_logs`, `crawler_verifications` | One header fingerprint has many IPs, no cookies, no local addresses or browser languages, and many documents; self-declared and DNS-verified crawlers are skipped. |
| `forged-ua` | `nginx_access_logs` | A Chrome/Chromium/Edge 90+ claim has no `Sec-CH-UA` or `Sec-Fetch-Site` headers. |
| `fake-crawler` | `nginx_access_logs`, `crawler_verifications` | A declared Googlebot or Bingbot address has reverse DNS that does not verify. DNS errors remain unknown and do not fire. |
| `error-budget-burn` | `nginx_access_logs` | An endpoint's 5xx ratio burns the error budget faster than both the 1 h and 6 h thresholds. |
| `clickhouse-growth` | `system.disks`, `system.parts` | Disk free space below `minFreePct`, or a table above `maxTableGiB`. |
| `stalled-process` | Process Manager PostgreSQL (`pcp_process`, `pcp_profile`) through the `process_manager` named collection | A process running or planned longer than its budget. |
| `blackbox` | `blackbox_measurements` | Sustained bad status or latency from the outside-in probes. |

Every detector must bound each telemetry table it reads by time; optional-source
detectors are included only when their collector pipeline is enabled. The current
queries bound latency to four matching windows, fan-out to the current and prior
24-hour windows, exceptions to the lookback and current hour, upstream balance to
30 minutes, and error-budget burn to six hours.

| Value | Default | Description |
|---|---:|---|
| `observability.detection.enabled` | `false` | Enables the Secret, ConfigMap, and CronJob; also makes the maintenance Job create the detector user and `default.detections`. |
| `observability.deployEvents.enabled` | `false` | Adds a post-install/post-upgrade hook that records Helm revisions in `default.deploy_events`. |
| `observability.detection.schedule` | `*/5 * * * *` | Cron schedule for evaluations. |
| `observability.detection.clickhousePassword` | `""` | Required detector user password unless `existingSecret` is set. |
| `observability.detection.processDatabasePassword` | `""` | Password for the CNPG `process_detector` login. Required when stalled-process is enabled unless `processDatabaseExistingSecret` is set. |
| `observability.detection.processDatabaseExistingSecret` | `""` | Existing basic-auth Secret with `username: process_detector` and `password`; suppresses the chart-managed process-detector Secret and is used by CNPG and ClickHouse. |
| `observability.clickhouse.adminUser` | `""` | With `clickhouse.existingSecret`, the username configured for the ClickHouse administrator; enables the narrow named-collection grant during detector setup. Otherwise defaults to `clickhouse.user`. |
| `observability.detection.webhookUrl` | `""` | Incoming webhook target; empty selects dry-run logging. |
| `observability.detection.existingSecret` | `""` | Existing Secret name, with `clickhouse-password` and optional `webhook-url` keys. |
| `observability.detection.detectors.errorBudgetBurn.enabled` | `true` | Evaluates 1 h and 6 h endpoint error budget burn together. |
| `observability.detection.detectors.errorBudgetBurn.sloTarget` | `0.995` | Availability SLO used to calculate the error budget. |
| `observability.detection.detectors.errorBudgetBurn.burnRate1h` | `14.4` | Minimum 1 h burn rate. |
| `observability.detection.detectors.errorBudgetBurn.burnRate6h` | `6` | Minimum 6 h burn rate. |
| `observability.detection.detectors.errorBudgetBurn.minRequests` | `100` | Minimum endpoint requests in the last hour. |
| `observability.detection.detectors.clickhouseGrowth.enabled` | `true` | Evaluates ClickHouse disk free space and table size. |
| `observability.detection.detectors.clickhouseGrowth.minFreePct` | `15` | Fires below this disk free-space percentage. |
| `observability.detection.detectors.clickhouseGrowth.maxTableGiB` | `50` | Fires above this individual table size in GiB. |
| `observability.detection.detectors.latencyRegression.enabled` | `true` | Evaluates endpoint p99 against the matching five-minute slot in the previous three weeks. |
| `observability.detection.detectors.latencyRegression.factor` | `2.0` | Required multiple above the average matching hour-of-week baseline. |
| `observability.detection.detectors.latencyRegression.sustainedBuckets` | `3` | Consecutive complete buckets that must exceed the baseline. |
| `observability.detection.detectors.latencyRegression.minRequests` | `100` | Minimum requests in each current bucket. |
| `observability.detection.detectors.spanFanout.enabled` | `true` | Evaluates exact calls per route request against the same 24-hour window one week earlier. |
| `observability.detection.detectors.spanFanout.weekOverWeekPct` | `50` | Minimum percentage increase; equality does not fire. |
| `observability.detection.detectors.spanFanout.minCalls` | `100` | Minimum calls for the span in the current window. |
| `observability.detection.detectors.newException.enabled` | `true` | Finds exception types present in the current hour and absent from the lookback. |
| `observability.detection.detectors.newException.lookbackDays` | `14` | Historical window used to decide whether a type is new. |
| `observability.detection.detectors.upstreamSkew.enabled` | `true` | Finds an overloaded upstream pod or gateway-side queueing. |
| `observability.detection.detectors.upstreamSkew.shareFactor` | `2.0` | Required multiple of fair request share; applies only with at least two pods. |
| `observability.detection.detectors.upstreamSkew.queueMs` | `100` | Minimum gateway p95 minus upstream p95 in milliseconds. |
| `observability.detection.detectors.stalledProcess.enabled` | `false` | Opt-in process-state detector. Requires `databases.process.mode=cnpg`, either process database credential setting, and a ClickHouse admin user for the named-collection grant. |
| `observability.detection.detectors.stalledProcess.noProgressMinutes` | `60` | Fires for a definition with queued PLANNED work, no recent starts, and an oldest queued process this old. |
| `observability.detection.detectors.stalledProcess.maxRunningMinutes` | `{default: 240}` | Runtime limits by `pcp_plugin.plugin_id`, with `default` fallback. |
| `observability.detection.detectors.headerCohort.enabled` | `true` | Enables the hourly structural crawler cohort detector. |
| `observability.detection.detectors.headerCohort.minIps` | `200` | Minimum distinct source addresses sharing a fingerprint. |
| `observability.detection.detectors.headerCohort.minAsns` | `3` | Minimum distinct non-empty ASN organisations. |
| `observability.detection.detectors.headerCohort.maxCookiePct` | `1` | Maximum percent of requests carrying a cookie. |
| `observability.detection.detectors.headerCohort.maxEndpoints` | `6` | Maximum distinct endpoints in the cohort. |
| `observability.detection.detectors.headerCohort.maxBrowsingPct` | `20` | Maximum percent of the cohort's IPs that browse. |
| `observability.detection.detectors.headerCohort.browseMinEndpoints` | `4` | Distinct endpoints in the hour, across all of an IP's fingerprints, that count as browsing. |
| `observability.detection.detectors.foreignFleet.enabled` | `true` | Enables the hourly foreign fleet detector. |
| `observability.detection.detectors.foreignFleet.minIps` | `300` | Minimum distinct source addresses sharing a fingerprint in the hour. |
| `observability.detection.detectors.foreignFleet.maxCookiePct` | `1` | Maximum percent of requests carrying a cookie. |
| `observability.detection.detectors.foreignFleet.maxLocalPct` | `1` | Maximum percent of addresses in `localCountries`, and of requests whose `Accept-Language` lists one of `localLanguages`. |
| `observability.detection.detectors.foreignFleet.localCountries` | `[CZ, SK]` | Country codes counted as local. |
| `observability.detection.detectors.foreignFleet.localLanguages` | `[cs, sk]` | Language codes counted as local, matched against every `Accept-Language` entry. |
| `observability.detection.detectors.foreignFleet.minDocSpread` | `0.5` | Minimum distinct documents (`uuid:` in the path) per address. |
| `observability.detection.detectors.forgedUa.enabled` | `true` | Enables the Chromium User-Agent consistency check. |
| `observability.detection.detectors.forgedUa.minRequests` | `20` | Minimum matching requests per fingerprint in the last hour. |
| `observability.detection.detectors.fakeCrawler.enabled` | `true` | Enables the claimed search crawler DNS check. |
| `observability.detection.detectors.fakeCrawler.minRequests` | `1` | Minimum unverified requests per `/24` or `/48` in the last hour. |
| `observability.detection.detectors.fakeCrawler.maxLookups` | `200` | Maximum distinct claimed crawler addresses checked each run, most requests first. |
| `observability.detection.resources` | `50m` CPU / `128Mi` memory request; `500m` / `512Mi` limit | Resources for the detector container. |

`header-cohort` uses the fingerprint in place of UA entropy. Its summary includes a sample
User-Agent, the header names, and the most common endpoints and ASNs; inspect those before
treating a cohort as hostile. A browser on the Kramerius client sends a different header set
per request type, so one visitor splits into several narrow fingerprints; the browsing
condition keeps such cohorts out, because their IPs reach other endpoints under other
fingerprints and a narrow bot's do not.

`foreign-fleet` finds crawlers that pose as browsers from residential proxies: every address
looks like a visitor, but the fingerprint carries no local presence at all. Real visitors of a
Czech library always bring some cookies, Czech or Slovak addresses or browser languages, and a
link shared abroad brings many addresses to few documents (`minDocSpread`). Fingerprints whose
requests mostly declare a crawler (`ua_class` `search-bot` or `ai-crawler`) belong to rate-limit
rules, and fingerprints with a DNS-verified crawler address are skipped too. Change
`localCountries` and `localLanguages` for a library elsewhere. `forged-ua` reports the same evidence for fingerprints
claiming a modern Chromium browser without its client hints or fetch metadata.

Before `fake-crawler` evaluates SQL, the existing detection CronJob checks up to
`maxLookups` distinct claimed crawler addresses from the last hour. PTR names must end in
the corresponding Google or Bing domain, and a forward lookup must return the original
address. Results are stored in `default.crawler_verifications` for seven days; addresses
checked in the preceding 24 hours are skipped. A failed or timed-out DNS lookup is stored
with an empty PTR as unknown, so it cannot be called fake. The cluster must allow DNS
queries from the detection pod. The detector role can insert only into this table in
addition to `default.detections`.

`span-fanout` and `new-exception` read OTEL tables created by the collector. If
those tables do not exist yet, their SQL evaluation fails; the runner prints a
`FAILED: <detector>.sql` line, continues evaluating the other files, and exits
nonzero so the failed run is visible in the CronJob status. Enable those
detectors once their source tables have been created.

Read the current state and the query behind it with:

```sql
SELECT detector, entity, state, severity, summary, value, threshold,
       first_seen, evaluated_at, query
FROM default.detections FINAL
ORDER BY detector, entity;
```

Each `(detector, entity)` row is the latest state. `first_seen` stays fixed
through repeated firing evaluations and changes when a later firing episode
starts; resolved entities have `state='ok'`. The table has no TTL so its state
and transition history remain available for tuning.

To add a detector, add its values block under `observability.detection.detectors`,
add its SQL file under `files/observability/detection/`, and add one mapping
entry in `kramerius.observability.detectionFiles` in
`templates/observability/_helpers.tpl`, including its SQL parameter mapping. SQL must return zero rows when healthy
and otherwise return the runner's fixed columns: `detector`, `entity`,
`severity`, `summary`, `value`, and `threshold`. Cover its firing and resolution
behavior in `ci/detection-cases.sh`.

### Process state and deploy markers

`stalled-process` reads `public.pcp_process` and `public.pcp_profile` through the
ClickHouse named collection `process_manager`. Process state is the upstream
`ProcessState` integer (`RUNNING=6`, `PLANNED=5`); each profile's `plugin_id`
selects its runtime budget. The chart provisions the `process_detector` CNPG
login with SELECT-only grants on the process database and supplies its password
to ClickHouse through the `process-detector` Secret, or the Secret named by
`processDatabaseExistingSecret` (basic-auth keys `username=process_detector` and
`password`). The detector is opt-in because it requires this separate database
role credential; enabling the other SQL-only detectors does not require it. The
maintenance hook applies
the grants on each install and upgrade, including existing databases. This
detector currently requires `databases.process.mode=cnpg`.

When `observability.deployEvents.enabled=true`, the `deploy-marker` hook runs
after the maintenance hook has created the DDL and inserts one row per Helm
revision into `default.deploy_events`. The row includes release,
namespace, chart/app versions, environment, an image map for the gateway,
gateway management and Redis, public/curator/process-manager, each worker group,
admin client, agents, Hazelcast, ClickHouse/Vector/HyperDX/MongoDB/collector/MCP,
the GeoIP downloader, the pinned process DB grant client, and configured
PostgreSQL images, plus the SHA-256 of
rendered values. `default.v_deploys` is the curated view; pair deploy times with
`v_release_compare` when checking whether a version change preceded a regression.
Jobs are removed after success and before the next hook run.

## ClickHouse Maintenance

### ClickHouse maintenance job

Everything the chart changes inside ClickHouse goes through one Job,
`clickhouse-maintenance` (`files/observability/clickhouse-maintenance.sh`). It is a hook
— Helm `post-install,post-upgrade`, ArgoCD `Sync` — re-created on every deploy, and every
step is idempotent, so the same Job serves install and upgrade. In order:

| Step | Notes |
|---|---|
| `init.sql` — `nginx_access_logs` (with `ADD COLUMN IF NOT EXISTS` for upgrades), column comments, `schema_notes`, gateway views | |
| `mcp-access.sql` — `mcp_reader` role, settings profile and quota; then the `mcp` user and password | When MCP is enabled; a separate step so a failure cannot cost the schema |
| `detector-access.sql` — `detector_reader` role; then the `detector` user | When detection is enabled |
| Trace, log and spanmetrics views | Waits up to `tableWaitSeconds` for the collector's tables |
| Blackbox views | Waits for `blackbox_measurements` |
| Per-signal retention (`MODIFY TTL`) | Only for tables whose current TTL differs, since it rewrites every part |

A failing step is logged as `FAILED: …` and the remaining steps still run; the Job then
fails, and so does the deploy. The last run is kept until the next deploy replaces it:

```
kubectl -n <namespace> logs job/clickhouse-maintenance
```

Why a `Sync` hook rather than `PostSync`: PostSync waits for every resource to be healthy,
and on a fresh install mcp-clickhouse stays NotReady until this Job creates its user.

With plain Helm, the hook counts against `--timeout` (default 5m). The Job can wait up to
5 minutes for ClickHouse plus `tableWaitSeconds` on a fresh install, so pass
`--timeout 15m` there.

System log cleanup is not part of this Job — see
[Existing instances](#existing-instances--one-time-manual-cleanup).

### Check total disk usage

```sql
SELECT
    formatReadableSize(sum(bytes_on_disk)) AS total_size
FROM system.parts
WHERE active;
```

Returns the total on-disk size of all active ClickHouse parts (across all tables).

## Resource Requests / Limits

Size ClickHouse, Vector, and HyperDX per expected log and trace volume once those components are deployed. The gateway OpenResty pod defaults are documented in the `gateway` feature README.

`mcp-clickhouse` is a thin proxy — the defaults (50m/128Mi request) are ample. It
holds no data; the query cost lands on ClickHouse, bounded by `mcp_profile` and
`mcp_quota`.

Watch `system.parts` for the first week after enabling logs or metrics. That is the
one change here whose storage cost can run away, which is why retention is split per
signal (`observability.clickhouse.retention`) rather than sharing one number.

## Dependencies

| Component | Protocol | Purpose |
|---|---|---|
| `gateway` (OpenResty) | file on a shared tmpfs | The only log source Vector reads |
| Tomcat workloads (OTEL javaagent) | OTLP gRPC :4317 | Traces, and logs/metrics when those signals are enabled |
| `networking` (Ingress) | HTTP/HTTPS | Exposure for the HyperDX UI and the MCP endpoint |
| Keycloak (optional) | HTTPS | Auth for HyperDX UI when integrated |

**Other pods' stdout is not collected.** Vector runs as a sidecar on the gateway
Deployment and reads one file; it is not a cluster-wide collector. Postgres, Redis,
Hazelcast, ClickHouse, HyperDX, the collector itself and every Job log to stdout,
where nothing picks them up.

## Notes

- **ELK is removed** from this Helm chart; do not set `elk` values (the key no longer exists in `values.yaml`).
- Gateway nginx access logs are written to a shared in-memory volume (`/var/log/nginx/access.log`) and read by the Vector sidecar — they do **not** go to stdout.
- HyperDX is a self-hosted observability UI; authentication integration with Keycloak is optional and deployment-specific.
- GeoIP freshness is determined at gateway pod start. DB-IP publishes monthly, so an already-running pod can use the previous month's files until it restarts.
- On upgrade Helm removes the old `vector-data` PVC because it is no longer rendered. This is expected: that claim held only the GeoIP MMDB files, which are downloaded again into each pod's `emptyDir`.
- `gateway.replicas` can now use a surge pod on another node without the former GeoIP RWO claim. Liveness/readiness use the fixed-response `/_gw/healthz` endpoint, which does not depend on `gateway.trustedProxyCidrs`.
- ClickHouse state is applied by the `clickhouse-maintenance` hook Job, re-created on every deploy. A plain Job is never re-run and cannot be patched, so changed DDL never reached an existing cluster without renaming it. Upgrading from a chart that had `clickhouse-init-<hash>` / `clickhouse-ttl-<hash>` Jobs: Helm removes them on upgrade, and ArgoCD does with pruning enabled; otherwise delete them.
- Adding columns on an existing install is handled by `ALTER TABLE … ADD COLUMN IF NOT EXISTS` in `init.sql`. Rows written before the upgrade keep the column defaults (`trace_id = ''`, `upstream_status = 0`) and stay queryable.
- `files/observability/Access Logs Dashboard.json` is a HyperDX export for manual import. No template references it.
