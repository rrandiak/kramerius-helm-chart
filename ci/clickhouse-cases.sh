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

cleanup() { "$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT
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
  "$DOCKER" exec \
    -e CH_HOST=localhost -e CLICKHOUSE_USER=admin -e CLICKHOUSE_PASSWORD="$ADMIN_PASSWORD" \
    -e RETENTION_ACCESS_LOGS=90 -e RETENTION_TRACES=14 -e RETENTION_LOGS=30 \
    -e RETENTION_METRICS=400 -e RETENTION_BLACKBOX=90 -e TABLE_WAIT_SECONDS=1 -e MCP_PASSWORD="$MCP_PASSWORD" \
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

expect "upgrade adds rl_client (1.3.3) to an old access-log table" 1 \
  "$(as_admin --query "SELECT count() FROM system.columns
    WHERE table = 'nginx_access_logs' AND name = 'rl_client'")"

expect "upgrade adds the client fingerprint columns (1.4.0) to an old access-log table" 16 \
  "$(as_admin --query "SELECT count() FROM system.columns
    WHERE table = 'nginx_access_logs' AND name IN ('request_length', 'http_accept',
      'http_accept_language', 'http_accept_encoding', 'http_sec_ch_ua', 'http_sec_ch_ua_mobile',
      'http_sec_ch_ua_platform', 'http_sec_fetch_site', 'http_sec_fetch_mode', 'http_sec_fetch_dest',
      'http_x_forwarded_for', 'has_cookie', 'header_names', 'hdr_fp', 'extra_headers', 'rl_client')")"

# Rows as the Vector sink sends them (JSONEachRow): one fingerprint from three
# addresses, the extra headers as a JSON object.
as_admin --query "INSERT INTO default.nginx_access_logs FORMAT JSONEachRow" <<'JSON'
{"timestamp":"2026-12-19 10:00:00.000","remote_addr":"192.0.2.1","request_method":"GET","request_uri":"/a","path":"/a","status":200,"body_bytes_sent":1,"response_time_ms":1,"http_referer":"","http_user_agent":"ua1","has_cookie":false,"hdr_fp":"fp-bot","extra_headers":{"dnt":"1"}}
{"timestamp":"2026-12-19 10:01:00.000","remote_addr":"192.0.2.2","request_method":"GET","request_uri":"/a","path":"/a","status":429,"body_bytes_sent":1,"response_time_ms":1,"http_referer":"","http_user_agent":"ua2","has_cookie":false,"hdr_fp":"fp-bot","extra_headers":{}}
{"timestamp":"2026-12-19 10:02:00.000","remote_addr":"192.0.2.3","request_method":"GET","request_uri":"/a","path":"/a","status":200,"body_bytes_sent":1,"response_time_ms":1,"http_referer":"","http_user_agent":"ua3","has_cookie":true,"hdr_fp":"fp-bot","extra_headers":{}}
JSON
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
fi
exit "$failed"
