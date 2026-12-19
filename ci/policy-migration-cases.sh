#!/usr/bin/env bash
# Verify the one-time Redis import wrapper against a realistic legacy gw:state.
set -euo pipefail
readonly ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly DOCKER="${DOCKER:-docker}"
readonly SUFFIX="$$"
readonly PG="gw-migration-pg-$SUFFIX"
readonly REDIS="gw-migration-redis-$SUFFIX"
readonly POSTGRES_IMAGE="postgres:17.4"
readonly REDIS_IMAGE="redis:7.4.2-alpine"
readonly PGPORT="${GW_POLICY_MIGRATION_PGPORT:-55448}"
readonly REDISPORT="${GW_POLICY_MIGRATION_REDISPORT:-56379}"
readonly WORK="$(mktemp -d)"
cleanup() { "$DOCKER" rm -f "$REDIS" "$PG" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

  "$DOCKER" run --rm -d --name "$PG" -e POSTGRES_PASSWORD=test -e POSTGRES_DB=policy \
  -p "127.0.0.1:$PGPORT:5432" "$POSTGRES_IMAGE" >/dev/null
"$DOCKER" run --rm -d --name "$REDIS" -p "127.0.0.1:$REDISPORT:6379" "$REDIS_IMAGE" >/dev/null
mkdir -p "$WORK/bin"
cat >"$WORK/bin/redis-cli" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
while [[ $# -gt 0 ]]; do
  case "$1" in
    -u) shift 2 ;;
    --raw) shift ;;
    *) break ;;
  esac
done
exec docker exec "$MIGRATION_REDIS_CONTAINER" redis-cli "$@"
SH
chmod +x "$WORK/bin/redis-cli"
export MIGRATION_REDIS_CONTAINER="$REDIS"
export PATH="$WORK/bin:$PATH"
for _ in $(seq 1 60); do "$DOCKER" exec "$PG" pg_isready -U postgres >/dev/null 2>&1 && break; sleep 1; done
export GWCTL_DATABASE_URL="postgresql://postgres:test@127.0.0.1:$PGPORT/policy"
export GWCTL_REDIS_URL="redis://127.0.0.1:$REDISPORT/0"
cd "$ROOT/files/gateway/policy"
uv sync --frozen >/dev/null
gwctl_bin="$ROOT/files/gateway/policy/.venv/bin/gwctl"
"$gwctl_bin" migrate >/dev/null
redis-cli -u "$GWCTL_REDIS_URL" SET gw:state "$(cat "$ROOT/ci/fixtures/gateway-gw-state.json")" >/dev/null
before="$(redis-cli -u "$GWCTL_REDIS_URL" --raw GET gw:state)"
GWCTL_BIN="$gwctl_bin" "$ROOT/files/gateway/migrate-gw-state.sh" test policy --direct --yes >"$WORK/output"
after="$(redis-cli -u "$GWCTL_REDIS_URL" --raw GET gw:state)"
if [[ "$before" == "$after" ]] && rg -q 'Profile order before: zebra -> alpha' "$WORK/output" && rg -q 'Profile order after:  zebra -> alpha' "$WORK/output"; then
  echo "ok   migration imports ordered profiles and preserves gw:state"
else
  echo "FAIL migration import: state changed or profile order comparison missing"
  cat "$WORK/output"
  exit 1
fi
