#!/usr/bin/env bash
# Runs the rendered auto-ban CronJob payload against disposable real services.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"
readonly SUFFIX="$$"
readonly NETWORK="autoban-$SUFFIX"
readonly CH="autoban-ch-$SUFFIX"
readonly PG="autoban-pg-$SUFFIX"
readonly REDIS="autoban-redis-$SUFFIX"
readonly BACKEND="autoban-backend-$SUFFIX"
readonly GATEWAY="autoban-gateway-$SUFFIX"
readonly POLICY_IMAGE="gateway-policy-autoban-ci:$SUFFIX"
readonly WORK="${RENDER_DIR:-$CHART_ROOT/.run/render}/autoban-$SUFFIX"
readonly PORT="${AUTOBAN_GATEWAY_PORT:-18084}"
readonly POSTGRES_IMAGE="postgres:16.16-alpine"
readonly REDIS_IMAGE="redis:7.4.2-alpine"
readonly OPENRESTY_IMAGE="openresty/openresty:1.27.1.2-13-alpine"
readonly BUSYBOX_IMAGE="busybox:1.36.1"
readonly ADMIN_PASSWORD="ci-admin"
readonly DETECTOR_PASSWORD="ci-detector"
readonly AUTOBAN_PASSWORD="ci-autoban"
readonly BAD_IP="8.8.8.8"
readonly BACKOFF_IP="1.1.1.1"
readonly FUSE_IP="9.9.9.9"
failed=0

cleanup() {
  "$DOCKER" rm -f "$GATEWAY" "$BACKEND" "$REDIS" "$PG" "$CH" >/dev/null 2>&1 || true
  "$DOCKER" network rm "$NETWORK" >/dev/null 2>&1 || true
  "$DOCKER" image rm "$POLICY_IMAGE" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

expect() {
  local description="$1" expected="$2" actual="$3"
  if [[ "$actual" == "$expected" ]]; then echo "ok   $description"; else
    echo "FAIL $description: expected '$expected', got '$actual'"; failed=1
  fi
}

mkdir -p "$WORK"
"$DOCKER" build --platform linux/amd64 -f "$CHART_ROOT/files/gateway/policy/Containerfile" \
  -t "$POLICY_IMAGE" "$CHART_ROOT/files/gateway/policy" >/dev/null

# Extract the exact environment and mounted files from the CronJob/ConfigMaps.
helm template autoban "$CHART_ROOT" -f "$CHART_ROOT/values.minimal.yaml" \
  -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set networking.enabled=false \
  --set gateway.managementClient.enabled=false --set gateway.policyStore.enabled=true \
  --set gateway.autoBan.enabled=true --set gateway.autoBan.password="$AUTOBAN_PASSWORD" \
  --set gateway.autoBan.mode=dryrun --set gateway.autoBan.maxDecisionsPerRun=20 \
  --set gateway.autoBan.trigger.min429=2 --set gateway.autoBan.trigger.backoffRatio=0.8 \
  --set gateway.autoBan.trigger.windowMinutes=1 --set gateway.autoBan.trigger.sustainedWindows=3 \
  --set gateway.autoBan.triggers.fleet.enabled=true \
  --set observability.enabled=true --set observability.detection.enabled=true \
  --set observability.detection.clickhousePassword="$DETECTOR_PASSWORD" \
  --set gateway.image.policy.repository="${POLICY_IMAGE%:*}" --set gateway.image.policy.tag="$SUFFIX" \
  --set 'gateway.trustedProxyCidrs={0.0.0.0/0}' >"$WORK/manifest.yaml"

python3 - "$WORK/manifest.yaml" "$WORK" <<'PY'
import base64, pathlib, sys, yaml
manifest, root = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
docs = [doc for doc in yaml.safe_load_all(manifest.read_text()) if doc]
secrets = {}
for doc in docs:
    if doc.get("kind") != "Secret":
        continue
    values = dict(doc.get("stringData") or {})
    values.update({key: base64.b64decode(value).decode() for key, value in (doc.get("data") or {}).items()})
    secrets[doc["metadata"]["name"]] = values
cron = next(doc for doc in docs if doc.get("kind") == "CronJob" and doc["metadata"]["name"] == "autoban")
container = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
env = {}
for item in container.get("env", []):
    if "value" in item:
        env[item["name"]] = str(item["value"])
    else:
        ref = item["valueFrom"]["secretKeyRef"]
        env[item["name"]] = secrets[ref["name"]].get(ref["key"], "")
(root / "cron.env").write_text("".join(f"{key}={value}\n" for key, value in env.items()))
configs = {doc["metadata"]["name"]: doc.get("data") or {} for doc in docs if doc.get("kind") == "ConfigMap"}
for name, filename in (("autoban", "autoban"), ("clickhouse-maintenance", "sql")):
    data = configs[name]
    dest = root / filename
    dest.mkdir(parents=True, exist_ok=True)
    for key, value in data.items():
        (dest / key).write_text(value)
PY

python3 "$CHART_ROOT/ci/manifests.py" extract "$WORK/manifest.yaml" "$WORK/rendered" \
  nginx.conf '*.lua' 429.body 429.titles
mkdir -p "$WORK/lua" "$WORK/errors" "$WORK/www"
cp "$WORK/rendered/gateway-openresty-lua"/*.lua "$WORK/lua/"
cp "$WORK/rendered/gateway-openresty-errors"/* "$WORK/errors/"
printf 'autoban backend\n' >"$WORK/www/index.html"
test -s "$WORK/autoban/autoban-run.py"
test -s "$WORK/autoban/auto-ban.sql"
test -s "$WORK/autoban/auto-ban-fleet.sql"
test -s "$WORK/sql/clickhouse-maintenance.sh"
test -s "$WORK/sql/init.sql"
test -s "$WORK/sql/detector-access.sql"

"$DOCKER" network create "$NETWORK" >/dev/null
"$DOCKER" run -d --name "$PG" --network "$NETWORK" --network-alias gateway-db-rw \
  -e POSTGRES_DB=gateway -e POSTGRES_USER=gateway -e POSTGRES_PASSWORD=ci "$POSTGRES_IMAGE" >/dev/null
"$DOCKER" run -d --name "$REDIS" --network "$NETWORK" \
  --network-alias gateway-redis.kramerius.svc.cluster.local "$REDIS_IMAGE" >/dev/null
"$DOCKER" run -d --name "$BACKEND" --network "$NETWORK" \
  --network-alias kramerius-public.kramerius.svc.cluster.local \
  --network-alias kramerius-curator.kramerius.svc.cluster.local \
  -v "$WORK/www:/www:ro" "$BUSYBOX_IMAGE" httpd -f -p 8080 -h /www >/dev/null
"$DOCKER" run -d --name "$CH" --network "$NETWORK" --network-alias clickhouse \
  -e CLICKHOUSE_USER=admin -e CLICKHOUSE_PASSWORD="$ADMIN_PASSWORD" \
  -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 -v "$WORK/sql:/sql:ro" \
  "$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["observability"]["clickhouse"]["image"]
print(f"docker.io/{image['repository']}:{image['tag']}")
PY
)" >/dev/null

for _ in $(seq 1 90); do
  "$DOCKER" exec "$PG" pg_isready -U gateway -d gateway >/dev/null 2>&1 && break
  sleep 1
done
"$DOCKER" exec "$PG" pg_isready -U gateway -d gateway >/dev/null
for _ in $(seq 1 90); do
  "$DOCKER" exec "$CH" clickhouse client --user admin --password "$ADMIN_PASSWORD" --query 'SELECT 1' >/dev/null 2>&1 && break
  sleep 1
done
"$DOCKER" exec "$CH" clickhouse client --user admin --password "$ADMIN_PASSWORD" --query 'SELECT 1' >/dev/null

"$DOCKER" run --rm --network "$NETWORK" -e PGHOST=gateway-db-rw -e PGPORT=5432 \
  -e PGDATABASE=gateway -e PGUSER=gateway -e PGPASSWORD=ci \
  -e GWCTL_AUTOBAN_PASSWORD="$AUTOBAN_PASSWORD" "$POLICY_IMAGE" migrate >/dev/null

# Run the chart's own maintenance entrypoint, including its rendered grants and DDL.
"$DOCKER" exec -e CH_HOST=localhost -e CLICKHOUSE_USER=admin \
  -e CLICKHOUSE_PASSWORD="$ADMIN_PASSWORD" -e TABLE_WAIT_SECONDS=1 -e WAIT_FOR_TABLES= \
  -e RETENTION_ACCESS_LOGS=90 -e RETENTION_TRACES=14 -e RETENTION_LOGS=30 \
  -e RETENTION_METRICS=400 -e RETENTION_BLACKBOX=90 -e DETECTOR_PASSWORD="$DETECTOR_PASSWORD" \
  "$CH" sh /sql/clickhouse-maintenance.sh >/dev/null

as_admin() { "$DOCKER" exec -i "$CH" clickhouse client --user admin --password "$ADMIN_PASSWORD" "$@"; }
pg_query() { "$DOCKER" exec "$PG" psql -U gateway -d gateway -At -v ON_ERROR_STOP=1 -c "$1"; }

# Three complete minute windows: bad and fuse clients continue after 429, while
# the third client backs off. Timestamps and all fields match the chart schema.
as_admin --query "INSERT INTO default.nginx_access_logs (timestamp,remote_addr,request_method,request_uri,path,status,body_bytes_sent,response_time_ms,http_referer,http_user_agent,actor,rl_client) SELECT toDateTime64(toStartOfMinute(now()) - INTERVAL 3 MINUTE + toIntervalMinute(intDiv(n.number,20)) + toIntervalSecond(if(ip='$BACKOFF_IP', if(n.number%20<18,n.number%20*2,40+(n.number%20-18)*5), if(n.number%20<2,n.number%20*5,10+(n.number%20-2)*2))),3), ip, 'GET', '/autoban-fixture', '/autoban-fixture', if(ip='$BACKOFF_IP' AND n.number%20>=18,429,if(ip!='$BACKOFF_IP' AND n.number%20>=2,429,200)), 0, 1, '', 'ci-autoban', '', ip FROM numbers(60) AS n CROSS JOIN (SELECT arrayJoin(['$BAD_IP','$BACKOFF_IP','$FUSE_IP']) AS ip) AS clients"

run_cron() {
  local mode="$1" max_decisions="$2" envfile
  envfile="$WORK/cron-$mode-$max_decisions.env"
  cp "$WORK/cron.env" "$envfile"
  sed -i "s/^AUTO_BAN_MODE=.*/AUTO_BAN_MODE=$mode/; s/^MAX_DECISIONS=.*/MAX_DECISIONS=$max_decisions/" "$envfile"
  "$DOCKER" run --rm --network "$NETWORK" --env-file "$envfile" --entrypoint python3 \
    -v "$WORK/autoban:/autoban:ro" "$POLICY_IMAGE" /autoban/autoban-run.py
}
as_admin --param_window_minutes=1 --param_sustained_windows=3 --param_min_429=2 \
  --param_backoff_ratio=0.8 \
  --param_query="$(python3 -c 'import sys; print(open(sys.argv[1],"rb").read().hex())' "$WORK/autoban/auto-ban.sql")" \
  --query="$(cat "$WORK/autoban/auto-ban.sql")" >"$WORK/trigger.out"
trigger_targets="$(python3 - "$WORK/trigger.out" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
print(" ".join(sorted(row["target"] for row in rows)))
PY
)"
expect "ClickHouse trigger identifies continuing clients and excludes the backoff client" \
  "$BAD_IP/32 $FUSE_IP/32" "$trigger_targets"
run_cron dryrun 20 >"$WORK/dryrun.out"
dry_count="$(as_admin --query "SELECT count() FROM default.gw_decisions WHERE mode='dryrun' AND target='$BAD_IP/32' AND position(query,'Failure-to-back-off trigger')>0")"
expect "dryrun records the trigger query in gw_decisions" 1 "$dry_count"
dry_bans="$(pg_query "SELECT count(*) FROM bans WHERE source='auto' AND target_cidr='$BAD_IP/32' AND expires_at>now()")"
expect "dryrun does not create a Postgres ban" 0 "$dry_bans"

# Step zero is record-only, and enforce stores the record as an already expired
# auto ban: no history is seeded, so the ladder must start from that record.
run_cron enforce 20 >"$WORK/record.out"
record_rows="$(pg_query "SELECT count(*) FROM bans WHERE source='auto' AND target_cidr='$BAD_IP/32' AND expires_at<=now()")"
expect "enforce stores the first occurrence as an expired record" 1 "$record_rows"
record_active="$(pg_query "SELECT count(*) FROM bans WHERE source='auto' AND target_cidr='$BAD_IP/32' AND expires_at>now()")"
expect "the first occurrence enforces nothing" 0 "$record_active"

# Both clients now repeat (step 1); a fuse of zero lets neither be banned.
fuse_bans_before="$(pg_query "SELECT count(*) FROM bans WHERE source='auto' AND target_cidr='$FUSE_IP/32' AND expires_at>now()")"
run_cron enforce 0 >"$WORK/fuse.out" 2>"$WORK/fuse.err"
fuse_bans_after="$(pg_query "SELECT count(*) FROM bans WHERE source='auto' AND target_cidr='$FUSE_IP/32' AND expires_at>now()")"
expect "max-decisions fuse creates no active ban" "$fuse_bans_before" "$fuse_bans_after"
fuse_audit="$(as_admin --query "SELECT count() FROM default.gw_decisions WHERE mode='enforce' AND target='$FUSE_IP/32' AND position(query,'Failure-to-back-off trigger')>0 AND reason='max-decisions-per-run exceeded'")"
expect "max-decisions fuse persists a FUSE decision" 1 "$fuse_audit"

run_cron enforce 20 >"$WORK/enforce.out"
auto_row="$(pg_query "SELECT count(*) FROM bans WHERE source='auto' AND target_cidr='$BAD_IP/32' AND expires_at>now() AND expires_at BETWEEN now()+interval '59 minutes' AND now()+interval '61 minutes'")"
expect "the repeat creates a source=auto ban at the first ladder TTL" 1 "$auto_row"
enforce_audit="$(as_admin --query "SELECT count() FROM default.gw_decisions WHERE mode='enforce' AND target='$BAD_IP/32' AND position(query,'Failure-to-back-off trigger')>0")"
expect "enforce records record, fuse and ban in gw_decisions" 3 "$enforce_audit"

export GWCTL_DATABASE_URL="postgresql://gateway:ci@gateway-db-rw:5432/gateway"
export GWCTL_REDIS_URL="redis://gateway-redis.kramerius.svc.cluster.local:6379/0"
"$DOCKER" run --rm --network "$NETWORK" -e GWCTL_DATABASE_URL -e GWCTL_REDIS_URL \
  "$POLICY_IMAGE" publish --force >/dev/null
"$DOCKER" run -d --name "$GATEWAY" --network "$NETWORK" -p "127.0.0.1:$PORT:80" \
  --tmpfs /var/log/nginx:rw,nosuid,nodev,noexec,size=16m \
  -v "$WORK/rendered/gateway-openresty-nginx/nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
  -v "$WORK/lua:/etc/nginx/lua:ro" -v "$WORK/errors:/etc/nginx/errors:ro" \
  "$OPENRESTY_IMAGE" >/dev/null
http_code=""
for _ in $(seq 1 60); do
  http_code="$(curl -sS -o /dev/null -w '%{http_code}' -H "X-Forwarded-For: $BAD_IP" "http://127.0.0.1:$PORT/" 2>/dev/null || true)"
  [[ "$http_code" == 429 ]] && break
  sleep 1
done
expect "published auto-ban makes the gateway return 429 to that client" 429 "$http_code"
if [[ "$http_code" != 429 ]]; then "$DOCKER" logs "$GATEWAY" 2>&1 | tail -60; fi

exit "$failed"
