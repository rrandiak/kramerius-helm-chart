#!/usr/bin/env bash
# Proves detector state transitions and the detector account's narrow grants
# against the rendered maintenance and detection ConfigMaps.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"
readonly RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/detection-check.XXXXXX")"
readonly SUFFIX="$$"
readonly NETWORK="kramerius-detection-check-$SUFFIX"
readonly CONTAINER="kramerius-detection-check-$SUFFIX"
readonly POSTGRES="kramerius-detection-postgres-$SUFFIX"
readonly WEBHOOK="kramerius-detection-webhook-$SUFFIX"
readonly ADMIN_PASSWORD="ci-admin"
readonly DETECTOR_PASSWORD="ci-detector"
readonly SLO_TARGET="0.9"
readonly BURN_RATE="1"
readonly WEBHOOK_IMAGE="python:3.13.2-alpine"
readonly POSTGRES_IMAGE="postgres:16.16-alpine"
readonly FLEET_PARAMS="--param_fleet_min_ips=300 --param_fleet_max_cookie_pct=1 --param_fleet_max_local_pct=1 --param_fleet_local_countries=CZ,SK --param_fleet_local_languages=cs,sk --param_fleet_min_doc_spread=0.5"
readonly IMAGE="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["observability"]["clickhouse"]["image"]
print(f"docker.io/{image['repository']}:{image['tag']}")
PY
)"

cleanup() {
  "$DOCKER" rm -f "$CONTAINER" "$POSTGRES" "$WEBHOOK" >/dev/null 2>&1 || true
  "$DOCKER" network rm "$NETWORK" >/dev/null 2>&1 || true
  rm -rf "$RUN_DIR"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

mkdir -p "$RUN_DIR/record"
failed=0
expect() {
  local description="$1" expected="$2" actual="$3"
  if [[ "$actual" == "$expected" ]]; then
    echo "ok   $description"
  else
    echo "FAIL $description: expected '$expected', got '$actual'"
    failed=1
  fi
}

render_sources() {
  local output="$1" logs_enabled="$2"
  helm template kramerius "$CHART_ROOT" \
    -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" \
    --set observability.detection.enabled=true \
    --set observability.detection.clickhousePassword="$DETECTOR_PASSWORD" \
    --set observability.otel.krameriusPublic.signals.logs.enabled="$logs_enabled" \
    --set observability.otel.signals.metrics.enabled=false \
    --set observability.otel.collector.spanMetrics.enabled=false \
    >"$output"
}
render_sources "$RUN_DIR/sources-off.yaml" false
if grep -q '^  new-exception.sql:' "$RUN_DIR/sources-off.yaml"; then
  echo "FAIL default logs off omits new-exception.sql: key was rendered"
  exit 1
fi
echo "ok   default logs off omits new-exception.sql"
if grep -q '^  span-fanout.sql:' "$RUN_DIR/sources-off.yaml"; then
  echo "FAIL disabled spanmetrics omits span-fanout.sql: key was rendered"
  exit 1
fi
echo "ok   disabled spanmetrics omits span-fanout.sql"
render_sources "$RUN_DIR/logs-on.yaml" true
if grep -q '^  new-exception.sql:' "$RUN_DIR/logs-on.yaml"; then
  echo "ok   enabled logs render new-exception.sql"
else
  echo "FAIL enabled logs render new-exception.sql: key was absent"
  exit 1
fi
helm template autoban "$CHART_ROOT" \
  -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set gateway.managementClient.enabled=false --set gateway.policyStore.enabled=true \
  --set gateway.autoBan.enabled=true --set gateway.autoBan.password=ci-autoban \
  --set gateway.autoBan.triggers.fleet.enabled=true \
  --set observability.detection.enabled=true --set observability.detection.clickhousePassword="$DETECTOR_PASSWORD" \
  >"$RUN_DIR/autoban-rendered.yaml"
python3 - "$RUN_DIR/autoban-rendered.yaml" "$RUN_DIR" <<'PY'
import sys, yaml
docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
config = next(doc for doc in docs if doc.get("kind") == "ConfigMap" and doc["metadata"]["name"] == "autoban")
for name in ("auto-ban.sql", "auto-ban-fleet.sql"):
    open(f"{sys.argv[2]}/{name}", "w").write(config["data"][name])
PY
helm template kramerius "$CHART_ROOT" \
  -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set observability.detection.enabled=true \
  --set observability.deployEvents.enabled=true \
  --set observability.detection.clickhousePassword="$DETECTOR_PASSWORD" \
  --set observability.detection.processDatabasePassword=ci-process-detector \
  --set observability.detection.detectors.errorBudgetBurn.sloTarget="$SLO_TARGET" \
  --set observability.detection.detectors.errorBudgetBurn.burnRate1h="$BURN_RATE" \
  --set observability.detection.detectors.errorBudgetBurn.burnRate6h="$BURN_RATE" \
  --set observability.detection.detectors.errorBudgetBurn.minRequests=1 \
  --set observability.detection.detectors.clickhouseGrowth.enabled=false \
  --set observability.detection.detectors.clickhouseGrowth.minFreePct=0 \
  --set observability.detection.detectors.clickhouseGrowth.maxTableGiB=100000 \
  --set observability.blackbox.enabled=true \
  --set observability.detection.detectors.blackbox.enabled=true \
  --set observability.detection.detectors.blackbox.sustainedMinutes=1 \
  --set observability.detection.detectors.blackbox.latencyFactor=2 \
  --set observability.detection.detectors.latencyRegression.factor=2 \
  --set observability.detection.detectors.latencyRegression.sustainedBuckets=3 \
  --set observability.detection.detectors.latencyRegression.minRequests=1 \
  --set observability.detection.detectors.spanFanout.weekOverWeekPct=50 \
  --set observability.detection.detectors.spanFanout.minCalls=1 \
  --set observability.detection.detectors.newException.lookbackDays=14 \
  --set observability.detection.detectors.upstreamSkew.shareFactor=1.5 \
  --set observability.detection.detectors.upstreamSkew.queueMs=10 \
  --set observability.detection.detectors.stalledProcess.enabled=true \
  --set observability.detection.detectors.stalledProcess.noProgressMinutes=60 \
  --set-json observability.detection.detectors.stalledProcess.maxRunningMinutes='{"default":5,"slow-import":5,"quick-check":30,"idle-reindex":240}' \
  >"$RUN_DIR/rendered.yaml"
python3 "$CHART_ROOT/ci/manifests.py" extract "$RUN_DIR/rendered.yaml" "$RUN_DIR/config" \
  'clickhouse-maintenance.sh' 'process-db-grants.sh' '*.sql' 'detection-run.sh' 'error-budget-burn.sql' 'clickhouse-growth.sql' 'blackbox.sql' 'stalled-process.sql' 'crawler-verify.sh'
readonly SQL_DIR="$RUN_DIR/config/clickhouse-maintenance"
readonly DETECTORS_DIR="$RUN_DIR/detector-tests"
readonly MARKER_DIR="$RUN_DIR/config/deploy-marker"
mkdir -p "$DETECTORS_DIR"
cp "$RUN_DIR/config/detection/detection-run.sh" "$RUN_DIR/config/detection/crawler-verify.sh" "$DETECTORS_DIR/"
# Every rendered detector, as the CronJob gets them; cases that need only one
# pass a DETECTOR_FILTER to run_runner.
cp "$RUN_DIR"/config/detection/*.sql "$DETECTORS_DIR/"
test -s "$SQL_DIR/clickhouse-maintenance.sh"
test -s "$SQL_DIR/process-db-grants.sh"
test -s "$DETECTORS_DIR/detection-run.sh"
test -s "$DETECTORS_DIR/crawler-verify.sh"
if [[ -s "$DETECTORS_DIR/span-fanout.sql" ]]; then
  echo "ok   enabled spanmetrics pipeline renders span-fanout.sql"
else
  echo "FAIL enabled spanmetrics pipeline renders span-fanout.sql: key was absent"
  exit 1
fi
test -s "$DETECTORS_DIR/stalled-process.sql"
test -s "$MARKER_DIR/deploy-marker.sql"

# Exercise nslookup output parsing without relying on public DNS. These are
# recorded resolver responses: forward-confirmed Googlebot, wrong PTR suffix,
# and a lookup failure that must be stored as unknown.
mkdir -p "$RUN_DIR/dns-bin"
cat >"$RUN_DIR/dns-bin/clickhouse" <<'SH'
#!/bin/sh
want_query=false
for arg in "$@"; do
  if [ "$want_query" = true ]; then
    printf '%s\n' "$arg" >"$DNS_QUERY"
    printf '192.0.2.10\tgooglebot\n192.0.2.11\tgooglebot\n192.0.2.12\tgooglebot\n192.0.2.13\tgooglebot\n2001:db8::1\tgooglebot\n'
    exit 0
  fi
  case "$arg" in
    --query) want_query=true ;;
    --queries-file=*) cp "${arg#*=}" "$DNS_INSERTS"; exit 0 ;;
  esac
done
exit 2
SH
cat >"$RUN_DIR/dns-bin/nslookup" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$DNS_LOOKUPS"
# Keyed by reverse names: BusyBox nslookup answers NXDOMAIN for a bare address with
# -type=PTR, so a raw-IP PTR query must not find anything here either.
if [ "${1:-}" = -type=PTR ]; then
  case "$2" in
    10.2.0.192.in-addr.arpa) cat "$DNS_FIXTURES/googlebot-ptr.txt" ;;
    11.2.0.192.in-addr.arpa) cat "$DNS_FIXTURES/fake-ptr.txt" ;;
    13.2.0.192.in-addr.arpa) cat "$DNS_FIXTURES/nxdomain-ptr.txt"; exit 1 ;;
    *) exit 1 ;;
  esac
else
  case "$1" in
    crawl.googlebot.com) cat "$DNS_FIXTURES/googlebot-forward.txt" ;;
    *) exit 1 ;;
  esac
fi
SH
chmod +x "$RUN_DIR/dns-bin/clickhouse" "$RUN_DIR/dns-bin/nslookup"
DNS_FIXTURES="$CHART_ROOT/ci/fixtures/crawler-dns" DNS_INSERTS="$RUN_DIR/dns-inserts.sql" \
  DNS_QUERY="$RUN_DIR/dns-query.log" DNS_LOOKUPS="$RUN_DIR/dns-lookups.log" \
  CH_HOST=unused MAX_CRAWLER_LOOKUPS=4 PATH="$RUN_DIR/dns-bin:$PATH" \
  sh "$DETECTORS_DIR/crawler-verify.sh" >"$RUN_DIR/dns.log"
expect "DNS pre-step records forward-confirmed Googlebot" yes "$(grep -Fq "'192.0.2.10', 'googlebot', true, 'crawl.googlebot.com'" "$RUN_DIR/dns-inserts.sql" && echo yes || echo no)"
expect "DNS pre-step records wrong PTR as unverified" yes "$(grep -Fq "'192.0.2.11', 'googlebot', false, 'unrelated.example.net'" "$RUN_DIR/dns-inserts.sql" && echo yes || echo no)"
expect "DNS pre-step records timeout as unknown, not fake" yes "$(grep -Fq "'192.0.2.12', 'googlebot', false, ''" "$RUN_DIR/dns-inserts.sql" && echo yes || echo no)"
expect "DNS pre-step treats definitive no-PTR as unverified" yes "$(grep -Fq "'192.0.2.13', 'googlebot', false, 'nxdomain'" "$RUN_DIR/dns-inserts.sql" && echo yes || echo no)"
expect "DNS pre-step asks PTR of the in-addr.arpa name, never of a bare address" yes "$(grep -Fxq -- '-type=PTR 10.2.0.192.in-addr.arpa' "$RUN_DIR/dns-lookups.log" && ! grep -Eq -- '^-type=PTR [0-9]+(\.[0-9]+){3}$' "$RUN_DIR/dns-lookups.log" && echo yes || echo no)"
expect "DNS pre-step reverses IPv6 into nibbles" yes "$(grep -Fxq -- '-type=PTR 1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2.ip6.arpa' "$RUN_DIR/dns-lookups.log" && echo yes || echo no)"
expect "DNS candidate query skips the preceding 24 hours" yes "$(grep -Fq 'INTERVAL 24 HOUR' "$RUN_DIR/dns-query.log" 2>/dev/null && echo yes || echo no)"

"$DOCKER" network create "$NETWORK" >/dev/null
"$DOCKER" run -d --name "$WEBHOOK" --network "$NETWORK" \
  -v "$RUN_DIR/record:/record" \
  -v "$CHART_ROOT/ci/fixtures/detection-webhook.py:/webhook.py:ro" \
  "$WEBHOOK_IMAGE" python /webhook.py >/dev/null
"$DOCKER" run -d --name "$POSTGRES" --network "$NETWORK" \
  -e POSTGRES_DB=process -e POSTGRES_USER=process -e POSTGRES_PASSWORD=ci-process-owner \
  -v "$CHART_ROOT/ci/fixtures/stalled-process.sql:/docker-entrypoint-initdb.d/01-process.sql:ro" \
  -v "$SQL_DIR/process-db-grants.sh:/grants.sh:ro" \
  "$POSTGRES_IMAGE" >/dev/null
cat >"$RUN_DIR/process-manager.xml" <<'XML'
<clickhouse><named_collections><process_manager>
  <host>kramerius-detection-postgres-REPLACE</host><port>5432</port>
  <database>process</database><user>process_detector</user><password>ci-process-detector</password>
</process_manager></named_collections></clickhouse>
XML
sed -i "s/kramerius-detection-postgres-REPLACE/$POSTGRES/" "$RUN_DIR/process-manager.xml"
cat >"$RUN_DIR/named-collection-access.xml" <<'XML'
<clickhouse><users><admin><named_collection_control>1</named_collection_control></admin></users></clickhouse>
XML
for _ in $(seq 60); do
  "$DOCKER" exec "$POSTGRES" psql -h localhost -U process -d process -c 'SELECT 1' >/dev/null 2>&1 && break
  sleep 1
done
"$DOCKER" exec "$POSTGRES" psql -h localhost -U process -d process -v ON_ERROR_STOP=1 -c "CREATE ROLE process_detector LOGIN PASSWORD 'ci-process-detector'" >/dev/null
"$DOCKER" exec -e PGHOST=localhost -e PGPORT=5432 -e PGDATABASE=process \
  -e PGUSER=process -e PGPASSWORD=ci-process-owner -e PROCESS_DB_OWNER=process \
  "$POSTGRES" /bin/sh /grants.sh >/dev/null
"$DOCKER" run -d --name "$CONTAINER" --network "$NETWORK" \
  -e CLICKHOUSE_USER=admin -e CLICKHOUSE_PASSWORD="$ADMIN_PASSWORD" \
  -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
  -v "$SQL_DIR:/sql:ro" -v "$DETECTORS_DIR:/detectors:ro" \
  -v "$RUN_DIR/process-manager.xml:/etc/clickhouse-server/config.d/process-manager.xml:ro" \
  -v "$RUN_DIR/named-collection-access.xml:/etc/clickhouse-server/users.d/named-collection-access.xml:ro" \
  "$IMAGE" >/dev/null

as_admin() {
  "$DOCKER" exec -i "$CONTAINER" clickhouse client --user admin --password "$ADMIN_PASSWORD" "$@"
}
as_detector() {
  "$DOCKER" exec -i "$CONTAINER" clickhouse client --user detector --password "$DETECTOR_PASSWORD" "$@"
}
run_maintenance() {
  "$DOCKER" exec -e CH_HOST=localhost -e CLICKHOUSE_USER=admin \
    -e CLICKHOUSE_PASSWORD="$ADMIN_PASSWORD" -e TABLE_WAIT_SECONDS=1 \
    -e WAIT_FOR_TABLES= -e RETENTION_ACCESS_LOGS=90 -e RETENTION_TRACES=14 \
    -e RETENTION_LOGS=30 -e RETENTION_METRICS=400 -e RETENTION_BLACKBOX=90 \
    -e DETECTOR_PASSWORD="$DETECTOR_PASSWORD" \
    "$CONTAINER" sh /sql/clickhouse-maintenance.sh
}
run_runner() {
  local webhook="$1" filter="${2:-}"
  "$DOCKER" exec -u 101:101 \
    -e CH_HOST=localhost -e CLICKHOUSE_USER=detector \
    -e CLICKHOUSE_PASSWORD="$DETECTOR_PASSWORD" -e WEBHOOK_URL="$webhook" \
    -e DETECTOR_FILTER="$filter" \
    -e DETECTOR_PARAMS="--param_slo_target=$SLO_TARGET --param_burn_rate_1h=$BURN_RATE --param_burn_rate_6h=$BURN_RATE --param_min_requests=1 --param_factor=2 --param_sustained_buckets=3 --param_week_over_week_pct=50 --param_min_calls=1 --param_lookback_days=14 --param_share_factor=1.5 --param_queue_ms=10 --param_sustained_minutes=1 --param_latency_factor=2 --param_no_progress_minutes=60 --param_max_running_minutes={\"default\":5,\"slow-import\":5,\"quick-check\":30,\"idle-reindex\":240} --param_min_ips=200 --param_min_asns=3 --param_max_cookie_pct=1 --param_max_endpoints=6 --param_max_browsing_pct=20 --param_browse_min_endpoints=4 --param_forged_ua_min_requests=20 --param_fake_crawler_min_requests=1 $FLEET_PARAMS" \
    "$CONTAINER" sh /detectors/detection-run.sh
}
call_count() {
  if [[ -f "$RUN_DIR/record/calls" ]]; then
    wc -l <"$RUN_DIR/record/calls"
  else
    echo 0
  fi
}
for _ in $(seq 60); do
  as_admin --query "SELECT 1" >/dev/null 2>&1 && break
  sleep 1
done
as_admin --query "SELECT 1" >/dev/null
as_admin --multiquery <"$CHART_ROOT/ci/fixtures/clickhouse-pre-1.4.0.sql"
maintenance_rc=0
run_maintenance >"$RUN_DIR/maintenance.log" 2>&1 || maintenance_rc=$?
expect "maintenance creates schema and detector user" 0 "$maintenance_rc"
if [[ "$maintenance_rc" -ne 0 ]]; then
  tail -40 "$RUN_DIR/maintenance.log" >&2
  exit 1
fi
as_admin --query "$(cat "$MARKER_DIR/deploy-marker.sql")"
expect "deploy marker records the rendered release revision" 1 "$(as_admin --query "SELECT count() FROM default.deploy_events WHERE revision=1 AND release='kramerius'")"
expect "v_deploys exposes the recorded revision" 1 "$(as_admin --query "SELECT count() FROM default.v_deploys WHERE revision=1 AND release='kramerius'")"
expect "deploy marker records component images" 1 "$(as_admin --query "SELECT count() FROM default.deploy_events WHERE mapContains(images, 'kramerius-public')")"
expect "deploy marker stores a SHA-256 values hash" 1 "$(as_admin --query "SELECT count() FROM default.deploy_events WHERE length(values_hash)=64")"
as_admin --query "CREATE NAMED COLLECTION unrelated AS host='postgres', port=5432, database='process', user='process_detector', password='ci-process-detector'"
expect "detector cannot access an unrelated named collection" denied \
  "$(as_detector --query "SELECT * FROM postgresql(unrelated, table='pcp_process') LIMIT 1" >/dev/null 2>&1 && echo allowed || echo denied)"
expect "process detector role cannot write the process database" denied \
  "$("$DOCKER" exec -e PGPASSWORD=ci-process-detector "$POSTGRES" psql -h localhost -U process_detector -d process -c "DELETE FROM pcp_process" >/dev/null 2>&1 && echo allowed || echo denied)"

as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, endpoint, status, body_bytes_sent, response_time_ms, http_referer, http_user_agent) VALUES (now64(3), '192.0.2.1', 'GET', '/', '/', '/healthy', 200, 1, 1, '', 'ci')"
run_runner "http://$WEBHOOK:8080/webhook" >"$RUN_DIR/healthy.log"
expect "healthy data has no firing detections" 0 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='error-budget-burn' AND state='firing'")"
expect "healthy data sends no webhook" 0 "$(call_count)"

# The detector must select only the client whose post-429 rate stayed high.
# Events live in three complete, aligned one-minute windows so the test does not
# depend on the wall-clock phase at which ClickHouse starts.
trigger_sql="$RUN_DIR/auto-ban.sql"
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, actor, rl_client, request_method, request_uri, path, endpoint, status, body_bytes_sent, response_time_ms, http_referer, http_user_agent) SELECT toStartOfInterval(now(), INTERVAL 1 MINUTE) - toIntervalMinute(3 - intDiv(number, 12)) + toIntervalSecond(if(modulo(number,12)<4, 5+modulo(number,12)*4, 22+(modulo(number,12)-4)*4)), '198.51.100.40', '', '198.51.100.40', 'GET', '/', '/', '/auto-ban-bad', if(modulo(number,12)<4,200,429), 1, 1, '', 'ci' FROM numbers(36) UNION ALL SELECT toStartOfInterval(now(), INTERVAL 1 MINUTE) - toIntervalMinute(3 - intDiv(number, 22)) + toIntervalSecond(if(modulo(number,22)<20,5+modulo(number,22),30+modulo(number,22)-20)), '198.51.100.41', '', '198.51.100.41', 'GET', '/', '/', '/auto-ban-backs-off', if(modulo(number,22)<20,200,429), 1, 1, '', 'ci' FROM numbers(66)"
trigger_candidates="$(as_detector --param_window_minutes=1 --param_sustained_windows=3 --param_min_429=2 --param_backoff_ratio=0.8 --param_query="$(printf %s trigger-test | od -An -tx1 | tr -d " \n")" --query "$(cat "$trigger_sql")" --format=JSONEachRow)"
expect "auto-ban trigger returns only the client that failed to back off" yes "$(printf '%s\n' "$trigger_candidates" | python3 -c 'import json,sys; rows=[json.loads(line) for line in sys.stdin if line.strip()]; print("yes" if len(rows)==1 and rows[0]["target"]=="198.51.100.40/32" else "no")')"

as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, endpoint, status, body_bytes_sent, response_time_ms, http_referer, http_user_agent) SELECT now64(3), concat('192.0.2.', toString(number+2)), 'GET', '/', '/', '/burning', 503, 1, 1, '', 'ci' FROM numbers(5)"
run_runner "http://$WEBHOOK:8080/webhook" >"$RUN_DIR/fire1.log"
first_seen="$(as_admin --query "SELECT toString(first_seen) FROM default.detections FINAL WHERE detector='error-budget-burn' AND entity='/burning' AND state='firing'")"
run_runner "http://$WEBHOOK:8080/webhook" >"$RUN_DIR/fire2.log"
run_runner "http://$WEBHOOK:8080/webhook" >"$RUN_DIR/fire3.log"
expect "burning requests send one FIRING notification across three runs" 1 "$(call_count)"
expect "repeated firing keeps first_seen unchanged" "$first_seen" "$(as_admin --query "SELECT toString(first_seen) FROM default.detections FINAL WHERE detector='error-budget-burn' AND entity='/burning' AND state='firing'")"
if grep -q 'burn_rate_1h:Float64' "$RUN_DIR/record/calls"; then
  echo "ok   notification text carries the detector SQL"
else
  echo "FAIL notification text carries the detector SQL"
  failed=1
fi

as_admin --query "ALTER TABLE default.nginx_access_logs DELETE WHERE endpoint = '/burning'" >/dev/null
for _ in $(seq 30); do
  [[ "$(as_admin --query "SELECT count() FROM default.nginx_access_logs WHERE endpoint='/burning'")" == 0 ]] && break
  sleep 1
done
run_runner "http://$WEBHOOK:8080/webhook" >"$RUN_DIR/resolve.log"
expect "clearing the fault sends one RESOLVED notification" 2 "$(call_count)"
expect "cleared detector state is ok" ok "$(as_admin --query "SELECT state FROM default.detections FINAL WHERE detector='error-budget-burn' AND entity='/burning'")"

as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, endpoint, status, body_bytes_sent, response_time_ms, http_referer, http_user_agent) SELECT now64(3), concat('192.0.2.', toString(number+20)), 'GET', '/', '/', '/dry-run', 503, 1, 1, '', 'ci' FROM numbers(5)"
run_runner "" >"$RUN_DIR/dry-run.log"
if grep -q 'dry-run: FIRING error-budget-burn /dry-run' "$RUN_DIR/dry-run.log"; then
  echo "ok   empty webhook prints dry-run transition"
else
  echo "FAIL empty webhook prints dry-run transition"
  failed=1
fi
expect "dry run makes no webhook call" 2 "$(call_count)"

# A single bad status sample must not trip the persistence detector.
as_admin --query "INSERT INTO default.blackbox_measurements VALUES (now64(3), 'dk', 'T1', 1, 'MOŽNÝ PROBLÉM')"
run_runner "" >"$RUN_DIR/blackbox-single.log"
expect "single blackbox problem sample does not fire" 0 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='blackbox' AND state='firing'")"
as_admin --query "ALTER TABLE default.blackbox_measurements DELETE WHERE source='dk'" >/dev/null
for _ in $(seq 30); do
  [[ "$(as_admin --query "SELECT count() FROM default.blackbox_measurements WHERE source='dk'")" == 0 ]] && break
  sleep 1
done
as_admin --query "INSERT INTO default.blackbox_measurements VALUES (now64(3) - INTERVAL 120 SECOND, 'dk', 'T1', 1, 'MOŽNÝ PROBLÉM'), (now64(3) - INTERVAL 30 SECOND, 'dk', 'T1', 1, 'MOŽNÝ PROBLÉM')"
run_runner "" >"$RUN_DIR/blackbox-sustained.log"
expect "sustained blackbox problem fires" 1 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='blackbox' AND entity='status:dk' AND state='firing'")"
"$DOCKER" exec "$POSTGRES" psql -h localhost -U process -d process -v ON_ERROR_STOP=1 -c "INSERT INTO pcp_profile VALUES ('slow-profile', 'slow-import'), ('fine-profile', 'quick-check'), ('idle-profile', 'idle-reindex')" >/dev/null
"$DOCKER" exec "$POSTGRES" psql -h localhost -U process -d process -v ON_ERROR_STOP=1 -c "INSERT INTO pcp_process VALUES ('stuck-1', 6, now() - interval '20 minutes', now() - interval '21 minutes', 'slow-profile'), ('fine-1', 6, now() - interval '2 minutes', now() - interval '3 minutes', 'fine-profile'), ('queued-1', 5, NULL, now() - interval '90 minutes', 'idle-profile')" >/dev/null
run_runner "" >"$RUN_DIR/stalled-process.log"
expect "stalled process detector finds only the over-budget process and idle queue" 2 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='stalled-process' AND state='firing'")"
expect "stalled process detector includes the stuck process" 1 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='stalled-process' AND entity='running:stuck-1' AND state='firing'")"
expect "stalled process detector excludes the fine process" 0 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='stalled-process' AND entity='running:fine-1' AND state='firing'")"
expect "stalled process detector finds queued idle work" 1 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='stalled-process' AND entity='queue:idle-reindex' AND state='firing'")"

expect "detector cannot insert into nginx_access_logs" denied \
  "$(as_detector --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, status, body_bytes_sent, response_time_ms, http_referer, http_user_agent) VALUES (now(), '', '', '', '', 200, 0, 0, '', '')" >/dev/null 2>&1 && echo allowed || echo denied)"
expect "detector cannot drop a table" denied \
  "$(as_detector --query "DROP TABLE default.nginx_access_logs" >/dev/null 2>&1 && echo allowed || echo denied)"

# Each new detector is evaluated in isolation. Values at the strict threshold
# are seeded alongside the positive entity to prove equality remains healthy.
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, endpoint, status, body_bytes_sent, response_time_ms, upstream_response_time_ms, upstream_addr, http_referer, http_user_agent) SELECT toDateTime64(toStartOfFiveMinute(now()) - toIntervalWeek(toUInt32(intDiv(number,6)+1)) - toIntervalMinute(toUInt32((modulo(intDiv(number,2),3)+1)*5)),3), '192.0.2.9', 'GET', '/', '/', if(modulo(number,2)=0,'/latency-fire','/latency-boundary'), 200, 1, 10, 0, '', '', 'ci' FROM numbers(18)"
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, endpoint, status, body_bytes_sent, response_time_ms, upstream_response_time_ms, upstream_addr, http_referer, http_user_agent) SELECT toDateTime64(toStartOfFiveMinute(now()) - toIntervalMinute(toUInt32((modulo(intDiv(number,2),3)+1)*5)),3), '192.0.2.10', 'GET', '/', '/', if(modulo(number,2)=0,'/latency-fire','/latency-boundary'), 200, 1, if(modulo(number,2)=0,21,20), 0, '', '', 'ci' FROM numbers(6)"
run_runner "" latency-regression >"$RUN_DIR/latency.log"
expect "latency regression fires only above baseline for sustained buckets" 1 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='latency-regression' AND state='firing'")"
expect "latency regression identifies endpoint" /latency-fire "$(as_admin --query "SELECT entity FROM default.detections FINAL WHERE detector='latency-regression' AND state='firing'")"

as_admin --query "INSERT INTO default.otel_metrics_sum VALUES \
('public','traces.span.metrics.calls',{'span.name':'GET /fanout-fire','span.kind':'SPAN_KIND_SERVER','http.route':'/fanout-fire','http.request.method':'GET','http.response.status_code':'200','status.code':'STATUS_CODE_UNSET'},now64(9)-INTERVAL 1 MINUTE,100), \
('public','traces.span.metrics.calls',{'span.name':'GET /fanout-fire','span.kind':'SPAN_KIND_SERVER','http.route':'/fanout-fire','http.request.method':'GET','http.response.status_code':'200','status.code':'STATUS_CODE_UNSET'},now64(9)-INTERVAL 7 DAY-INTERVAL 1 MINUTE,100), \
('storage','traces.span.metrics.calls',{'span.name':'read','span.kind':'SPAN_KIND_INTERNAL','http.route':'/fanout-fire','http.request.method':'GET','http.response.status_code':'200','status.code':'STATUS_CODE_UNSET'},now64(9)-INTERVAL 1 MINUTE,200), \
('storage','traces.span.metrics.calls',{'span.name':'read','span.kind':'SPAN_KIND_INTERNAL','http.route':'/fanout-fire','http.request.method':'GET','http.response.status_code':'200','status.code':'STATUS_CODE_UNSET'},now64(9)-INTERVAL 7 DAY-INTERVAL 1 MINUTE,100), \
('public','traces.span.metrics.calls',{'span.name':'GET /fanout-boundary','span.kind':'SPAN_KIND_SERVER','http.route':'/fanout-boundary','http.request.method':'GET','http.response.status_code':'200','status.code':'STATUS_CODE_UNSET'},now64(9)-INTERVAL 1 MINUTE,100), \
('public','traces.span.metrics.calls',{'span.name':'GET /fanout-boundary','span.kind':'SPAN_KIND_SERVER','http.route':'/fanout-boundary','http.request.method':'GET','http.response.status_code':'200','status.code':'STATUS_CODE_UNSET'},now64(9)-INTERVAL 7 DAY-INTERVAL 1 MINUTE,100), \
('storage','traces.span.metrics.calls',{'span.name':'read','span.kind':'SPAN_KIND_INTERNAL','http.route':'/fanout-boundary','http.request.method':'GET','http.response.status_code':'200','status.code':'STATUS_CODE_UNSET'},now64(9)-INTERVAL 1 MINUTE,150), \
('storage','traces.span.metrics.calls',{'span.name':'read','span.kind':'SPAN_KIND_INTERNAL','http.route':'/fanout-boundary','http.request.method':'GET','http.response.status_code':'200','status.code':'STATUS_CODE_UNSET'},now64(9)-INTERVAL 7 DAY-INTERVAL 1 MINUTE,100)"
expect "fanout fixtures include SERVER and INTERNAL span dimensions" 8 "$(as_admin --query "SELECT count() FROM default.otel_metrics_sum WHERE MetricName='traces.span.metrics.calls' AND Attributes['span.kind'] IN ('SPAN_KIND_SERVER','SPAN_KIND_INTERNAL') AND Attributes['http.route'] IN ('/fanout-fire','/fanout-boundary')")"
expect "fanout current/baseline route calls are 100/100" 100/100 "$(as_admin --query "SELECT concat(toString(sumIf(Value,TimeUnix>=now()-INTERVAL 24 HOUR AND Attributes['span.kind']='SPAN_KIND_SERVER')),'/',toString(sumIf(Value,TimeUnix>=now()-INTERVAL 8 DAY AND TimeUnix<now()-INTERVAL 7 DAY AND Attributes['span.kind']='SPAN_KIND_SERVER'))) FROM default.otel_metrics_sum WHERE Attributes['http.route']='/fanout-fire'")"
run_runner "" span-fanout >"$RUN_DIR/span-fanout.log"
expect "span fanout fires above the week-over-week threshold only" 1 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='span-fanout' AND state='firing'")"
expect "span fanout identifies route and span" storage:read:/fanout-fire "$(as_admin --query "SELECT entity FROM default.detections FINAL WHERE detector='span-fanout' AND state='firing'")"

as_admin --query "INSERT INTO default.otel_logs VALUES (now64(9),'',17,'svc','logger','fresh exception',{'exception.type':'FreshError'}),(now64(9)-INTERVAL 1 DAY,'',17,'svc','logger','old exception',{'exception.type':'KnownError'})"
run_runner "" new-exception >"$RUN_DIR/new-exception.log"
expect "new exception fires only for a type absent from the lookback" 1 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='new-exception' AND state='firing'")"
expect "new exception identifies signature" svc:logger:FreshError "$(as_admin --query "SELECT entity FROM default.detections FINAL WHERE detector='new-exception' AND state='firing'")"

as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, endpoint, status, body_bytes_sent, response_time_ms, upstream_response_time_ms, upstream_addr, http_referer, http_user_agent) SELECT now64(3), concat('192.0.2.', toString(number+1)), 'GET', '/', '/', '/upstream', 200, 1, if(number < 80, 120, 110), if(number < 80, 100, 100), if(number < 80, 'pod-a:8080', 'pod-b:8080'), '', 'ci' FROM numbers(100)"
run_runner "" upstream-skew >"$RUN_DIR/upstream-skew.log"
expect "upstream skew finds overloaded pod and queue gap" 2 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='upstream-skew' AND state='firing'")"
expect "upstream skew reports pod and queue entities" 2 "$(as_admin --query "SELECT countIf(entity IN ('pod:pod-a:8080','queue:pod-a:8080')) FROM default.detections FINAL WHERE detector='upstream-skew' AND state='firing'")"

# Large downloads on slow connections: gateway time far above upstream time
# because the body takes seconds to send, not because requests queue.
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, request_method, request_uri, path, endpoint, status, body_bytes_sent, response_time_ms, upstream_response_time_ms, upstream_addr, http_referer, http_user_agent) SELECT now64(3), concat('198.51.100.', toString(number+1)), 'GET', '/', '/', '/image', 200, 5000000, 8000, 100, 'pod-b:8080', '', 'ci' FROM numbers(100)"
run_runner "" upstream-skew >"$RUN_DIR/upstream-skew-large.log"
expect "upstream skew ignores the send time of large responses" 0 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='upstream-skew' AND state='firing' AND entity='queue:pod-b:8080'")"

# One high-diversity header cohort, plus ordinary browser fingerprints with
# cookies and broad endpoint coverage.
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, organization, endpoint, hdr_fp, has_cookie, http_user_agent, header_names) SELECT now64(3), concat('198.51.', toString(intDiv(number,256)), '.', toString(modulo(number,256))), concat('ASN-', toString(modulo(number,40))), arrayElement(['/search','/items','/image'], modulo(number,3)+1), 'fleet-fp', false, 'crawler/1.0', 'accept,accept-encoding,accept-language' FROM numbers(300)"
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, organization, endpoint, hdr_fp, has_cookie, http_user_agent, header_names) SELECT now64(3), concat('203.0.113.', toString(number+1)), 'Browser ISP', concat('/endpoint-', toString(number)), concat('browser-', toString(number)), true, 'Mozilla/5.0 Chrome/136.0.0.0 Safari/537.36', 'accept,accept-encoding,accept-language,sec-fetch-site' FROM numbers(30)"
# A cohort the old rule matched: 300 IPs, 40 ASNs, no cookies, 2 endpoints. Each of its
# IPs also loads 5 other endpoints under a second fingerprint, as a browser on the client
# does; neither fingerprint may fire.
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, organization, endpoint, hdr_fp, has_cookie, http_user_agent, http_sec_ch_ua, http_sec_fetch_site, header_names) SELECT now64(3), concat('100.64.', toString(intDiv(number,2) DIV 256), '.', toString(intDiv(number,2) % 256)), concat('ASN-', toString(modulo(intDiv(number,2),40))), arrayElement(['/user','/search'], modulo(number,2)+1), 'visitor-xhr-fp', false, 'Mozilla/5.0 Chrome/158.0.0.0 Safari/537.36', 'Chromium;v=158', 'same-site', 'sec-ch-ua,sec-fetch-site,accept,client,origin,referer' FROM numbers(600)"
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, organization, endpoint, hdr_fp, has_cookie, http_user_agent, http_sec_ch_ua, http_sec_fetch_site, header_names) SELECT now64(3), concat('100.64.', toString(intDiv(number,5) DIV 256), '.', toString(intDiv(number,5) % 256)), concat('ASN-', toString(modulo(intDiv(number,5),40))), concat('/view-', toString(modulo(number,5))), 'visitor-image-fp', false, 'Mozilla/5.0 Chrome/158.0.0.0 Safari/537.36', 'Chromium;v=158', 'same-site', 'sec-ch-ua,sec-fetch-site,accept,referer' FROM numbers(1500)"
run_runner "" header-cohort >"$RUN_DIR/header-cohort.log"
expect "header cohort finds the 300-IP 40-ASN fingerprint" 1 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='header-cohort' AND state='firing'")"
expect "cookie-bearing browser fingerprints do not fire" fleet-fp "$(as_admin --query "SELECT entity FROM default.detections FINAL WHERE detector='header-cohort' AND state='firing'")"

as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, endpoint, hdr_fp, http_user_agent, http_sec_ch_ua, http_sec_fetch_site, header_names) SELECT now64(3), '192.0.2.21', '/search', 'forged-positive', 'Mozilla/5.0 Chrome/120.0.0.0 Safari/537.36', '', '', 'accept,accept-language' FROM numbers(20)"
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, endpoint, hdr_fp, http_user_agent, http_sec_ch_ua, http_sec_fetch_site, header_names) SELECT now64(3), '192.0.2.22', '/search', 'forged-negative', 'Mozilla/5.0 Chrome/120.0.0.0 Safari/537.36', 'Chromium;v=120', 'same-origin', 'accept,sec-ch-ua,sec-fetch-site' FROM numbers(30)"
# A verified Googlebot sends the same Chrome UA without client hints; it must not fire.
as_admin --query "INSERT INTO default.crawler_verifications VALUES ('203.0.113.7','googlebot',true,'crawl-203-0-113-7.googlebot.com',now64(3))"
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, endpoint, hdr_fp, http_user_agent, http_sec_ch_ua, http_sec_fetch_site, header_names) SELECT now64(3), '203.0.113.7', '/search', 'forged-verified-crawler', 'Mozilla/5.0 (compatible; Googlebot/2.1) Chrome/120.0.0.0 Safari/537.36', '', '', 'accept,accept-encoding' FROM numbers(30)"
run_runner "" forged-ua >"$RUN_DIR/forged-ua.log"
expect "forged Chrome fingerprint without client hints fires" 1 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='forged-ua' AND state='firing'")"
expect "genuine Chromium headers stay below detector output" forged-positive "$(as_admin --query "SELECT entity FROM default.detections FINAL WHERE detector='forged-ua' AND state='firing'")"

# Foreign fleets: 400 addresses, one request each, every one on its own document. Only the
# fingerprint with no local presence fires; one local trait, a shared link, a declared or a
# DNS-verified crawler keeps the others out. 203.0.113.7 is verified above.
insert_fleet() {
  local fp="$1" octet="$2" country="$3" language="$4" path="$5" ua_class="$6" addr="${7:-}"
  as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, country_code, http_accept_language, path, endpoint, hdr_fp, has_cookie, ua_class, http_user_agent) SELECT now64(3), ${addr:-concat('172.$octet.', toString(intDiv(number,256)), '.', toString(number % 256))}, $country, $language, $path, '/items', '$fp', false, '$ua_class', 'Mozilla/5.0 (X11; Linux x86_64) Chrome/159.0.0.0 Safari/537.36' FROM numbers(400)"
}
readonly OWN_DOC="concat('/search/api/client/v7.0/items/uuid:', toString(generateUUIDv4()), '/image/thumb')"
insert_fleet fleet-foreign 20 "'US'" "'en-US,en;q=0.9'" "$OWN_DOC" browser
insert_fleet fleet-local-ips 21 "if(number < 10, 'CZ', 'US')" "'en-US,en;q=0.9'" "$OWN_DOC" browser
insert_fleet fleet-local-language 22 "'US'" "if(number < 20, 'en-US,en;q=0.9,cs;q=0.8', 'en-US')" "$OWN_DOC" browser
insert_fleet fleet-shared-link 23 "'US'" "'en-US'" "'/search/api/client/v7.0/items/uuid:00000000-0000-0000-0000-000000000001/image'" browser
insert_fleet fleet-declared-crawler 24 "'US'" "'en-US'" "$OWN_DOC" search-bot
insert_fleet fleet-verified-crawler 25 "'US'" "'en-US'" "$OWN_DOC" browser "if(number = 0, '203.0.113.7', concat('172.25.', toString(intDiv(number,256)), '.', toString(number % 256)))"
run_runner "" foreign-fleet >"$RUN_DIR/foreign-fleet.log"
expect "foreign fleet fires only for the fingerprint without local presence" fleet-foreign "$(as_admin --query "SELECT arrayStringConcat(groupArray(entity), ',') FROM default.detections FINAL WHERE detector='foreign-fleet' AND state='firing'")"
fleet_candidates="$(as_detector $FLEET_PARAMS --param_query="$(printf %s fleet-test | od -An -tx1 | tr -d " \n")" --query "$(cat "$RUN_DIR/auto-ban-fleet.sql")" --format=JSONEachRow)"
expect "fleet trigger bans that fingerprint only" "fleet-foreign fp ban foreign-fleet" "$(printf '%s\n' "$fleet_candidates" | python3 -c 'import json,sys; rows=[json.loads(line) for line in sys.stdin if line.strip()]; print(" | ".join(" ".join((r["target"], r["target_type"], r["kind"], r["detector"])) for r in rows))')"

as_admin --query "INSERT INTO default.crawler_verifications VALUES ('203.0.113.1','googlebot',true,'crawl.googlebot.com',now64(3)), ('198.51.100.2','googlebot',false,'spoof.example.net',now64(3)), ('192.0.2.3','bingbot',false,'',now64(3))"
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp, remote_addr, endpoint, ua_class, http_user_agent) VALUES (now64(3),'203.0.113.1','/search','search-bot','Googlebot/2.1'), (now64(3),'198.51.100.2','/search','search-bot','Googlebot/2.1'), (now64(3),'192.0.2.3','/search','search-bot','Bingbot/2.0')"
run_runner "" fake-crawler >"$RUN_DIR/fake-crawler.log"
expect "unverified PTR fires while verified and unknown claims do not" 1 "$(as_admin --query "SELECT count() FROM default.detections FINAL WHERE detector='fake-crawler' AND state='firing'")"
expect "fake crawler is grouped by remote network" 198.51.100.0/24 "$(as_admin --query "SELECT entity FROM default.detections FINAL WHERE detector='fake-crawler' AND state='firing'")"

exit "$failed"
