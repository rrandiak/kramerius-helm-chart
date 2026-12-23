{{/*
observability helpers — shared names, labels, and optional resources.
*/}}

{{/*
Pod-template checksums hash the RENDERED config, not a hand-picked list of values:
a list drifts (it once hashed collector values into the ClickHouse pod and missed
the collector's own config, so collector changes restarted the wrong pod).
*/}}
{{- define "kramerius.checksum.clickhousePod" -}}
{{- $config := (include (print $.Template.BasePath "/observability/clickhouse-net-configmap.yaml") . | fromYaml).data -}}
{{- $d := ((.Values.observability | default dict).detection | default dict) -}}
{{- mustToJson (dict "config" $config "credentials" (include "kramerius.checksum.clickhouseCredentials" .) "processDatabasePassword" ($d.processDatabasePassword | default "")) | sha256sum -}}
{{- end }}

{{- define "kramerius.checksum.hyperdxPod" -}}
{{- $h := ((.Values.observability | default dict).hyperdx | default dict) -}}
{{- mustToJson (dict "clickhouse" (include "kramerius.checksum.clickhouseCredentials" .) "existingSecret" (include "kramerius.observability.hyperdxExistingSecret" .) "apiKey" ($h.apiKey | default "")) | sha256sum -}}
{{- end }}

{{- define "kramerius.checksum.otelCollectorPod" -}}
{{- $config := (include (print $.Template.BasePath "/observability/otel-collector-configmap.yaml") . | fromYaml).data -}}
{{- mustToJson (dict "config" $config "credentials" (include "kramerius.checksum.clickhouseCredentials" .)) | sha256sum -}}
{{- end }}

{{/*
Credential Secrets. existingSecret names a Secret managed outside the chart and
wins; otherwise the chart renders its own. Prefer existingSecret in production:
a chart-rendered Secret still lands, base64-encoded, in the
kubectl.kubernetes.io/last-applied-configuration annotation of client-side apply.
*/}}
{{- define "kramerius.observability.clickhouseExistingSecret" -}}
{{- ((((.Values.observability | default dict).clickhouse | default dict).existingSecret) | default "") | trim -}}
{{- end }}

{{- define "kramerius.observability.clickhouseSecretName" -}}
{{- include "kramerius.observability.clickhouseExistingSecret" . | default "clickhouse-credentials" -}}
{{- end }}

{{- define "kramerius.observability.hyperdxExistingSecret" -}}
{{- ((((.Values.observability | default dict).hyperdx | default dict).existingSecret) | default "") | trim -}}
{{- end }}

{{- define "kramerius.observability.hyperdxSecretName" -}}
{{- include "kramerius.observability.hyperdxExistingSecret" . | default "hyperdx" -}}
{{- end }}

{{/*
Rolls every consumer of the ClickHouse credentials when they change. Env from a
Secret is read once at container start, so without this a rotated password
reaches ClickHouse but not its clients. An existingSecret's content is not
visible to the chart; after rotating one, restart the consumers by hand.
*/}}
{{- define "kramerius.checksum.clickhouseCredentials" -}}
{{- $c := ((.Values.observability | default dict).clickhouse | default dict) -}}
{{- mustToJson (dict "existingSecret" (include "kramerius.observability.clickhouseExistingSecret" .) "user" ($c.user | default "") "password" ($c.password | default "")) | sha256sum -}}
{{- end }}

{{- define "kramerius.observability.enabled" -}}
{{- ((.Values.observability | default dict).enabled | default false) | toString -}}
{{- end }}

{{- define "kramerius.observability.vectorName" -}}vector{{- end }}
{{- define "kramerius.observability.clickhouseName" -}}clickhouse{{- end }}
{{- define "kramerius.observability.deployEventsEnabled" -}}
{{- $o := (.Values.observability | default dict) -}}
{{- and ($o.enabled | default false) ((($o.deployEvents | default dict).enabled) | default false) | toString -}}
{{- end }}
{{- define "kramerius.observability.deployImagesSql" -}}
{{- $v := .Values -}}
{{- $images := list
  (dict "gateway" $v.gateway.image)
  (dict "gateway-management-client" $v.gateway.managementClient.image)
  (dict "gateway-redis" $v.gateway.redis.image)
  (dict "admin-client" $v.adminClient.image)
  (dict "agents" $v.agents.image)
  (dict "lock-server" $v.hazelcast.image)
  (dict "kramerius-public" $v.krameriusPublic.image)
  (dict "kramerius-curator" $v.krameriusCurator.image)
  (dict "process-manager" $v.processManager.image)
  (dict "clickhouse" $v.observability.clickhouse.image)
  (dict "vector" $v.observability.vector.image)
  (dict "hyperdx" $v.observability.hyperdx.image)
  (dict "mongodb" $v.observability.mongodb.image)
  (dict "otel-collector" $v.observability.otel.collector.image)
  (dict "mcp-clickhouse" $v.observability.mcp.image)
  (dict "process-db-grants" (dict "repository" "postgres" "tag" "16.16-alpine"))
  (dict "postgres" (dict "repository" $v.databases.pg.image "tag" $v.databases.pg.version)) -}}
{{- $pairs := list -}}
{{- range $entry := $images -}}
  {{- range $name, $image := $entry -}}
    {{- /* An image whose values were removed must not break the render. */ -}}
    {{- $image = $image | default dict -}}
    {{- $repo := $image.repository | default "" -}}
    {{- $tag := $image.tag | default "" -}}
    {{- if and $repo $tag -}}
      {{- $pairs = append $pairs (printf "'%s','%s:%s'" ($name | replace "'" "''") ($repo | replace "'" "''") ($tag | replace "'" "''")) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- range $group := ($v.workerGroups | default list) -}}
  {{- $workerImage := include "kramerius.workerImage" (dict "group" $group "values" $v) -}}
  {{- $pairs = append $pairs (printf "'%s','%s'" (printf "worker-%s" $group.name) ($workerImage | replace "'" "''")) -}}
{{- end -}}
map({{ join "," $pairs }})
{{- end }}
{{- define "kramerius.observability.hyperdxName" -}}hyperdx{{- end }}
{{- define "kramerius.observability.otelCollectorName" -}}otel-collector{{- end }}
{{- define "kramerius.observability.mcpName" -}}mcp-clickhouse{{- end }}

{{/*
mcp-clickhouse — read-only MCP server over ClickHouse.
Requires observability.enabled as well; it has nothing to query otherwise.
*/}}
{{- define "kramerius.observability.detectionEnabled" -}}
{{- $detection := (((.Values.observability | default dict).detection) | default dict) -}}
{{- and ((.Values.observability | default dict).enabled | default false) ($detection.enabled | default false) | toString -}}
{{- end }}

{{- define "kramerius.observability.stalledProcessEnabled" -}}
{{- $d := (((.Values.observability | default dict).detection) | default dict) -}}
{{- $cfg := (($d.detectors | default dict).stalledProcess | default dict) -}}
{{- $enabled := false -}}
{{- if hasKey $cfg "enabled" }}{{ $enabled = $cfg.enabled }}{{ end -}}
{{- and (eq (include "kramerius.observability.detectionEnabled" .) "true") $enabled | toString -}}
{{- end }}

{{- define "kramerius.observability.processDatabaseSecretName" -}}
{{- (((.Values.observability | default dict).detection | default dict).processDatabaseExistingSecret | default "") | trim | default "process-detector" -}}
{{- end }}

{{/*
The detection Secret: observability.detection.existingSecret wins; otherwise the
chart renders its own. Keys: clickhouse-password, webhook-url (optional).
*/}}
{{- define "kramerius.observability.detectionSecretName" -}}
{{- (((.Values.observability | default dict).detection | default dict).existingSecret | default "") | trim | default "detection" -}}
{{- end }}

{{/*
Map the values-facing detector names to the stable filenames consumed by the
runner. Adding a detector means adding its values block and SQL file, then one
entry here; templates do not need a second list to drift out of sync.
*/}}
{{- define "kramerius.observability.detectionFiles" -}}
{{- $o := (.Values.observability | default dict) -}}
{{- $bb := ($o.blackbox | default dict) -}}
{{- $det := (((($o.detection | default dict).detectors | default dict).blackbox) | default dict) -}}
{{- if and ($det.enabled | default false) (not ($bb.enabled | default false)) -}}
{{- fail "observability.detection.detectors.blackbox.enabled requires observability.blackbox.enabled" -}}
{{- end -}}
{{- if and ($det.enabled | default false) (le (float64 ($det.sustainedMinutes | default 10)) 0.0) -}}
{{- fail "observability.detection.detectors.blackbox.sustainedMinutes must be greater than zero" -}}
{{- end -}}
{{- if and ($det.enabled | default false) (le (float64 ($det.latencyFactor | default 2)) 0.0) -}}
{{- fail "observability.detection.detectors.blackbox.latencyFactor must be greater than zero" -}}
{{- end -}}
{{- $detectors := (($o.detection | default dict).detectors | default dict) -}}
{{- $cohort := ($detectors.headerCohort | default dict) -}}
{{- if ($cohort.enabled | default false) -}}
  {{- $cookiePct := 101.0 -}}
  {{- if hasKey $cohort "maxCookiePct" -}}
    {{- $cookiePct = float64 (index $cohort "maxCookiePct") -}}
  {{- end -}}
  {{- if le (int ($cohort.minIps | default 0)) 0 -}}
    {{- fail "observability.detection.detectors.headerCohort.minIps must be greater than zero" -}}
  {{- end -}}
  {{- if le (int ($cohort.minAsns | default 0)) 0 -}}
    {{- fail "observability.detection.detectors.headerCohort.minAsns must be greater than zero" -}}
  {{- end -}}
  {{- if or (lt $cookiePct 0.0) (gt $cookiePct 100.0) -}}
    {{- fail "observability.detection.detectors.headerCohort.maxCookiePct must be between 0 and 100" -}}
  {{- end -}}
  {{- if le (int ($cohort.maxEndpoints | default 0)) 0 -}}
    {{- fail "observability.detection.detectors.headerCohort.maxEndpoints must be greater than zero" -}}
  {{- end -}}
  {{- $browsingPct := float64 ($cohort.maxBrowsingPct | default 0) -}}
  {{- if or (lt $browsingPct 0.0) (gt $browsingPct 100.0) -}}
    {{- fail "observability.detection.detectors.headerCohort.maxBrowsingPct must be between 0 and 100" -}}
  {{- end -}}
  {{- if le (int ($cohort.browseMinEndpoints | default 0)) 0 -}}
    {{- fail "observability.detection.detectors.headerCohort.browseMinEndpoints must be greater than zero" -}}
  {{- end -}}
{{- end -}}
{{- $fleet := ($detectors.foreignFleet | default dict) -}}
{{- if ($fleet.enabled | default false) -}}
  {{- if le (int ($fleet.minIps | default 0)) 0 -}}
    {{- fail "observability.detection.detectors.foreignFleet.minIps must be greater than zero" -}}
  {{- end -}}
  {{- range $key := list "maxCookiePct" "maxLocalPct" -}}
    {{- $pct := float64 (index $fleet $key | default 0) -}}
    {{- if or (lt $pct 0.0) (gt $pct 100.0) -}}
      {{- fail (printf "observability.detection.detectors.foreignFleet.%s must be between 0 and 100" $key) -}}
    {{- end -}}
  {{- end -}}
  {{- range $key := list "localCountries" "localLanguages" -}}
    {{- $codes := index $fleet $key | default list -}}
    {{- if or (not (kindIs "slice" $codes)) (eq (len $codes) 0) -}}
      {{- fail (printf "observability.detection.detectors.foreignFleet.%s must be a non-empty list" $key) -}}
    {{- end -}}
    {{- range $code := $codes -}}
      {{- if not (regexMatch "^[A-Za-z]{2,3}$" (toString $code)) -}}
        {{- fail (printf "observability.detection.detectors.foreignFleet.%s entries must be 2-3 letter codes" $key) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- if lt (float64 ($fleet.minDocSpread | default 0)) 0.0 -}}
    {{- fail "observability.detection.detectors.foreignFleet.minDocSpread must not be negative" -}}
  {{- end -}}
{{- end -}}
{{- $forged := ($detectors.forgedUa | default dict) -}}
{{- if and ($forged.enabled | default false) (le (int ($forged.minRequests | default 0)) 0) -}}
  {{- fail "observability.detection.detectors.forgedUa.minRequests must be greater than zero" -}}
{{- end -}}
{{- $fake := ($detectors.fakeCrawler | default dict) -}}
{{- if ($fake.enabled | default false) -}}
  {{- if le (int ($fake.minRequests | default 0)) 0 -}}
    {{- fail "observability.detection.detectors.fakeCrawler.minRequests must be greater than zero" -}}
  {{- end -}}
  {{- if le (int ($fake.maxLookups | default 0)) 0 -}}
    {{- fail "observability.detection.detectors.fakeCrawler.maxLookups must be greater than zero" -}}
  {{- end -}}
{{- end -}}
{{- dict
  "errorBudgetBurn" (dict "file" "error-budget-burn" "params" (dict "slo_target" "sloTarget" "burn_rate_1h" "burnRate1h" "burn_rate_6h" "burnRate6h" "min_requests" "minRequests"))
  "clickhouseGrowth" (dict "file" "clickhouse-growth" "params" (dict "min_free_pct" "minFreePct" "max_table_gib" "maxTableGiB"))
  "blackbox" (dict "file" "blackbox" "params" (dict "sustained_minutes" "sustainedMinutes" "latency_factor" "latencyFactor"))
  "latencyRegression" (dict "file" "latency-regression" "params" (dict "factor" "factor" "sustained_buckets" "sustainedBuckets" "min_requests" "minRequests"))
  "spanFanout" (dict "file" "span-fanout" "params" (dict "week_over_week_pct" "weekOverWeekPct" "min_calls" "minCalls"))
  "newException" (dict "file" "new-exception" "params" (dict "lookback_days" "lookbackDays"))
  "upstreamSkew" (dict "file" "upstream-skew" "params" (dict "share_factor" "shareFactor" "queue_ms" "queueMs"))
  "stalledProcess" (dict "file" "stalled-process" "params" (dict "no_progress_minutes" "noProgressMinutes" "max_running_minutes" "maxRunningMinutes"))
  "headerCohort" (dict "file" "header-cohort" "params" (dict "min_ips" "minIps" "min_asns" "minAsns" "max_cookie_pct" "maxCookiePct" "max_endpoints" "maxEndpoints" "max_browsing_pct" "maxBrowsingPct" "browse_min_endpoints" "browseMinEndpoints"))
  "foreignFleet" (dict "file" "foreign-fleet" "params" (dict "fleet_min_ips" "minIps" "fleet_max_cookie_pct" "maxCookiePct" "fleet_max_local_pct" "maxLocalPct" "fleet_local_countries" "localCountries" "fleet_local_languages" "localLanguages" "fleet_min_doc_spread" "minDocSpread"))
  "forgedUa" (dict "file" "forged-ua" "params" (dict "forged_ua_min_requests" "minRequests"))
  "fakeCrawler" (dict "file" "fake-crawler" "params" (dict "fake_crawler_min_requests" "minRequests"))
  | toJson -}}
{{- end }}

{{/*
Some detector SQL depends on optional telemetry exporters. Keep the SQL out
of both the ConfigMap and its checksum until the collector will create those
source tables, so an otherwise healthy scheduled run is not marked failed.
*/}}
{{- define "kramerius.observability.detectionSourceEnabled" -}}
{{- $key := .key -}}
{{- $root := .root -}}
{{- $otel := (($root.Values.observability | default dict).otel | default dict) -}}
{{- $collector := ($otel.collector | default dict) -}}
{{- if eq $key "newException" -}}
  {{- and (eq (include "kramerius.observability.otelCollectorEnabled" $root) "true") (eq (include "kramerius.observability.collectorLogsEnabled" $root) "true") | toString -}}
{{- else if eq $key "spanFanout" -}}
  {{- $spanMetrics := ($collector.spanMetrics | default dict) -}}
  {{- and (eq (include "kramerius.observability.otelCollectorEnabled" $root) "true") ($spanMetrics.enabled | default false) (eq (include "kramerius.observability.collectorMetricsEnabled" $root) "true") | toString -}}
{{- else -}}
  true
{{- end -}}
{{- end }}

{{- define "kramerius.observability.detectionChecksum" -}}
{{- $files := include "kramerius.observability.detectionFiles" . | fromJson -}}
{{- $d := ((.Values.observability | default dict).detection | default dict) -}}
{{- $detectors := ($d.detectors | default dict) -}}
{{- $rendered := dict "runner" (.Files.Get "files/observability/detection-run.sh") -}}
{{- $_ := set $rendered "detectors" $detectors -}}
{{- $fakeCrawler := ($detectors.fakeCrawler | default dict) -}}
{{- if ($fakeCrawler.enabled | default false) -}}
  {{- $_ := set $rendered "crawler-verifier" (.Files.Get "files/observability/crawler-verify.sh") -}}
{{- end -}}
{{- range $key, $definition := $files -}}
  {{- $cfg := (index $detectors $key) | default dict -}}
  {{- if and ($cfg.enabled | default false) (eq (include "kramerius.observability.detectionSourceEnabled" (dict "root" $ "key" $key)) "true") -}}
    {{- $_ := set $rendered (printf "%s.sql" $definition.file) ($.Files.Get (printf "files/observability/detection/%s.sql" $definition.file)) -}}
  {{- end -}}
{{- end -}}
{{- mustToJson $rendered | sha256sum -}}
{{- end }}

{{/*
SQL-driven access management on the ClickHouse server, needed to create the
read-only users (mcp, detector) from clickhouse-maintenance.
*/}}
{{- define "kramerius.observability.sqlUsersEnabled" -}}
{{- or (eq (include "kramerius.observability.mcpEnabled" .) "true") (eq (include "kramerius.observability.detectionEnabled" .) "true") | toString -}}
{{- end }}

{{/*
Role for the detection CronJob's `detector` user: reads telemetry and disk usage,
writes only its state table and the DNS verification cache. Same create-then-ALTER
idempotency as the mcp access below; the user is created by clickhouse-maintenance.sh.
*/}}
{{- define "kramerius.observability.clickhouseDetectionAccessSql" -}}
CREATE ROLE IF NOT EXISTS detector_reader;
GRANT SELECT ON default.* TO detector_reader;
GRANT SELECT ON system.parts TO detector_reader;
GRANT SELECT ON system.disks TO detector_reader;
GRANT INSERT ON default.detections TO detector_reader;
{{- if eq (include "kramerius.observability.stalledProcessEnabled" .) "true" }}
GRANT NAMED COLLECTION ON process_manager TO detector_reader;
GRANT CREATE TEMPORARY TABLE ON *.* TO detector_reader;
GRANT POSTGRES ON *.* TO detector_reader;
{{- end }}
GRANT INSERT ON default.crawler_verifications TO detector_reader;
{{- if eq (include "kramerius.gateway.autoBanEnabled" .) "true" }}
GRANT INSERT ON default.gw_decisions TO detector_reader;
{{- end }}
{{- end }}

{{- define "kramerius.gateway.autoBanEnabled" -}}
{{- ((.Values.gateway | default dict).autoBan | default dict).enabled | default false | toString -}}
{{- end }}

{{- define "kramerius.observability.mcpEnabled" -}}
{{- $mcp := (((.Values.observability | default dict).mcp) | default dict) -}}
{{- and ((.Values.observability | default dict).enabled | default false) ($mcp.enabled | default false) | toString -}}
{{- end }}

{{/*
Name of the Secret holding `auth-token` and `clickhouse-password`.
observability.mcp.existingSecret wins; otherwise the chart renders its own.
*/}}
{{- define "kramerius.observability.mcpSecretName" -}}
{{- $mcp := (((.Values.observability | default dict).mcp) | default dict) -}}
{{- $existing := ($mcp.existingSecret | default "") | trim -}}
{{- if $existing -}}
{{- $existing -}}
{{- else -}}
{{- include "kramerius.observability.mcpName" . -}}
{{- end -}}
{{- end }}

{{/*
CLICKHOUSE_MCP_ALLOWED_HOSTS — comma-separated Host header allowlist.

The server binds 0.0.0.0, and upstream refuses to infer a public Host from a
wildcard bind: with no explicit value every request is rejected. Only exact
("mcp.example.com") and any-port ("localhost:*") forms are accepted — there is
no wildcarding of the domain part.

Emitted: the ingress host (when set), the in-cluster Service DNS names, and
loopback so `kubectl port-forward` keeps working.
*/}}
{{- define "kramerius.observability.mcpAllowedHosts" -}}
{{- $mcp := (((.Values.observability | default dict).mcp) | default dict) -}}
{{- $svc := include "kramerius.observability.mcpName" . -}}
{{- $hosts := list "localhost:*" "127.0.0.1:*" "[::1]:*" -}}
{{- $hosts = append $hosts (printf "%s:*" $svc) -}}
{{- $hosts = append $hosts (printf "%s.%s.svc.cluster.local:*" $svc .Values.namespace) -}}
{{- $hosts = append $hosts (printf "%s.%s.svc:*" $svc .Values.namespace) -}}
{{- with ((.Values.networking | default dict).mcp | default dict).host | default "" | trim -}}
{{- $hosts = append $hosts . -}}
{{- $hosts = append $hosts (printf "%s:*" .) -}}
{{- end -}}
{{- range ($mcp.extraAllowedHosts | default list) -}}
{{- $hosts = append $hosts . -}}
{{- end -}}
{{- join "," (uniq $hosts) -}}
{{- end }}

{{/*
Read-only access for the mcp user: settings profile, role, grants and quota.
A separate file and maintenance step from init.sql because `clickhouse client
--queries-file` stops at the first failing statement — a failure here (e.g. the
server not yet running with access_management) must not cost the schema and
views that follow it.

CREATE ... IF NOT EXISTS followed by ALTER, not CREATE OR REPLACE: the ALTER
applies changed limits on every run while keeping each object's identity, so
the role's link to its profile and the quota's assignment survive.

The limits are constraints (MIN 1 MAX n), not just defaults: a bare default can
be overridden per query (`SETTINGS max_execution_time = 0`) by anyone holding the
credentials, bypassing the MCP server. MIN 1 is what blocks 0 = unlimited.

No `readonly` in the profile on purpose: with a profile-level readonly the
server rejects the per-query `readonly=1` that mcp-clickhouse sends ("Cannot
modify 'readonly' setting in readonly mode"). The grants are the boundary.
The user itself carries a password and is created by clickhouse-maintenance.sh,
so the password never lands in a ConfigMap.
*/}}
{{- define "kramerius.observability.clickhouseMcpAccessSql" -}}
{{- $timeout := (((.Values.observability | default dict).mcp | default dict).queryTimeout) | default 30 | int -}}
{{- $limits := printf `
    max_execution_time   = %d         MIN 1 MAX %d,
    max_result_rows      = 100000     MIN 1 MAX 100000,
    max_result_bytes     = 100000000  MIN 1 MAX 100000000,
    max_rows_to_read     = 2000000000 MIN 1 MAX 2000000000,
    max_memory_usage     = 4000000000 MIN 1 MAX 4000000000,
    result_overflow_mode = 'break'` $timeout $timeout -}}
CREATE SETTINGS PROFILE IF NOT EXISTS mcp_profile;
ALTER SETTINGS PROFILE mcp_profile SETTINGS{{ $limits }};

CREATE ROLE IF NOT EXISTS mcp_reader;
ALTER ROLE mcp_reader SETTINGS PROFILE mcp_profile;
GRANT SELECT ON default.* TO mcp_reader;
GRANT SELECT ON system.*  TO mcp_reader;
REVOKE SELECT ON system.users FROM mcp_reader;

CREATE QUOTA IF NOT EXISTS mcp_quota;
ALTER QUOTA mcp_quota
    FOR INTERVAL 1 HOUR MAX queries = 1000, errors = 100, execution_time = 1800
    TO mcp_reader;
{{- end }}

{{- define "kramerius.checksum.mcpPod" -}}
{{- $mcp := (((.Values.observability | default dict).mcp) | default dict) -}}
{{- mustToJson (dict "mcp" $mcp "allowedHosts" (include "kramerius.observability.mcpAllowedHosts" .)) | sha256sum -}}
{{- end }}

{{- define "kramerius.observability.otelCollectorEnabled" -}}
{{- $otel := (((.Values.observability | default dict).otel) | default dict) -}}
{{- $collector := ($otel.collector | default dict) -}}
{{- ($collector.enabled | default false) | toString -}}
{{- end }}

{{- define "kramerius.observability.otelExporterEndpoint" -}}
{{- printf "http://%s.%s.svc.cluster.local:4317" (include "kramerius.observability.otelCollectorName" .) .Values.namespace -}}
{{- end }}

{{/*
Per-signal retention in days. Falls back to clickhouse.retentionDays.
Usage: include "kramerius.observability.retentionDays" (dict "root" . "signal" "logs")

hasKey, not `default`: `0 | default N` yields N, which would silently ignore an
explicit 0.
*/}}
{{- define "kramerius.observability.retentionDays" -}}
{{- $ch := ((.root.Values.observability | default dict).clickhouse | default dict) -}}
{{- $ret := ($ch.retention | default dict) -}}
{{- if hasKey $ret .signal -}}
{{- index $ret .signal -}}
{{- else -}}
{{- $ch.retentionDays | default 90 -}}
{{- end -}}
{{- end }}

{{/*
=============================================================================
ClickHouse init SQL.

Runs on every install AND upgrade as part of the clickhouse-maintenance hook
Job, against fresh installs and long-lived ones alike. Every statement must
therefore be idempotent.

Views are replaced with DROP VIEW IF EXISTS + CREATE VIEW, never CREATE OR
REPLACE: on an Atomic database that swaps the new view in with
renameat2(RENAME_EXCHANGE), which NFS does not support, so every run after the
first failed on an NFS-backed data volume. No view reads another view and the
grants are default.*, so dropping one is safe; it is missing for the moment
between the two statements.

Column COMMENTs are not decoration here: `mcp-clickhouse`'s list_tables tool
returns them, so they are the only schema documentation an LLM client ever
sees. Units and sampling caveats belong in them.
=============================================================================
*/}}
{{- define "kramerius.observability.clickhouseInitSql" -}}
{{- $root := . -}}
{{- if eq (include "kramerius.gateway.autoBanEnabled" $root) "true" }}
CREATE TABLE IF NOT EXISTS default.gw_decisions
(
    decided_at DateTime,
    expires_at DateTime,
    target String,
    identity String,
    detector LowCardinality(String),
    occurrence UInt8,
    reason String,
    evidence String,
    query String,
    mode LowCardinality(String),
    released_at Nullable(DateTime)
)
ENGINE = MergeTree()
ORDER BY (decided_at, target);
{{- end }}
{{- $accessTtl := include "kramerius.observability.retentionDays" (dict "root" $root "signal" "accessLogs") -}}
{{- $anon := (((($root.Values.observability | default dict).clickhouse | default dict).anonymizeAfterDays) | default 0) -}}
{{- if or (lt (float64 $anon) 0.0) (and (gt (float64 $anon) 0.0) (lt (float64 $anon) 1.0)) -}}{{ fail "observability.clickhouse.anonymizeAfterDays must be 0 or at least 1" }}{{- end }}
CREATE TABLE IF NOT EXISTS default.nginx_access_logs
(
    timestamp                 DateTime64(3),
    remote_addr               String,
    remote_net                LowCardinality(String) DEFAULT if(isIPv4String(remote_addr), concat(IPv4NumToString(bitAnd(IPv4StringToNumOrDefault(remote_addr), toUInt32(4294967040))), '/24'), if(isIPv6String(remote_addr), concat(IPv6NumToString(tupleElement(IPv6CIDRToRange(IPv6StringToNumOrDefault(remote_addr), 48), 1)), '/48'), '')),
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
    rl_client                 String                 DEFAULT '',
    trace_id                  String                 DEFAULT '',
    upstream_response_time_ms UInt32                 DEFAULT 0,
    upstream_addr             String                 DEFAULT '',
    upstream_status           UInt16                 DEFAULT 0,
    cache_status              LowCardinality(String) DEFAULT '',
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
    extra_headers             Map(LowCardinality(String), String) DEFAULT map(),
    client_app                LowCardinality(String) DEFAULT '',
    ua_class                  LowCardinality(String) DEFAULT ''
)
ENGINE = MergeTree()
PARTITION BY toDate(timestamp)
ORDER BY (timestamp, status)
{{- if gt (int $accessTtl) 0 }}
TTL toDateTime(timestamp) + INTERVAL {{ $accessTtl }} DAY
{{- end }}
SETTINGS index_granularity = 8192;

CREATE TABLE IF NOT EXISTS default.deploy_events
(
    timestamp     DateTime64(3) COMMENT 'When the Helm install or upgrade hook recorded this revision.',
    chart_version String COMMENT 'Helm chart version.',
    app_version   String COMMENT 'Chart application version.',
    revision      UInt32 COMMENT 'Helm release revision.',
    release       String COMMENT 'Helm release name.',
    namespace     String COMMENT 'Kubernetes namespace.',
    environment   LowCardinality(String) DEFAULT '' COMMENT 'observability.environment at deploy time.',
    images        Map(String, String) COMMENT 'Component image references covered by the deploy marker.',
    values_hash   String COMMENT 'SHA-256 of toYaml .Values; detects config-only revisions.'
)
ENGINE = MergeTree() ORDER BY timestamp;

DROP VIEW IF EXISTS default.v_deploys;
CREATE VIEW default.v_deploys AS
SELECT timestamp, release, namespace, revision, chart_version, app_version,
       environment, images, values_hash
FROM default.deploy_events;

-- Columns added after the table was first shipped (rl_client in 1.3.3, the rest
-- in 1.4.0). Tables created by an earlier chart version do
-- not get them from CREATE TABLE IF NOT EXISTS above.
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS rl_client                 String                 DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS trace_id                  String                 DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS upstream_response_time_ms UInt32                 DEFAULT 0;
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS upstream_addr             String                 DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS upstream_status           UInt16                 DEFAULT 0;
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS cache_status              LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS request_length            UInt32                 DEFAULT 0;
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_accept               LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_accept_language      LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_accept_encoding      LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_sec_ch_ua            LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_sec_ch_ua_mobile     LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_sec_ch_ua_platform   LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_sec_fetch_site       LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_sec_fetch_mode       LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_sec_fetch_dest       LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS http_x_forwarded_for      String                 DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS has_cookie                Bool                   DEFAULT false;
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS header_names              String                 DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS hdr_fp                    LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS extra_headers             Map(LowCardinality(String), String) DEFAULT map();
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS remote_net                LowCardinality(String) DEFAULT if(isIPv4String(remote_addr), concat(IPv4NumToString(bitAnd(IPv4StringToNumOrDefault(remote_addr), toUInt32(4294967040))), '/24'), if(isIPv6String(remote_addr), concat(IPv6NumToString(tupleElement(IPv6CIDRToRange(IPv6StringToNumOrDefault(remote_addr), 48), 1)), '/48'), ''));
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS client_app               LowCardinality(String) DEFAULT '';
ALTER TABLE default.nginx_access_logs ADD COLUMN IF NOT EXISTS ua_class                 LowCardinality(String) DEFAULT '';

ALTER TABLE default.nginx_access_logs
    COMMENT COLUMN timestamp                 'Request completion time, gateway clock. Always filter on this — the table is partitioned by toDate(timestamp).',
    COMMENT COLUMN remote_addr               'Client IP after real_ip resolution from X-Forwarded-For.',
    COMMENT COLUMN is_private_ip             'True for RFC1918/loopback/link-local clients. GeoIP columns are blank for these.',
    COMMENT COLUMN request_uri               'Full request URI including query string.',
    COMMENT COLUMN path                      'Request path without query string. Kramerius PIDs appear here as uuid:xxxxxxxx.',
    COMMENT COLUMN endpoint                  'Path classified against files/gateway/endpoints.txt; "unknown" when no pattern matched. Group by this, not by path.',
    COMMENT COLUMN response_time_ms          'Total request time as seen by the gateway, MILLISECONDS. Includes time queueing for an upstream.',
    COMMENT COLUMN body_bytes_sent           'Response body bytes, excluding headers.',
    COMMENT COLUMN organization              'ASN organisation of remote_addr (DB-IP ASN Lite).',
    COMMENT COLUMN actor                     'Rate-limit profile matched by the gateway. NOT a Kramerius user — it is a traffic class such as an operator-defined bot or quota profile.',
    COMMENT COLUMN rl_client                 'Address the gateway rate-limited on: the CDK reader IP from CDK-TOKEN-PARAMETERS when the request came from a trusted proxy, otherwise remote_addr. Empty when rate limiting was skipped or before chart 1.3.3.',
    COMMENT COLUMN trace_id                  'W3C trace-id propagated to the app as traceparent. Join key to otel_traces.TraceId and otel_logs.TraceId. Empty for rows written before chart 1.4.0.',
    COMMENT COLUMN upstream_response_time_ms 'Time the upstream app took, MILLISECONDS. response_time_ms minus this is gateway and queue time. 0 when not proxied or before chart 1.4.0.',
    COMMENT COLUMN upstream_addr             'Which upstream pod served the request. Use to detect sticky-balancer hot-spotting.',
    COMMENT COLUMN upstream_status           'Status returned by the upstream. Differs from status when the gateway rewrote it — a gateway 502 vs an app 500.',
    COMMENT COLUMN cache_status              'nginx $upstream_cache_status: HIT, MISS, BYPASS, EXPIRED, ... Empty when caching is not in play.',
    COMMENT COLUMN request_length            'Request size in bytes: request line, headers and body, as received from the ingress (so it includes headers the ingress added). 0 before chart 1.4.0.',
    COMMENT COLUMN http_accept               'Accept request header, verbatim. Browsers, HTTP libraries and scrapers each send characteristic values; empty is itself a signal.',
    COMMENT COLUMN http_accept_language      'Accept-Language request header, verbatim. Real browsers almost always send one; a bot fleet tends to send one fixed value or none.',
    COMMENT COLUMN http_accept_encoding      'Accept-Encoding request header, verbatim. Separates HTTP libraries (gzip, deflate) from browsers (gzip, deflate, br, zstd).',
    COMMENT COLUMN http_sec_ch_ua            'Sec-CH-UA client hint (Chromium brands and major versions). A User-Agent claiming Chrome without it, or disagreeing with it, is a forged UA.',
    COMMENT COLUMN http_sec_ch_ua_mobile     'Sec-CH-UA-Mobile client hint: ?0 or ?1.',
    COMMENT COLUMN http_sec_ch_ua_platform   'Sec-CH-UA-Platform client hint, e.g. "Windows". Compare with the OS the User-Agent claims.',
    COMMENT COLUMN http_sec_fetch_site       'Sec-Fetch-Site: same-origin, same-site, cross-site or none. Sent by every current browser, by almost no script.',
    COMMENT COLUMN http_sec_fetch_mode       'Sec-Fetch-Mode: navigate, cors, no-cors, ...',
    COMMENT COLUMN http_sec_fetch_dest       'Sec-Fetch-Dest: document, image, empty (fetch/XHR), ...',
    COMMENT COLUMN http_x_forwarded_for      'X-Forwarded-For as the gateway received it: the client chain plus what the ingress appended. More hops than the ingress adds means an open proxy or a forged header; remote_addr is already resolved from it.',
    COMMENT COLUMN has_cookie                'Whether the request carried any Cookie header. The value is never logged. Browsers on the web client send cookies; most bots never keep one.',
    COMMENT COLUMN header_names              'Sorted, comma-joined names of the request headers the client sent, without those the proxies in front add (gateway.accessLog.fingerprintIgnoreHeaders).',
    COMMENT COLUMN hdr_fp                    'Header fingerprint: MD5 of header_names plus the exact Accept, Accept-Language and Accept-Encoding. Stays the same when a botnet rotates IPs and User-Agents; GROUP BY it, then count uniq(remote_addr). Empty before chart 1.4.0 and for requests that never reached the access phase.',
    COMMENT COLUMN extra_headers             'Request headers listed in gateway.accessLog.extraHeaders, by lower-case name: extra_headers[''dnt'']. Headers the request did not send are absent, not empty.';
ALTER TABLE default.nginx_access_logs
    COMMENT COLUMN remote_net                'Client network computed by ClickHouse from remote_addr as /24 IPv4 or /48 IPv6. After anonymization, count clients with uniq(remote_net) and hdr_fp, not remote_addr.',
    COMMENT COLUMN client_app               'Self-declared X-Kramerius-Client-App header; identifies a caller but grants no trust.',
    COMMENT COLUMN ua_class                 'Coarse class matched from the User-Agent string alone, using first match in files/observability/ua-classes.txt. A forged UA gets the class it claims; compare hdr_fp and Sec-* columns.';

CREATE TABLE IF NOT EXISTS default.blackbox_measurements
(
    timestamp DateTime64(3) COMMENT 'Timestamp supplied by the outside-in probe, in milliseconds.',
    source LowCardinality(String) COMMENT 'Configured blackbox source name.',
    probe LowCardinality(String) COMMENT 'Probe identifier, such as T1 or T2.',
    value_s Float32 COMMENT 'Probe latency in seconds.',
    status LowCardinality(String) COMMENT 'Upstream status verbatim: OK or MOŽNÝ PROBLÉM.'
)
ENGINE = ReplacingMergeTree()
ORDER BY (source, probe, timestamp)
{{- $blackboxTtl := include "kramerius.observability.retentionDays" (dict "root" $root "signal" "blackbox") }}
{{- if gt (int $blackboxTtl) 0 }}
TTL toDateTime(timestamp) + INTERVAL {{ $blackboxTtl }} DAY
{{- end }};

{{- if eq (include "kramerius.observability.detectionEnabled" $root) "true" }}
-- Latest state of every (detector, entity) the detection CronJob has seen; the
-- runner reads it to announce only transitions. Small and kept forever: its
-- history of ok/firing is the record used to tune thresholds.
CREATE TABLE IF NOT EXISTS default.detections
(
    detector     LowCardinality(String) COMMENT 'Detector name = its SQL file under files/observability/detection/.',
    entity       String                 COMMENT 'What fired: an endpoint, disk:<name>, table:<db.table>, ... Unique per detector.',
    state        LowCardinality(String) COMMENT 'firing, or ok once it has cleared.',
    severity     LowCardinality(String) COMMENT 'info | warning | critical, as the detector reports it.',
    summary      String                 COMMENT 'Human-readable message, as sent to the webhook.',
    value        Float64                COMMENT 'The measured value that crossed the threshold; unit depends on the detector.',
    threshold    Float64                COMMENT 'The configured threshold it was compared with.',
    first_seen   DateTime64(3)          COMMENT 'When the current firing episode started.',
    evaluated_at DateTime64(3)          COMMENT 'Last evaluation that wrote this row. Read with FINAL for the latest state.',
    query        String                 COMMENT 'The detector SQL that produced the row, to re-run it as-is.'
)
ENGINE = ReplacingMergeTree(evaluated_at)
ORDER BY (detector, entity);

CREATE TABLE IF NOT EXISTS default.crawler_verifications
(
    ip         String COMMENT 'Claimed crawler client address checked by the detection pre-step.',
    claimed    LowCardinality(String) COMMENT 'googlebot or bingbot, derived from the claimed User-Agent.',
    verified   Bool COMMENT 'True only when forward-confirmed reverse DNS matched the address.',
    ptr        String COMMENT 'PTR name; NXDOMAIN means no PTR; empty means DNS was unknown, not a verified fake.',
    checked_at DateTime64(3) COMMENT 'Time of the DNS check; unknown outcomes are retried after 24 hours.'
)
ENGINE = ReplacingMergeTree(checked_at)
ORDER BY (ip, claimed)
TTL toDateTime(checked_at) + INTERVAL 7 DAY;

{{ end -}}
-- Notes the MCP client should read before writing queries. Kept as a table so
-- it is discoverable through list_tables / a plain SELECT.
CREATE TABLE IF NOT EXISTS default.schema_notes
(
    topic LowCardinality(String),
    note  String
)
ENGINE = ReplacingMergeTree()
ORDER BY topic;

TRUNCATE TABLE IF EXISTS default.schema_notes;

INSERT INTO default.schema_notes (topic, note) VALUES
    ('start-here',      'Prefer the v_* views over raw tables: they pin the schema and are much cheaper. SELECT name FROM system.tables WHERE database = ''default'' AND name LIKE ''v_%''.'),
    ('time-columns',    'nginx_access_logs uses `timestamp`; otel_traces and otel_logs use `Timestamp`; otel_metrics_* use `TimeUnix`. All tables are partitioned by date — always bound the time column or the query scans all history.'),
    ('units',           'nginx_access_logs.response_time_ms and upstream_response_time_ms are MILLISECONDS. otel_traces.Duration is NANOSECONDS. Do not mix them without converting.'),
    ('join-key',        'nginx_access_logs.trace_id = otel_traces.TraceId = otel_logs.TraceId. Rows written before chart 1.4.0 have an empty trace_id and cannot be joined.'),
    ('sampling',        'otel_traces is TAIL-SAMPLED: all errors, all slow traces, and a small percentage of everything else. NEVER use it for counts, rates or totals — on a real workload it under-counts by orders of magnitude. Count HTTP requests from nginx_access_logs and internal calls from v_span_call_rate / v_span_latency_5m, both of which are complete. otel_traces is still the right table for the worst case, because tail sampling keeps every slow trace.'),
    ('span-counting',   'v_span_latency_5m and v_span_call_rate come from the spanmetrics connector, which runs on an unsampled pipeline: exact call counts and latency histograms per service x span x route. Durations there are MILLISECONDS. Use them for "how many times is X called per request" — the fan-out question. v_span_fanout reads otel_traces and is sampled, so read its shape, not its absolute numbers. v_slow_traces and v_span_fanout are parameterized views: call them as v_slow_traces(from = \'...\', to = \'...\').'),
    ('actor',           'nginx_access_logs.actor is the gateway rate-limit profile, not a logged-in user. There is no per-user identity in this database.'),
    ('retention',       'access logs {{ $accessTtl }}d, traces {{ include "kramerius.observability.retentionDays" (dict "root" $root "signal" "traces") }}d, logs {{ include "kramerius.observability.retentionDays" (dict "root" $root "signal" "logs") }}d, metrics {{ include "kramerius.observability.retentionDays" (dict "root" $root "signal" "metrics") }}d. Queries reaching further back return nothing rather than an error.'),
    ('bots',            'Botnets rotate IPs and User-Agents but not their HTTP library: group nginx_access_logs by hdr_fp (or start from v_header_cohorts_1h) and look for fingerprints with many remote_addr, many organization (ASN) values, no cookie, no Sec-Fetch-* and a narrow set of endpoints. A Chrome User-Agent with an empty http_sec_ch_ua is a forged UA.'),
    ('crawler-verification', 'fake-crawler checks a claimed Googlebot/Bingbot address with PTR plus forward DNS. Empty crawler_verifications.ptr means lookup outcome unknown; never treat it as a fake.'),
    ('anonymization',  'After the configured anonymization window, use uniq(remote_net) and hdr_fp to count clients; remote_addr, rl_client and http_x_forwarded_for are reset to defaults.'),
    ('system-tables',   'system.query_log (14d) and system.parts are readable and useful for checking the cost of your own queries and total disk usage.'),
    ('deploys',         'To ask "did this start with a deploy?", compare the event time in default.v_deploys with the incident window; use v_release_compare to compare telemetry split by service.version.');

-- ---------------------------------------------------------------------------
-- Curated views. These are the tool surface an MCP client sees, so they are
-- deliberately few, named for the question they answer, and commented.
-- Views depending on collector-created tables live in views-otel.sql.
-- ---------------------------------------------------------------------------

DROP VIEW IF EXISTS default.v_endpoint_latency_5m;
CREATE VIEW default.v_endpoint_latency_5m AS
SELECT
    toStartOfFiveMinute(timestamp)                        AS bucket,
    endpoint,
    count()                                               AS requests,
    countIf(status >= 500)                                AS errors_5xx,
    countIf(status >= 400 AND status < 500)               AS errors_4xx,
    round(countIf(status >= 500) / count() * 100, 3)      AS error_pct,
    quantileTDigest(0.50)(response_time_ms)               AS p50_ms,
    quantileTDigest(0.95)(response_time_ms)               AS p95_ms,
    quantileTDigest(0.99)(response_time_ms)               AS p99_ms,
    quantileTDigest(0.95)(upstream_response_time_ms)      AS upstream_p95_ms,
    sum(body_bytes_sent)                                  AS bytes_sent
FROM default.nginx_access_logs
GROUP BY bucket, endpoint;

DROP VIEW IF EXISTS default.v_error_budget;
CREATE VIEW default.v_error_budget AS
SELECT
    toStartOfHour(timestamp)                         AS hour,
    endpoint,
    count()                                          AS requests,
    countIf(status >= 500)                           AS failures,
    round(countIf(status >= 500) / count(), 6)       AS failure_ratio
FROM default.nginx_access_logs
GROUP BY hour, endpoint;

DROP VIEW IF EXISTS default.v_upstream_balance;
CREATE VIEW default.v_upstream_balance AS
SELECT
    toStartOfFiveMinute(timestamp)                   AS bucket,
    upstream_addr,
    count()                                          AS requests,
    quantileTDigest(0.95)(upstream_response_time_ms) AS upstream_p95_ms,
    quantileTDigest(0.95)(response_time_ms)          AS total_p95_ms
FROM default.nginx_access_logs
WHERE upstream_addr != ''
GROUP BY bucket, upstream_addr;

-- One row per header fingerprint and hour: how many addresses, networks and
-- User-Agents share it. A botnet shows up as one hdr_fp with hundreds of IPs.
DROP VIEW IF EXISTS default.v_header_cohorts_1h;
CREATE VIEW default.v_header_cohorts_1h AS
SELECT
    toStartOfHour(timestamp)                                   AS hour,
    hdr_fp,
    any(header_names)                                          AS header_names,
    any(http_accept_language)                                  AS accept_language,
    any(http_user_agent)                                       AS sample_user_agent,
    count()                                                    AS requests,
    uniq(remote_addr)                                          AS ips,
    uniq(organization)                                         AS asns,
    uniq(country_code)                                         AS countries,
    uniq(http_user_agent)                                      AS user_agents,
    uniq(endpoint)                                             AS endpoints,
    round(countIf(status IN (403, 429)) / count() * 100, 2)    AS rejected_pct,
    round(countIf(has_cookie) / count() * 100, 2)              AS cookie_pct,
    round(countIf(http_sec_fetch_site != '') / count() * 100, 2) AS sec_fetch_pct
FROM default.nginx_access_logs
WHERE hdr_fp != ''
GROUP BY hour, hdr_fp;

DROP VIEW IF EXISTS default.v_agent_traffic_1h;
CREATE VIEW default.v_agent_traffic_1h AS
SELECT toStartOfHour(timestamp) AS hour, ua_class, client_app,
    multiIf(path = '/mcp', 'mcp', path = '/llms.txt' OR startsWith(path, '/agents/'), 'agent-docs',
      path IN ('/openapi.json', '/search/api/client/v7.0/openapi.json', '/search/api/client/v7.0/swagger.json'), 'openapi-guess', 'api') AS surface,
    count() AS requests, uniq(remote_addr) AS ips,
    countIf(status >= 400) / count() AS error_ratio,
    quantileTDigest(0.95)(response_time_ms) AS p95_ms
FROM default.nginx_access_logs
GROUP BY hour, ua_class, client_app, surface;

DROP VIEW IF EXISTS default.v_cache_effectiveness;
CREATE VIEW default.v_cache_effectiveness AS
SELECT
    toStartOfHour(timestamp)                                AS hour,
    endpoint,
    count()                                                 AS requests,
    countIf(cache_status = 'HIT')                           AS hits,
    round(countIf(cache_status = 'HIT') / count() * 100, 2) AS hit_pct,
    sum(body_bytes_sent)                                    AS bytes_sent
FROM default.nginx_access_logs
WHERE cache_status != ''
GROUP BY hour, endpoint;
{{- end }}

{{/*
Views over the tables the OTEL collector's ClickHouse exporter creates. Run
separately by clickhouse-maintenance.sh, and only once those tables exist —
the exporter creates them when the collector starts.
*/}}
{{- define "kramerius.observability.clickhouseOtelViewsSql" -}}
-- Root spans over a latency threshold, joined back to the complete access log.
-- v_slow_traces and v_span_fanout are parameterized: both read otel_traces in
-- full otherwise (the join's right side and a pre-aggregation see no outer
-- WHERE), so the time range is a required argument rather than a convention.
--   SELECT * FROM default.v_slow_traces(from = '2026-11-20 10:00:00', to = '2026-11-20 11:00:00')
DROP VIEW IF EXISTS default.v_slow_traces;
CREATE VIEW default.v_slow_traces AS
SELECT
    t.Timestamp                                AS timestamp,
    t.TraceId                                  AS trace_id,
    t.ServiceName                              AS service,
    t.SpanName                                 AS span,
    t.Duration / 1000000                       AS duration_ms,
    t.StatusCode                               AS status_code,
    a.endpoint                                 AS endpoint,
    a.status                                   AS http_status,
    a.response_time_ms                         AS gateway_ms,
    a.upstream_response_time_ms                AS upstream_ms
FROM default.otel_traces AS t
LEFT JOIN (
    SELECT trace_id, endpoint, status, response_time_ms, upstream_response_time_ms
    FROM default.nginx_access_logs
    -- the gateway logs on completion, after the trace started
    WHERE timestamp >= {from:DateTime64(3)}
      AND timestamp <  {to:DateTime64(3)} + INTERVAL 5 MINUTE
      AND trace_id != ''
) AS a ON a.trace_id = t.TraceId
WHERE t.Timestamp >= {from:DateTime64(3)}
  AND t.Timestamp <  {to:DateTime64(3)}
  -- A root span either has no parent or, for traffic through the gateway, has
  -- the parent span-id the gateway put in traceparent (the first 16 hex chars
  -- of the trace-id, see gateway_common.set_traceparent); that span is never
  -- exported, so it never appears as a row of its own.
  AND (t.ParentSpanId = '' OR t.ParentSpanId = substring(t.TraceId, 1, 16));

-- Fan-out detector: one request producing many internal calls. This is the
-- signature of the N+1 / repeated-read bug class, and it is invisible in
-- latency percentiles until it is already a crisis.
--
-- Counts here are over SAMPLED spans: use the shape (which span name repeats,
-- and how the ratio moves week over week), not the absolute number.
DROP VIEW IF EXISTS default.v_span_fanout;
CREATE VIEW default.v_span_fanout AS
SELECT
    TraceId                                    AS trace_id,
    min(Timestamp)                             AS started_at,
    any(ServiceName)                           AS service,
    count()                                    AS spans,
    uniqExact(SpanName)                        AS distinct_span_names,
    topK(3)(SpanName)                          AS top_span_names,
    max(Duration) / 1000000                    AS slowest_span_ms
FROM default.otel_traces
WHERE Timestamp >= {from:DateTime64(3)}
  AND Timestamp <  {to:DateTime64(3)}
GROUP BY TraceId;

-- Any metric split by the running application version, for before/after a
-- deploy. service.version is set from the component's image tag.
DROP VIEW IF EXISTS default.v_release_compare;
CREATE VIEW default.v_release_compare AS
SELECT
    toStartOfHour(Timestamp)                          AS hour,
    ServiceName                                       AS service,
    ResourceAttributes['service.version']             AS version,
    SpanName                                          AS span,
    count()                                           AS spans,
    countIf(StatusCode = 'STATUS_CODE_ERROR')         AS errors,
    quantileTDigest(0.95)(Duration) / 1000000         AS p95_ms
FROM default.otel_traces
GROUP BY hour, service, version, span;
{{- end }}

{{- define "kramerius.observability.clickhouseBlackboxViewsSql" -}}
DROP VIEW IF EXISTS default.v_blackbox;
CREATE VIEW default.v_blackbox AS
SELECT timestamp, source, probe, value_s, status
FROM default.blackbox_measurements FINAL;
{{- end }}

{{/*
Views over the spanmetrics output. Separate from the trace views because these
tables are created by the metrics pipeline, which may be enabled independently.
*/}}
{{- define "kramerius.observability.clickhouseSpanMetricViewsSql" -}}
-- EXACT per-span call counts and latency, computed before tail sampling.
--
-- This is the table to count from. otel_traces is sampled; these rows are not.
-- Durations are MILLISECONDS (the connector's unit), unlike otel_traces.Duration
-- which is nanoseconds.
--
-- p95_ms_le is the upper bound of the histogram bucket containing the 95th
-- percentile, not an interpolated percentile — with bounds at 10/50/100/500ms
-- and 1/5/15/60s it answers "which order of magnitude", which is what a bucketed
-- histogram can honestly support. inf when the 95th percentile is in the
-- overflow bucket above the last bound: "slower than 60s", not "60s".
--
-- There is no max here: the spanmetrics connector does not populate Min/Max on
-- explicit-bucket histograms, so those columns are always 0. For the true tail
-- go to otel_traces / v_slow_traces — tail sampling keeps EVERY slow trace, so
-- it is the right table for the worst case and the wrong one for counting.
DROP VIEW IF EXISTS default.v_span_latency_5m;
CREATE VIEW default.v_span_latency_5m AS
WITH arrayFirstIndex(c -> c >= 0.95 * sum(Count), arrayCumSum(sumForEach(BucketCounts))) AS p95_bucket
SELECT
    toStartOfFiveMinute(TimeUnix)                    AS bucket,
    ServiceName                                      AS service,
    Attributes['span.name']                          AS span,
    Attributes['http.route']                         AS route,
    Attributes['http.request.method']                AS method,
    Attributes['status.code']                        AS status_code,
    sum(Count)                                       AS calls,
    sum(Sum)                                         AS total_ms,
    if(sum(Count) = 0, 0, sum(Sum) / sum(Count))     AS mean_ms,
    if(p95_bucket > length(any(ExplicitBounds)),
       inf,
       arrayElement(any(ExplicitBounds), greatest(1, p95_bucket))) AS p95_ms_le
FROM default.otel_metrics_histogram
WHERE MetricName = 'traces.span.metrics.duration'
GROUP BY bucket, service, span, route, method, status_code;

-- Exact call rate and error rate per span. Delta temporality, so a plain sum()
-- over a time range is the true count — no windowed differencing needed.
DROP VIEW IF EXISTS default.v_span_call_rate;
CREATE VIEW default.v_span_call_rate AS
SELECT
    toStartOfFiveMinute(TimeUnix)                               AS bucket,
    ServiceName                                                 AS service,
    Attributes['span.name']                                     AS span,
    Attributes['http.route']                                    AS route,
    sum(Value)                                                  AS calls,
    sumIf(Value, Attributes['status.code'] = 'STATUS_CODE_ERROR') AS errors
FROM default.otel_metrics_sum
WHERE MetricName = 'traces.span.metrics.calls'
GROUP BY bucket, service, span, route;
{{- end }}

{{- define "kramerius.observability.clickhouseOtelLogViewsSql" -}}
-- SeverityNumber >= 17 is ERROR and above in the OTEL log data model.
DROP VIEW IF EXISTS default.v_logs_errors;
CREATE VIEW default.v_logs_errors AS
SELECT
    toStartOfHour(Timestamp)                          AS hour,
    ServiceName                                       AS service,
    ScopeName                                         AS logger,
    LogAttributes['exception.type']                   AS exception_type,
    count()                                           AS occurrences,
    any(Body)                                         AS sample_message,
    anyIf(TraceId, TraceId != '')                     AS sample_trace_id
FROM default.otel_logs
WHERE SeverityNumber >= 17
GROUP BY hour, service, logger, exception_type;
{{- end }}

{{- define "kramerius.observability.vectorPipeline" -}}
{{- $root := . -}}
{{- $geoipAvailable := true -}}
{{- if hasKey . "root" -}}
{{- $root = .root -}}
{{- $geoipAvailable = .geoipAvailable -}}
{{- end -}}
{{- $v := (($root.Values.observability | default dict).vector | default dict) -}}
{{- $endpoints := list -}}
{{- range splitList "\n" ($root.Files.Get "files/gateway/endpoints.txt") -}}
{{- $line := trim . -}}
{{- if and $line (not (hasPrefix "#" $line)) -}}
{{- $endpoints = append $endpoints $line -}}
{{- end -}}
{{- end -}}
{{- $uaClasses := list -}}
{{- range splitList "\n" ($root.Files.Get "files/observability/ua-classes.txt") -}}
{{- $line := trim . -}}
{{- if and $line (not (hasPrefix "#" $line)) -}}
{{- $parts := splitList " " $line -}}
{{- $uaClasses = append $uaClasses (dict "class" (index $parts 0) "regex" (index $parts 1)) -}}
{{- end -}}
{{- end -}}
{{- if $v.pipeline -}}
{{- $v.pipeline -}}
{{- else -}}
{{- if $geoipAvailable }}
enrichment_tables:
  geoip_db:
    type: mmdb
    path: /var/lib/vector-geoip/geoip.mmdb
  asn_db:
    type: mmdb
    path: /var/lib/vector-geoip/asn.mmdb
{{- end }}

sources:
  nginx_access:
    type: file
    include:
      - /var/log/nginx/access.log
      - /var/log/nginx/access.log.1
    read_from: beginning

transforms:
  parse_nginx:
    type: remap
    inputs:
      - nginx_access
    # A line nginx cut short cannot be parsed. Passed on unparsed, it carries Vector's own
    # RFC 3339 timestamp, which ClickHouse rejects, and the whole batch is dropped with it.
    drop_on_error: true
    source: |-
      parsed = parse_json!(.message)
      ts, err = parse_timestamp(string!(parsed.time_local), format: "%d/%b/%Y:%H:%M:%S %z")
      uri_parts = split(string!(parsed.request_uri), "?", limit: 2)
      . = {}
      _ts = if err == null { ts } else { now() }
      .timestamp = format_timestamp!(_ts, format: "%Y-%m-%d %H:%M:%S%.3f")
      .remote_addr = string!(parsed.remote_addr)
      .is_private_ip = (ip_cidr_contains("10.0.0.0/8", .remote_addr) ?? false) ||
                        (ip_cidr_contains("172.16.0.0/12", .remote_addr) ?? false) ||
                        (ip_cidr_contains("192.168.0.0/16", .remote_addr) ?? false) ||
                        (ip_cidr_contains("127.0.0.0/8", .remote_addr) ?? false) ||
                        (ip_cidr_contains("169.254.0.0/16", .remote_addr) ?? false)
      .request_method = string!(parsed.request_method)
      .request_uri = string!(parsed.request_uri)
      .path = string!(uri_parts[0])
      .query_params = string(uri_parts[1]) ?? ""
      .status = to_int!(parsed.status)
      .body_bytes_sent = to_int!(parsed.body_bytes_sent)
      .response_time_ms = to_int(to_float!(parsed.request_time) * 1000.0)
      .http_referer = string(parsed.http_referer) ?? ""
      .http_user_agent = string(parsed.http_user_agent) ?? ""
      .client_app = string(parsed.client_app) ?? ""
      _ua = .http_user_agent
      .ua_class = "other"
{{- range $rule := $uaClasses }}
      if .ua_class == "other" && match(_ua, r'(?i){{ $rule.regex }}') { .ua_class = {{ $rule.class | quote }} }
{{- end }}
      .actor = string(parsed.actor) ?? ""
      .rl_client = string(parsed.rl_client) ?? ""
      .trace_id = string(parsed.trace_id) ?? ""
      .cache_status = string(parsed.cache_status) ?? ""
      .request_length = to_int(parsed.request_length) ?? 0
      .http_accept = string(parsed.http_accept) ?? ""
      .http_accept_language = string(parsed.http_accept_language) ?? ""
      .http_accept_encoding = string(parsed.http_accept_encoding) ?? ""
      .http_sec_ch_ua = string(parsed.http_sec_ch_ua) ?? ""
      .http_sec_ch_ua_mobile = string(parsed.http_sec_ch_ua_mobile) ?? ""
      .http_sec_ch_ua_platform = string(parsed.http_sec_ch_ua_platform) ?? ""
      .http_sec_fetch_site = string(parsed.http_sec_fetch_site) ?? ""
      .http_sec_fetch_mode = string(parsed.http_sec_fetch_mode) ?? ""
      .http_sec_fetch_dest = string(parsed.http_sec_fetch_dest) ?? ""
      .http_x_forwarded_for = string(parsed.http_x_forwarded_for) ?? ""
      .has_cookie = to_bool(parsed.has_cookie) ?? false
      .header_names = string(parsed.header_names) ?? ""
      .hdr_fp = string(parsed.hdr_fp) ?? ""
      # nginx logs an absent header as ""; keep only those the request sent.
      _extra = object(parsed.extra_headers) ?? {}
      .extra_headers = filter(_extra) -> |_name, value| { value != "" }
      # nginx emits one entry per upstream contacted, joined by ", " on a retry
      # and " : " across an internal redirect. The last entry is the attempt
      # that actually produced the response. "-" means the value is absent.
      # The separator regex requires spaces around the colon — a bare [,:] would
      # split "10.1.2.3:8080" at its port.
      _up_time = split(string(parsed.upstream_response_time) ?? "", r',\s*|\s+:\s+')
      _up_addr = split(string(parsed.upstream_addr) ?? "", r',\s*|\s+:\s+')
      _up_stat = split(string(parsed.upstream_status) ?? "", r',\s*|\s+:\s+')
      _t = string(get(_up_time, [length(_up_time) - 1]) ?? "") ?? ""
      _a = string(get(_up_addr, [length(_up_addr) - 1]) ?? "") ?? ""
      _s = string(get(_up_stat, [length(_up_stat) - 1]) ?? "") ?? ""
      .upstream_response_time_ms = if _t == "" || _t == "-" { 0 } else { to_int((to_float(_t) ?? 0.0) * 1000.0) }
      .upstream_addr = if _a == "-" { "" } else { _a }
      .upstream_status = if _s == "" || _s == "-" { 0 } else { to_int(_s) ?? 0 }
      .endpoint = "unknown"
      _path = .path
{{- range $ep := $endpoints }}
{{- $regex := regexReplaceAll "\\{[^}]+\\}" ($ep | replace "." "\\.") "[^/]+" }}
      if .endpoint == "unknown" && match(_path, r'^{{ $regex }}$') { .endpoint = {{ $ep | quote }} }
{{- end }}

  enrich_geoip:
    type: remap
    inputs:
      - parse_nginx
    source: |-
{{- if $geoipAvailable }}
      if !(to_bool(.is_private_ip) ?? false) {
        geo, err = get_enrichment_table_record("geoip_db", {"ip": .remote_addr})
        .continent_code = if err == null { string(geo.continent.code) ?? "" } else { "" }
        .country_code   = if err == null { string(geo.country.iso_code) ?? "" } else { "" }
        .city_name      = if err == null { string(geo.city.names.en) ?? "" } else { "" }

        asn, asn_err = get_enrichment_table_record("asn_db", {"ip": .remote_addr})
        .organization   = if asn_err == null { string(asn.autonomous_system_organization) ?? "" } else { "" }
      } else {
        .continent_code = ""
        .country_code   = ""
        .city_name      = ""
        .organization   = ""
      }
{{- else }}
      .continent_code = ""
      .country_code = ""
      .city_name = ""
      .organization = ""
{{- end }}

sinks:
  clickhouse_access_logs:
    type: clickhouse
    inputs:
      - enrich_geoip
    endpoint: "http://{{ include "kramerius.observability.clickhouseName" $root }}.{{ $root.Values.namespace }}.svc.cluster.local:8123"
    database: default
    table: nginx_access_logs
    compression: gzip
    auth:
      strategy: basic
      # Substituted by Vector from the sidecar's environment (clickhouse-credentials Secret).
      user: "${CLICKHOUSE_USER}"
      password: "${CLICKHOUSE_PASSWORD}"
    # The file source checkpoints only what ClickHouse acknowledged, so a Vector restart re-reads
    # the rest of access.log. While ClickHouse is slow, the memory buffer fills and Vector stops
    # reading; the in-memory access.log holds the backlog until rotation drops access.log.1.
    acknowledgements:
      enabled: true
    buffer:
      type: memory
      max_events: 10000
      when_full: block
{{- end -}}
{{- end }}

{{- define "kramerius.observability.blackboxVectorConfig" -}}
{{- $sources := (((.Values.observability | default dict).blackbox | default dict).sources | default list) -}}
{{- if eq (len $sources) 0 -}}{{- fail "observability.blackbox.sources must contain at least one source when enabled" -}}{{- end -}}
{{- range $s := $sources -}}
{{- if not ($s.name | default "") -}}{{- fail "observability.blackbox.sources[].name is required" -}}{{- end -}}
{{- if not ($s.url | default "") -}}{{- fail "observability.blackbox.sources[].url is required" -}}{{- end -}}
{{- if not (regexMatch "^https?://[^/]+/.+" $s.url) -}}{{- fail "observability.blackbox.sources[].url must be an http(s) URL with a path" -}}{{- end -}}
{{- if le (int ($s.intervalSecs | default 60)) 0 -}}{{- fail "observability.blackbox.sources[].intervalSecs must be greater than zero" -}}{{- end -}}
{{- if not (regexMatch "^[A-Za-z0-9_-]+$" $s.name) -}}{{- fail "observability.blackbox.sources[].name may contain only letters, numbers, underscores, and hyphens" -}}{{- end -}}
{{- end -}}
sources:
{{- range $s := $sources }}
  poll_{{ $s.name }}:
    type: http_client
    endpoint: {{ $s.url | quote }}
    scrape_interval_secs: {{ $s.intervalSecs | default 60 }}
    method: GET
    decoding:
      codec: bytes
    {{- if $s.existingSecret }}
    headers:
      Authorization: {{ printf "Bearer ${BLACKBOX_TOKEN_%s}" ($s.name | upper | replace "-" "_") | quote }}
    {{- end }}
{{- end }}
transforms:
{{- range $s := $sources }}
  parse_{{ $s.name }}:
    type: remap
    inputs: [poll_{{ $s.name }}]
    source: |-
      .items = parse_json!(.message)
      .source = {{ $s.name | quote }}
  rows_{{ $s.name }}:
    type: lua
    inputs: [parse_{{ $s.name }}]
    version: "2"
    hooks:
      process: process
    source: |
      function process(event, emit)
        for _, item in ipairs(event.log.items) do
          local timestamp = string.gsub(string.sub(item.timestamp, 1, 23), "T", " ")
          for _, probe in ipairs({"T1", "T2"}) do
            local value = tonumber(item[probe])
            if value ~= nil then
              emit({log = {
                timestamp = timestamp,
                source = {{ $s.name | quote }},
                probe = probe,
                value_s = value,
                status = tostring(item.status or "")
              }})
            end
          end
        end
      end
{{- end }}
sinks:
  clickhouse_blackbox:
    type: clickhouse
    inputs:
{{- range $s := $sources }}
      - rows_{{ $s.name }}
{{- end }}
    endpoint: "http://{{ include "kramerius.observability.clickhouseName" . }}.{{ .Values.namespace }}.svc.cluster.local:8123"
    database: default
    table: blackbox_measurements
    compression: gzip
    auth:
      strategy: basic
      user: "${CLICKHOUSE_USER}"
      password: "${CLICKHOUSE_PASSWORD}"
{{- end }}

{{/*
Reject settings for storage and scheduled downloaders that no longer exist.
Helm retains unknown values on upgrade, which would otherwise make an operator
think the old PVC or refresh schedule still controls the running gateway.
*/}}
{{- define "kramerius.observability.rejectRemovedGeoipValues" -}}
{{- $vector := ((.Values.observability | default dict).vector | default dict) -}}
{{- if hasKey $vector "buffer" -}}
{{- $buffer := $vector.buffer | default dict -}}
{{- if hasKey $buffer "storage" -}}
{{- fail "observability.vector.buffer.storage was removed: Vector now keeps GeoIP databases in a per-pod emptyDir and has no buffer PVC; delete this key from your values." -}}
{{- end -}}
{{- end -}}
{{- $geoip := $vector.geoip | default dict -}}
{{- if hasKey $geoip "image" -}}
{{- fail "observability.vector.geoip.image was removed: the gateway Vector image now downloads GeoIP databases; delete this key from your values." -}}
{{- end -}}
{{- $updater := $geoip.updater | default dict -}}
{{- if hasKey $updater "schedule" -}}
{{- fail "observability.vector.geoip.updater.schedule was removed: GeoIP databases are downloaded at gateway pod start; delete this key from your values." -}}
{{- end -}}
{{- end }}

{{/*
Collector pipelines beyond traces. Shared by the collector config and the
clickhouse-maintenance Job, which waits for the tables these exporters create.
Emit "true" or "".
*/}}
{{- define "kramerius.observability.collectorLogsEnabled" -}}
{{- include "kramerius.observability.anySignalEnabled" (dict "root" . "signal" "logs") -}}
{{- end }}

{{/*
spanmetrics emits metrics, so the metrics pipeline and its exporter are
required whenever it is on — independently of whether any JVM exports metrics
of its own.
*/}}
{{- define "kramerius.observability.collectorMetricsEnabled" -}}
{{- $sm := (((((.Values.observability | default dict).otel | default dict).collector | default dict).spanMetrics) | default dict) -}}
{{- if or (eq (include "kramerius.observability.anySignalEnabled" (dict "root" . "signal" "metrics")) "true") ($sm.enabled | default false) -}}true{{- end -}}
{{- end }}

{{/*
Tables the collector's ClickHouse exporters create at startup, space-separated:
one representative per exporter, the one its views depend on. Empty when the
collector is disabled.
*/}}
{{- define "kramerius.observability.collectorTables" -}}
{{- if eq (include "kramerius.observability.otelCollectorEnabled" .) "true" -}}
{{- $t := list "default.otel_traces" -}}
{{- if eq (include "kramerius.observability.collectorLogsEnabled" .) "true" -}}{{- $t = append $t "default.otel_logs" -}}{{- end -}}
{{- if eq (include "kramerius.observability.collectorMetricsEnabled" .) "true" -}}{{- $t = append $t "default.otel_metrics_histogram" -}}{{- end -}}
{{- join " " $t -}}
{{- end -}}
{{- end }}

{{- define "kramerius.observability.otelCollectorConfig" -}}
{{- $root := . -}}
{{- $otel := (((.Values.observability | default dict).otel) | default dict) -}}
{{- $collector := ($otel.collector | default dict) -}}
{{- if $collector.config }}
{{- $collector.config -}}
{{- else }}
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 0.0.0.0:4317

processors:
  memory_limiter:
    check_interval: 1s
    limit_mib: 512
    spike_limit_mib: 128
  batch:
    send_batch_size: 1000
    timeout: 1s
  tail_sampling:
    decision_wait: {{ default "10s" $collector.decisionWait }}
    num_traces: {{ default 50000 $collector.numTraces }}
    expected_new_traces_per_sec: {{ default 1000 $collector.expectedNewTracesPerSec }}
    policies:
      - name: errors-by-status-code
        type: status_code
        status_code:
          status_codes: [ERROR]
      - name: errors-by-http-status
        type: numeric_attribute
        numeric_attribute:
          key: http.response.status_code
          min_value: 400
          max_value: 599
      - name: slow-traces
        type: latency
        latency:
          threshold_ms: {{ default 1000 $collector.latencyThresholdMs }}
      - name: baseline-probabilistic
        type: probabilistic
        probabilistic:
          sampling_percentage: {{ default 10 $collector.probabilisticPercentage }}

{{/*
  Pipelines follow what any component actually exports, not just the
  chart-wide default — a per-component `signals` override must not produce
  telemetry the collector then drops on the floor.
*/}}
{{- $logsOn := eq (include "kramerius.observability.collectorLogsEnabled" $root) "true" }}
{{- $sm := ($collector.spanMetrics | default dict) }}
{{- $smOn := ($sm.enabled | default false) }}
{{- $metricsOn := eq (include "kramerius.observability.collectorMetricsEnabled" $root) "true" }}
{{- if $smOn }}

connectors:
  {{/*
    Pre-sampling span aggregates.

    tail_sampling keeps all errors, all slow traces and a small percentage of
    the rest. That is right for triage and fatal for counting: "how many
    storage reads per request" computed over a 10 % sample answers a different
    question, and a generic SQL client has no way to know it is being lied to.

    This connector sits on a pipeline with NO sampler, so it sees 100 % of
    spans and produces exact call counts and latency histograms — at a
    fraction of raw span cost, which is what lets traces drop to 14 days.
  */}}
  spanmetrics:
    {{/* Pinned so metric names do not move with the collector version. */}}
    namespace: traces.span.metrics
    histogram:
      explicit:
        buckets: [{{ join ", " ($sm.histogramBuckets | default (list "10ms" "50ms" "100ms" "500ms" "1s" "5s" "15s" "60s")) }}]
    {{- with ($sm.dimensions | default list) }}
    dimensions:
      {{- range . }}
      - name: {{ . }}
      {{- end }}
    {{- end }}
    {{/*
      Delta, not cumulative: with cumulative counters every ClickHouse query
      becomes a windowed-difference problem, and the whole point here is that
      counting stays a plain sum().
    */}}
    aggregation_temporality: AGGREGATION_TEMPORALITY_DELTA
    metrics_flush_interval: {{ $sm.flushInterval | default "30s" }}
    {{/* Exemplars carry trace_id, so a histogram bucket links back to real spans. */}}
    exemplars:
      enabled: true
{{- end }}

exporters:
  clickhouse:
    endpoint: tcp://{{ printf "%s.%s.svc.cluster.local:9000" (include "kramerius.observability.clickhouseName" $root) $root.Values.namespace }}
    database: default
    traces_table_name: otel_traces
    ttl: {{ mul (int (include "kramerius.observability.retentionDays" (dict "root" $root "signal" "traces"))) 24 }}h
    create_schema: true
    username: ${env:CLICKHOUSE_USER}
    password: ${env:CLICKHOUSE_PASSWORD}
    timeout: 10s
    retry_on_failure:
      enabled: true
      initial_interval: 5s
      max_interval: 30s
      max_elapsed_time: 300s
{{- if $logsOn }}
  # Separate exporter instances only so each signal gets its own ttl: the
  # exporter applies ttl at CREATE TABLE time, and clickhouse-maintenance
  # re-applies it afterwards.
  clickhouse/logs:
    endpoint: tcp://{{ printf "%s.%s.svc.cluster.local:9000" (include "kramerius.observability.clickhouseName" $root) $root.Values.namespace }}
    database: default
    logs_table_name: otel_logs
    ttl: {{ mul (int (include "kramerius.observability.retentionDays" (dict "root" $root "signal" "logs"))) 24 }}h
    create_schema: true
    username: ${env:CLICKHOUSE_USER}
    password: ${env:CLICKHOUSE_PASSWORD}
    timeout: 10s
    retry_on_failure:
      enabled: true
      initial_interval: 5s
      max_interval: 30s
      max_elapsed_time: 300s
{{- end }}
{{- if $metricsOn }}
  clickhouse/metrics:
    endpoint: tcp://{{ printf "%s.%s.svc.cluster.local:9000" (include "kramerius.observability.clickhouseName" $root) $root.Values.namespace }}
    database: default
    # Table names are the exporter defaults — otel_metrics_gauge, _sum,
    # _histogram, _exponential_histogram, _summary. Not overridden here because
    # the `metrics_tables` key does not exist in the pinned collector version,
    # and clickhouse-maintenance looks for exactly those default names.
    ttl: {{ mul (int (include "kramerius.observability.retentionDays" (dict "root" $root "signal" "metrics"))) 24 }}h
    create_schema: true
    username: ${env:CLICKHOUSE_USER}
    password: ${env:CLICKHOUSE_PASSWORD}
    timeout: 10s
    retry_on_failure:
      enabled: true
      initial_interval: 5s
      max_interval: 30s
      max_elapsed_time: 300s
{{- end }}

service:
  pipelines:
    # Sampled: what gets stored as raw spans.
    traces:
      receivers: [otlp]
      processors: [memory_limiter, tail_sampling, batch]
      exporters: [clickhouse]
{{- if $smOn }}
    # Unsampled: the same spans, aggregated. No tail_sampling in this pipeline
    # — that is the entire point of it existing separately.
    traces/spanmetrics:
      receivers: [otlp]
      processors: [memory_limiter]
      exporters: [spanmetrics]
{{- end }}
{{- if $logsOn }}
    # No tail_sampling on logs, ever. A log line is a couple of hundred bytes,
    # so sampling saves almost nothing, and it breaks every "show me the
    # exception for this trace" query — which is the reason logs are collected.
    logs:
      receivers: [otlp]
      processors: [memory_limiter, batch]
      exporters: [clickhouse/logs]
{{- end }}
{{- if $metricsOn }}
    metrics:
      receivers: [otlp{{ if $smOn }}, spanmetrics{{ end }}]
      processors: [memory_limiter, batch]
      exporters: [clickhouse/metrics]
{{- end }}
{{- end }}
{{- end }}

{{- define "kramerius.perAppJavaagentCatalinaFlags" -}}
{{- $flags := list }}
{{- range .javaagents }}
{{- $path := printf "/root/.kramerius4/javaagents/%s" .jarFile }}
{{- $suffix := .argumentSuffix | default "" }}
{{- $flags = append $flags (printf "-javaagent:%s%s" $path $suffix) }}
{{- end }}
{{- join " " $flags }}
{{- end }}

{{- define "kramerius.perAppJavaagentVolumeMounts" -}}
{{- $root := .root }}
{{- $javaagents := .javaagents | default list }}
{{- $otelComp := .otelComp | default dict }}
{{- range $javaagents }}
- mountPath: "/root/.kramerius4/javaagents/{{ .jarFile }}"
  name: javaagents-dir
  subPath: {{ .jarFile | quote }}
  readOnly: true
{{- end }}
{{- $otelJarName := (($root.Values.observability).otel).jarName | default "" }}
{{- if and $otelComp.enabled $otelJarName }}
- mountPath: "/root/.kramerius4/javaagents/{{ $otelJarName }}"
  name: javaagents-dir
  subPath: {{ $otelJarName | quote }}
  readOnly: true
{{- end }}
{{- end }}

{{- define "kramerius.perAppJavaagentVolumes" -}}
{{- $root := .root }}
{{- $javaagents := .javaagents | default list }}
{{- $otelComp := .otelComp | default dict }}
{{- $otelJarName := (($root.Values.observability).otel).jarName | default "" }}
{{- $needsVolume := or (gt (len $javaagents) 0) (and $otelComp.enabled $otelJarName) }}
{{- if $needsVolume }}
{{ include "kramerius.sharedStorageVolume" (dict "root" $root "volumeName" "javaagents-dir" "storageKey" "javaagents") }}
{{- end }}
{{- end }}

{{/*
Resolve the effective signal config for one component: observability.otel.signals
deep-merged with the component's own `signals` block, the component winning.

Single resolution point so traces/logs/metrics cannot drift between components.
Usage: include "kramerius.observability.otelSignals" (dict "root" . "compOtel" $c)
Returns JSON (helpers cannot return dicts) — parse it with fromJson.
*/}}
{{- define "kramerius.observability.otelSignals" -}}
{{- $global := ((($.root.Values.observability | default dict).otel | default dict).signals | default dict) -}}
{{- $comp := ((.compOtel | default dict).signals | default dict) -}}
{{- $defaults := dict
      "traces"  (dict "enabled" true  "sampler" "parentbased_always_on")
      "logs"    (dict "enabled" false "captureMdc" true "captureSource" false)
      "metrics" (dict "enabled" false "exportIntervalMs" 60000 "runtime" true) -}}
{{- mustMergeOverwrite $defaults (deepCopy $global) (deepCopy $comp) | mustToJson -}}
{{- end }}

{{/*
Is a signal enabled for ANY instrumented component?

The collector needs its logs/metrics pipeline whenever a single component
exports that signal — gating on observability.otel.signals alone would drop
everything a per-component override turned on.

Usage: include "kramerius.observability.anySignalEnabled" (dict "root" . "signal" "logs")
Emits "true" or "".
*/}}
{{- define "kramerius.observability.anySignalEnabled" -}}
{{- $root := .root -}}
{{- $signal := .signal -}}
{{- $otel := (($root.Values.observability | default dict).otel | default dict) -}}
{{- $comps := list ($otel.krameriusPublic | default dict) ($otel.krameriusCurator | default dict) ($otel.processManager | default dict) -}}
{{- $workersDefault := ($otel.workersDefault | default dict) -}}
{{- range ($root.Values.workerGroups | default list) -}}
{{- $comps = append $comps (.otel | default $workersDefault) -}}
{{- end -}}
{{- $found := false -}}
{{- range $c := $comps -}}
{{- if $c.enabled -}}
{{- $sig := include "kramerius.observability.otelSignals" (dict "root" $root "compOtel" $c) | fromJson -}}
{{- if (index $sig $signal).enabled -}}{{- $found = true -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- if $found -}}true{{- end -}}
{{- end }}

{{- define "kramerius.otelJvmOpts" -}}
{{- $root := .root }}
{{- $compOtel := .compOtel | default dict }}
{{- $serviceName := .serviceName | default "" }}
{{- $serviceVersion := .serviceVersion | default "" }}
{{- if $compOtel.enabled }}
{{- $globalOtel := ($root.Values.observability).otel | default dict }}
{{- $jarName := $globalOtel.jarName | default "" }}
{{- if $jarName }}
{{- $sig := include "kramerius.observability.otelSignals" (dict "root" $root "compOtel" $compOtel) | fromJson }}
{{- $traces := $sig.traces }}
{{- $logs := $sig.logs }}
{{- $metrics := $sig.metrics }}
{{- $opts := list }}
{{- $opts = append $opts (printf "-javaagent:/root/.kramerius4/javaagents/%s" $jarName) }}
{{- if $serviceName }}
{{- $opts = append $opts (printf "-Dotel.service.name=%s" $serviceName) }}
{{- $opts = append $opts "-Dotel.service.instance.id=$(POD_NAME)" }}
{{/*
  service.version is what makes "did this regression start with the 7.2.2
  rollout" answerable in SQL (v_release_compare). It comes from the
  component's image tag, which the caller passes in.
*/}}
{{- $attrs := list "host.name=$(POD_NAME)" }}
{{- if $serviceVersion }}
{{- $attrs = append $attrs (printf "service.version=%s" $serviceVersion) }}
{{- end }}
{{- with ($root.Values.observability.environment | default "") }}
{{- $attrs = append $attrs (printf "deployment.environment=%s" .) }}
{{- end }}
{{- $opts = append $opts (printf "-Dotel.resource.attributes=%s" (join "," $attrs)) }}
{{- end }}
{{- $endpoint := include "kramerius.observability.otelExporterEndpoint" $root }}
{{- $opts = append $opts (printf "-Dotel.exporter.otlp.endpoint=%s" $endpoint) }}
{{- $opts = append $opts (printf "-Dotel.exporter.otlp.protocol=%s" ($globalOtel.protocol | default "grpc")) }}
{{/* --- traces --- */}}
{{- if $traces.enabled }}
{{- $opts = append $opts "-Dotel.traces.exporter=otlp" }}
{{- $opts = append $opts (printf "-Dotel.traces.sampler=%s" ($traces.sampler | default "parentbased_always_on")) }}
{{- else }}
{{- $opts = append $opts "-Dotel.traces.exporter=none" }}
{{- end }}
{{/*
  --- logs ---
  These flags control what the agent EXPORTS. What the logging framework
  EMITS is the gate on verbosity: the agent has no level filter of its own,
  so lowering the level means changing logging.properties. See
  defaultLoggingProperties.
*/}}
{{- if $logs.enabled }}
{{- $opts = append $opts "-Dotel.logs.exporter=otlp" }}
{{/* Enable all three appenders; the ones with no matching classpath are no-ops. */}}
{{- $opts = append $opts "-Dotel.instrumentation.java-util-logging.enabled=true" }}
{{- $opts = append $opts "-Dotel.instrumentation.log4j-appender.enabled=true" }}
{{- $opts = append $opts "-Dotel.instrumentation.logback-appender.enabled=true" }}
{{- if $logs.captureMdc }}
{{- $opts = append $opts "-Dotel.instrumentation.log4j-appender.experimental.capture-mdc-attributes=*" }}
{{- $opts = append $opts "-Dotel.instrumentation.logback-appender.experimental.capture-mdc-attributes=*" }}
{{- end }}
{{- if $logs.captureSource }}
{{- $opts = append $opts "-Dotel.instrumentation.log4j-appender.experimental-log-attributes=true" }}
{{- $opts = append $opts "-Dotel.instrumentation.logback-appender.experimental-log-attributes=true" }}
{{- end }}
{{- else }}
{{- $opts = append $opts "-Dotel.logs.exporter=none" }}
{{- end }}
{{/* --- metrics --- */}}
{{- if $metrics.enabled }}
{{- $opts = append $opts "-Dotel.metrics.exporter=otlp" }}
{{- $opts = append $opts (printf "-Dotel.metric.export.interval=%v" ($metrics.exportIntervalMs | default 60000)) }}
{{- $opts = append $opts (printf "-Dotel.instrumentation.runtime-telemetry.enabled=%v" ($metrics.runtime | default false)) }}
{{- if $metrics.runtimeJfr }}
{{- $opts = append $opts "-Dotel.instrumentation.runtime-telemetry-java17.enable-all=true" }}
{{- end }}
{{- else }}
{{- $opts = append $opts "-Dotel.metrics.exporter=none" }}
{{- end }}
{{- $methods := $compOtel.includeMethods | default list }}
{{- if $methods }}
{{- $opts = append $opts (printf "\"-Dotel.instrumentation.methods.include=%s\"" (join ";" $methods)) }}
{{- end }}
{{- join " " $opts }}
{{- end }}
{{- end }}
{{- end }}
