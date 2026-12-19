#!/usr/bin/env bash
# Exercises a full backup, an incremental backup, and restore from the latter.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly MAIN="/home/robert/code/work/github.com/rrandiak/kramerius-helm-chart"
readonly RENDER_DIR="$CHART_ROOT/.run/backup-render"
readonly NETWORK="khc-backup-check-$$"
readonly CH="khc-backup-clickhouse-$$"
readonly RCLONE="khc-backup-rclone-$$"
readonly DOCKER="${DOCKER:-docker}"
readonly ADMIN_PASSWORD="ci-admin"
readonly S3_PASSWORD="ci-s3-secret"
readonly CH_IMAGE="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["observability"]["clickhouse"]["image"]
print(f"{image['repository']}:{image['tag']}")
PY
)"
cleanup() {
  "$DOCKER" rm -f "$CH" "$RCLONE" >/dev/null 2>&1 || true
  "$DOCKER" network rm "$NETWORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
readonly RCLONE_IMAGE="docker.io/rclone/rclone:1.71.2"

mkdir -p "$RENDER_DIR"
mkdir -p "$RENDER_DIR/rclone-data"
if [ -d "$RENDER_DIR/rclone-data/backups" ]; then
  "$DOCKER" run --rm --user "$(id -u):$(id -g)" -v "$RENDER_DIR/rclone-data:/data" \
    "$RCLONE_IMAGE" purge /data/backups
fi
helm template kramerius "$CHART_ROOT" -f "$CHART_ROOT/values.maximal.yaml" \
  -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set observability.clickhouse.backup.enabled=true \
  --set observability.clickhouse.backup.url=http://rclone:9000/backups/clickhouse \
  --set observability.clickhouse.backup.accessKeyId=ci-access \
  --set observability.clickhouse.backup.secretAccessKey="$S3_PASSWORD" \
  --set observability.clickhouse.backup.fullEveryDays=1 >"$RENDER_DIR/render.yaml"
python3 - "$RENDER_DIR/render.yaml" "$S3_PASSWORD" "$CHART_ROOT/files/observability/clickhouse-backup.sh" <<'PY'
import sys, yaml
path, secret, script_path = sys.argv[1:]
script = open(script_path).read()
assert "--user" not in script and "--password" not in script, "ClickHouse credentials are passed in client arguments"
assert "$CLICKHOUSE_PASSWORD" not in script, "ClickHouse password is referenced by the backup script"
for obj in yaml.safe_load_all(open(path)):
    if not isinstance(obj, dict) or obj.get("kind") != "CronJob" or obj.get("metadata", {}).get("name") != "clickhouse-backup":
        continue
    spec = obj["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
    rendered = repr(spec.get("args", [])) + repr(spec.get("command", []))
    assert secret not in rendered, "backup credential leaked into command/args"
    labels = obj["spec"]["jobTemplate"]["spec"]["template"]["metadata"]["labels"]
    assert labels.get("app.kubernetes.io/name") == "clickhouse-backup", "backup pod name label is missing"
    assert labels.get("app.kubernetes.io/component") == "observability", "backup pod component label is missing"
    print("ok   backup pod labels and command arguments are correct")
    break
else:
    raise SystemExit("backup CronJob not rendered")
PY

"$DOCKER" network create "$NETWORK" >/dev/null
# As the invoking user, so the bucket files it writes into the worktree can be deleted
# without root (a removed worktree otherwise leaves root-owned files behind).
"$DOCKER" run -d --name "$RCLONE" --network "$NETWORK" --network-alias rclone \
  --user "$(id -u):$(id -g)" -v "$RENDER_DIR/rclone-data:/data" "$RCLONE_IMAGE" \
  serve s3 --auth-key "ci-access,$S3_PASSWORD" --addr :9000 /data >/dev/null
"$DOCKER" exec "$RCLONE" mkdir -p /data/backups
"$DOCKER" run -d --name "$CH" --network "$NETWORK" \
  -e CLICKHOUSE_USER=admin -e CLICKHOUSE_PASSWORD="$ADMIN_PASSWORD" \
  -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 "$CH_IMAGE" >/dev/null

ch() { "$DOCKER" exec "$CH" clickhouse-client --user admin --password "$ADMIN_PASSWORD" "$@"; }
for _ in $(seq 60); do ch --query 'SELECT 1' >/dev/null 2>&1 && break; sleep 1; done
ch --query 'CREATE TABLE default.backup_case (n UInt64) ENGINE = MergeTree ORDER BY n'
ch --query 'INSERT INTO default.backup_case VALUES (1), (2)'
# Simulate adjacent UTC days so this check does not depend on the clock or wait
# a week for a second run. The first day is full; the next is incremental.
epoch_day=$(( $(date -u +%s) / 86400 ))
base_date=$(date -u -d "@$((epoch_day * 86400))" +%Y%m%d)
run_backup() {
  "$DOCKER" exec -e CH_HOST=localhost -e CLICKHOUSE_USER=admin \
    -e CLICKHOUSE_PASSWORD="$ADMIN_PASSWORD" -e S3_ACCESS_KEY_ID=ci-access \
    -e S3_SECRET_ACCESS_KEY="$S3_PASSWORD" -e BACKUP_URL=http://rclone:9000/backups/clickhouse \
    -e FULL_EVERY_DAYS="$epoch_day" -e BACKUP_TIMESTAMP="$1" \
    -e BACKUP_EPOCH_DAY="$2" \
    -e BACKUP_TABLES=backup_case "$CH" sh /tmp/backup.sh
}
"$DOCKER" cp "$CHART_ROOT/files/observability/clickhouse-backup.sh" "$CH:/tmp/backup.sh"
"$DOCKER" exec "$CH" chmod 700 /tmp/backup.sh
run_backup "${base_date}T023000Z" "$epoch_day"
ch --query 'INSERT INTO default.backup_case VALUES (3), (4)'
incremental_output=$(run_backup "${base_date}T023100Z" "$((epoch_day + 1))")
if [[ "$incremental_output" != *"taking a full backup"* ]]; then
  echo 'ok   non-midnight full backup is used as the next day incremental base'
else
  echo "FAIL incremental unexpectedly fell back to full: $incremental_output"
  exit 1
fi
ch --query 'DROP TABLE default.backup_case'
ch --query "RESTORE TABLE default.backup_case FROM S3('http://rclone:9000/backups/clickhouse/incr-${base_date}T023100Z', 'ci-access', '$S3_PASSWORD')"
count=$(ch --query 'SELECT count() FROM default.backup_case')
if [ "$count" = 4 ]; then echo 'ok   incremental backup restores all inserted rows'; else echo "FAIL incremental restore row count: expected 4, got $count"; exit 1; fi

# Remove the base backup. The next
# scheduled incremental day must detect the missing base and write a full.
"$DOCKER" exec "$RCLONE" rm -rf "/data/backups/clickhouse/full-${base_date}"
"$DOCKER" restart "$RCLONE" >/dev/null
ch --query 'INSERT INTO default.backup_case VALUES (5)'
fallback_output=$(run_backup "${base_date}T023200Z" "$((epoch_day + 1))")
if [[ "$fallback_output" == *"base backup not found"* ]]; then
  echo 'ok   missing incremental base is logged and replaced with a full backup'
else
  echo "FAIL missing incremental base fallback was not logged: $fallback_output"
  exit 1
fi
ch --query 'DROP TABLE default.backup_case'
ch --query "RESTORE TABLE default.backup_case FROM S3('http://rclone:9000/backups/clickhouse/full-${base_date}', 'ci-access', '$S3_PASSWORD')"
count=$(ch --query 'SELECT count() FROM default.backup_case')
if [ "$count" = 5 ]; then echo 'ok   full backup after missing base restores all rows'; else echo "FAIL full fallback restore row count: expected 5, got $count"; exit 1; fi
