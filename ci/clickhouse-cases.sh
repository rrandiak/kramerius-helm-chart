#!/usr/bin/env bash
# Runs the rendered clickhouse-maintenance Job script against a real ClickHouse
# (the version pinned in values.yaml) seeded with pre-1.4.0 tables, then checks
# the outcomes that only show up against a server: migration, views, the mcp
# user's limits. Reads the maximal profile rendered by render-matrix.sh.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly RENDER_DIR="${RENDER_DIR:-$CHART_ROOT/.run/render}"
readonly SQL_DIR="$RENDER_DIR/clickhouse-sql"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"
readonly CONTAINER="kramerius-chart-clickhouse-check"
readonly ADMIN_PASSWORD="ci-admin"
readonly MCP_PASSWORD="ci-mcp"

image="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["observability"]["clickhouse"]["image"]
print(f"docker.io/{image['repository']}:{image['tag']}")
PY
)"

rm -rf "$SQL_DIR"
python3 "$CHART_ROOT/ci/manifests.py" extract "$RENDER_DIR/maximal-ingress.yaml" "$SQL_DIR" \
  'clickhouse-maintenance.sh' '*.sql'
readonly SCRIPT_DIR="$SQL_DIR/clickhouse-maintenance"
readonly ANON_RENDER="$SQL_DIR/anonymize-on.yaml"
helm template kramerius "$CHART_ROOT" -f "$CHART_ROOT/values.maximal.yaml" \
  -f "$CHART_ROOT/ci/values.ci.yaml" --set observability.clickhouse.anonymizeAfterDays=90 >"$ANON_RENDER"
python3 "$CHART_ROOT/ci/manifests.py" extract "$ANON_RENDER" "$SQL_DIR/anonymize-on" \
  'clickhouse-maintenance.sh' '*.sql'
grep -q 'name: ANONYMIZE_AFTER_DAYS' "$ANON_RENDER"
grep -q 'value: "90"' "$ANON_RENDER"

cleanup() { "$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
cleanup

"$DOCKER" run -d --name "$CONTAINER" \
  -e CLICKHOUSE_USER=admin -e CLICKHOUSE_PASSWORD="$ADMIN_PASSWORD" \
  -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
  -v "$SCRIPT_DIR:/sql:ro" "$image" >/dev/null

as_admin() {
  "$DOCKER" exec -i "$CONTAINER" clickhouse client --user admin --password "$ADMIN_PASSWORD" "$@"
}

as_mcp() {
  "$DOCKER" exec -i "$CONTAINER" clickhouse client --user mcp --password "$MCP_PASSWORD" "$@"
}

run_maintenance() {
  local anonymize_days="${1:-0}"
  "$DOCKER" exec \
    -e CH_HOST=localhost -e CLICKHOUSE_USER=admin -e CLICKHOUSE_PASSWORD="$ADMIN_PASSWORD" \
    -e RETENTION_ACCESS_LOGS=90 -e RETENTION_TRACES=14 -e RETENTION_LOGS=30 \
    -e RETENTION_METRICS=400 -e RETENTION_BLACKBOX=90 -e TABLE_WAIT_SECONDS=1 -e MCP_PASSWORD="$MCP_PASSWORD" \
    -e ANONYMIZE_AFTER_DAYS="$anonymize_days" \
    "$CONTAINER" sh /sql/clickhouse-maintenance.sh
}

for _ in $(seq 60); do
  as_admin --query "SELECT 1" >/dev/null 2>&1 && break
  sleep 1
done
as_admin --multiquery <"$CHART_ROOT/ci/fixtures/clickhouse-pre-1.4.0.sql"

failed=0
# expect <description> <expected> <actual>
expect() {
  if [[ "$2" == "$3" ]]; then
    echo "ok   $1"
    return
  fi
  echo "FAIL $1: expected '$2', got '$3'"
  failed=1
}

expect "maintenance succeeds on a pre-1.4.0 install" 0 \
  "$(run_maintenance >"$SQL_DIR/run1.log" 2>&1; echo $?)"
expect "maintenance is idempotent" 0 "$(run_maintenance >"$SQL_DIR/run2.log" 2>&1; echo $?)"
expect "anonymization maintenance sets column TTLs at the 90-day retention" 0 \
  "$(run_maintenance 90 >"$SQL_DIR/anonymize-on.log" 2>&1; echo $?)"
ttl_columns() {
  local output="$1"
  as_admin --query "SHOW CREATE TABLE default.nginx_access_logs" >"$SQL_DIR/$output"
  python3 - "$SQL_DIR/$output" <<'PY'
import pathlib, sys
ddl = pathlib.Path(sys.argv[1]).read_text().replace(r'\n', '\n').replace(r'\`', '`')
columns = ('remote_addr', 'rl_client', 'http_x_forwarded_for')
print(sum(any(line.lstrip().startswith(f'`{name}` ') and ' TTL ' in line for line in ddl.splitlines()) for name in columns))
PY
}
expect "all three address columns have TTLs" 3 \
  "$(ttl_columns show-create-on.sql)"
alter_count() {
  as_admin --query "SYSTEM FLUSH LOGS" >/dev/null
  as_admin --query "SELECT count() FROM system.query_log
    WHERE type = 'QueryFinish'
      AND startsWith(query, 'ALTER TABLE default.nginx_access_logs MODIFY COLUMN')"
}
before=$(alter_count)
expect "repeating 90-day anonymization succeeds" 0 \
  "$(run_maintenance 90 >"$SQL_DIR/anonymize-on-repeat.log" 2>&1; echo $?)"
after=$(alter_count)
expect "unchanged 90-day anonymization issues no access-log ALTER" "$before" "$after"
expect "anonymization maintenance removes column TTLs when disabled" 0 \
  "$(run_maintenance 0 >"$SQL_DIR/anonymize-off.log" 2>&1; echo $?)"
expect "address column TTLs are gone after disable" 0 \
  "$(ttl_columns show-create-off.sql)"
before=$(alter_count)
expect "repeating disabled anonymization succeeds" 0 \
  "$(run_maintenance 0 >"$SQL_DIR/anonymize-off-repeat.log" 2>&1; echo $?)"
after=$(alter_count)
expect "repeating disabled anonymization issues no access-log ALTER" "$before" "$after"

expect "upgrade adds rl_client (1.3.3) to an old access-log table" 1 \
  "$(as_admin --query "SELECT count() FROM system.columns
    WHERE table = 'nginx_access_logs' AND name = 'rl_client'")"

expect "upgrade adds the client fingerprint columns (1.4.0) to an old access-log table" 19 \
  "$(as_admin --query "SELECT count() FROM system.columns
    WHERE table = 'nginx_access_logs' AND name IN ('request_length', 'http_accept',
      'http_accept_language', 'http_accept_encoding', 'http_sec_ch_ua', 'http_sec_ch_ua_mobile',
      'http_sec_ch_ua_platform', 'http_sec_fetch_site', 'http_sec_fetch_mode', 'http_sec_fetch_dest',
      'http_x_forwarded_for', 'has_cookie', 'header_names', 'hdr_fp', 'extra_headers', 'rl_client',
      'remote_net', 'ua_class', 'client_app')")"

# Rows as the Vector sink sends them (JSONEachRow): one fingerprint from three
# addresses, the extra headers as a JSON object.
as_admin --query "INSERT INTO default.nginx_access_logs FORMAT JSONEachRow" <<'JSON'
{"timestamp":"2026-12-19 10:00:00.000","remote_addr":"192.0.2.1","request_method":"GET","request_uri":"/a","path":"/a","status":200,"body_bytes_sent":1,"response_time_ms":1,"http_referer":"","http_user_agent":"ua1","has_cookie":false,"hdr_fp":"fp-bot","extra_headers":{"dnt":"1"}}
{"timestamp":"2026-12-19 10:01:00.000","remote_addr":"192.0.2.2","request_method":"GET","request_uri":"/a","path":"/a","status":429,"body_bytes_sent":1,"response_time_ms":1,"http_referer":"","http_user_agent":"ua2","has_cookie":false,"hdr_fp":"fp-bot","extra_headers":{}}
{"timestamp":"2026-12-19 10:02:00.000","remote_addr":"192.0.2.3","request_method":"GET","request_uri":"/a","path":"/a","status":200,"body_bytes_sent":1,"response_time_ms":1,"http_referer":"","http_user_agent":"ua3","has_cookie":true,"hdr_fp":"fp-bot","extra_headers":{}}
JSON
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, status, body_bytes_sent, response_time_ms, http_referer, http_user_agent, ua_class, client_app) VALUES
('2026-12-19 10:03:00','192.0.2.77','GET','/mcp','/mcp',200,1,1,'','ua','ai-crawler','kramerius-agents'),
('2026-12-19 10:04:00','2001:db8:abcd:1234::1','GET','/llms.txt','/llms.txt',200,1,1,'','ua','ai-crawler',''),
('2026-12-19 10:05:00','garbage','GET','/bad','/bad',200,1,1,'','ua','other','')"
expect "remote_net masks IPv4 to /24" "192.0.2.0/24" \
  "$(as_admin --query "SELECT remote_net FROM default.nginx_access_logs WHERE remote_addr='192.0.2.77'")"
expect "remote_net masks IPv6 to /48" "2001:db8:abcd::/48" \
  "$(as_admin --query "SELECT remote_net FROM default.nginx_access_logs WHERE remote_addr='2001:db8:abcd:1234::1'")"
expect "remote_net handles an unparsable address without error" "" \
  "$(as_admin --query "SELECT remote_net FROM default.nginx_access_logs WHERE remote_addr='garbage'")"
expect "v_agent_traffic_1h classifies MCP and agent documents" "2" \
  "$(as_admin --query "SELECT countIf(surface='mcp') + countIf(surface='agent-docs') FROM default.v_agent_traffic_1h WHERE client_app='kramerius-agents' OR hour=toStartOfHour(toDateTime('2026-12-19 10:04:00'))")"
expect "extra_headers arrives from JSON as a map" 1 \
  "$(as_admin --query "SELECT extra_headers['dnt'] FROM default.nginx_access_logs
    WHERE remote_addr = '192.0.2.1'")"
expect "v_header_cohorts_1h counts the addresses and UAs sharing a fingerprint" "3	3	33.33	33.33" \
  "$(as_admin --query "SELECT ips, user_agents, rejected_pct, cookie_pct
    FROM default.v_header_cohorts_1h WHERE hdr_fp = 'fp-bot'")"

# A request through the gateway: its app root span's parent is the span-id the
# gateway put in traceparent, which is never exported as a span of its own.
readonly TRACE_ID="0af7651916cd43dd8448eb211c80319c"
as_admin --multiquery <<SQL
INSERT INTO default.otel_traces (Timestamp, TraceId, SpanId, ParentSpanId, SpanName, ServiceName, Duration, StatusCode)
VALUES (now64(9), '$TRACE_ID', 'b7ad6b7169203331', substring('$TRACE_ID', 1, 16), 'GET /search', 'kramerius-public', 2000000000, 'Ok');
INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, endpoint, status, body_bytes_sent, response_time_ms, http_referer, http_user_agent, trace_id)
VALUES (now64(3), '1.2.3.4', 'GET', '/search', '/search', '/search/api/client/v7.0/search', 200, 10, 2100, '', 'ua', '$TRACE_ID');
SQL
expect "v_slow_traces finds the root span of gateway traffic, joined to its access log" \
  "/search/api/client/v7.0/search" \
  "$(as_admin --query "SELECT endpoint FROM default.v_slow_traces(
      from = now64(3) - INTERVAL 1 HOUR, to = now64(3) + INTERVAL 1 HOUR)
    WHERE trace_id = '$TRACE_ID'")"

# The fixture's two histogram rows share a span and bucket; together half of
# their calls sit in the overflow bucket above the last bound (60s).
expect "p95 in the overflow bucket reads as inf, not as the last bound" inf \
  "$(as_admin --query "SELECT max(p95_ms_le) FROM default.v_span_latency_5m")"

expect "mcp cannot lift max_execution_time per query" "rejected" \
  "$(as_mcp --query "SELECT 1 SETTINGS max_execution_time = 0" >/dev/null 2>&1 &&
    echo accepted || echo rejected)"
expect "mcp cannot lift max_rows_to_read per query" "rejected" \
  "$(as_mcp --query "SELECT 1 SETTINGS max_rows_to_read = 0" >/dev/null 2>&1 &&
    echo accepted || echo rejected)"
expect "mcp can still run a plain read" 1 "$(as_mcp --query "SELECT 1")"

# A changed queryTimeout must reach the existing profile on the next run.
"$DOCKER" exec "$CONTAINER" sh -c 'sed "s/= 30 *MIN 1 MAX 30/= 20 MIN 1 MAX 20/" /sql/mcp-access.sql > /tmp/changed.sql'
as_admin --queries-file /tmp/changed.sql
expect "a changed limit reaches the existing profile" 20 \
  "$(as_admin --query "SELECT max FROM system.settings_profile_elements
    WHERE profile_name = 'mcp_profile' AND setting_name = 'max_execution_time'")"
expect "the role keeps its profile after the change" 1 \
  "$(as_admin --query "SELECT count() FROM system.settings_profile_elements
    WHERE role_name = 'mcp_reader' AND inherit_profile = 'mcp_profile'")"

if [[ "$failed" -ne 0 ]]; then
  echo "--- maintenance output (first run):"
  cat "$SQL_DIR/run1.log"
  echo "--- SHOW CREATE TABLE:"
  cat "$SQL_DIR/show-create-on.sql"
fi
exit "$failed"
