#!/usr/bin/env bash
# Upgrades an RDB-only gateway Redis to the chart's AOF config with the
# rendered redis.conf and start.sh, in the Redis version pinned in values.yaml.
# The failure this guards: starting straight with `appendonly yes` loads a new,
# empty AOF and drops gw:state.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly WORK_DIR="${RENDER_DIR:-$CHART_ROOT/.run/render}/redis"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"
readonly CONTAINER="kramerius-chart-redis-check"
readonly VOLUME="kramerius-chart-redis-check-data"
readonly PASSWORD="ci-redis"

image="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["gateway"]["redis"]["image"]
print(f"docker.io/library/{image['repository']}:{image['tag']}")
PY
)"

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
helm template kramerius "$CHART_ROOT" -f "$CHART_ROOT/values.minimal.yaml" \
  -f "$CHART_ROOT/ci/values.ci.yaml" --set "gateway.redis.password=$PASSWORD" \
  >"$WORK_DIR/manifest.yaml"
python3 "$CHART_ROOT/ci/manifests.py" extract "$WORK_DIR/manifest.yaml" "$WORK_DIR" redis.conf start.sh
readonly CONFIG_DIR="$WORK_DIR/gateway-redis-config"
sed 's/^appendonly yes$/appendonly no/' "$CONFIG_DIR/redis.conf" >"$WORK_DIR/rdb-only.conf"

cleanup() {
  "$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true
  "$DOCKER" volume rm -f "$VOLUME" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
cleanup

# start_redis <redis.conf> <command...>
start_redis() {
  local conf="$1"
  shift
  "$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true
  "$DOCKER" run -d --name "$CONTAINER" -v "$VOLUME:/data" \
    -v "$conf:/etc/redis/redis.conf:ro" -v "$CONFIG_DIR/start.sh:/etc/redis/start.sh:ro" \
    "$image" "$@" >/dev/null
  for _ in $(seq 50); do
    cli ping >/dev/null 2>&1 && return
    sleep 0.2
  done
}

cli() { "$DOCKER" exec "$CONTAINER" redis-cli --no-auth-warning -a "$PASSWORD" "$@"; }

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

# An instance from before 1.4.0: RDB only, with state saved.
start_redis "$WORK_DIR/rdb-only.conf" redis-server /etc/redis/redis.conf
cli set gw:state '{"bans":["192.0.2.1"]}' >/dev/null
cli save >/dev/null

start_redis "$CONFIG_DIR/redis.conf" /bin/sh /etc/redis/start.sh
expect "gw:state survives the first start with AOF" '{"bans":["192.0.2.1"]}' "$(cli get gw:state)"
cli set written-after-upgrade 1 >/dev/null

# Unclean stop: no SAVE, so only the AOF can carry the last write.
"$DOCKER" kill "$CONTAINER" >/dev/null
start_redis "$CONFIG_DIR/redis.conf" /bin/sh /etc/redis/start.sh
expect "a write survives an unclean stop" 1 "$(cli get written-after-upgrade)"
expect "gw:state is still there" '{"bans":["192.0.2.1"]}' "$(cli get gw:state)"
expect "the migration runs only once" 0 \
  "$("$DOCKER" logs "$CONTAINER" 2>&1 | grep -c 'migrated dump.rdb' || true)"
expect "the password still applies" NOAUTH \
  "$("$DOCKER" exec "$CONTAINER" redis-cli get gw:state 2>&1 | awk '{print $1}')"

exit "$failed"
