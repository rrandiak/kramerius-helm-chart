#!/usr/bin/env bash
# Runs the chart's response cache router in OpenResty (the version pinned in
# values.yaml) and checks who may be served a cached response: a response that
# depends on the caller must never reach another caller.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly WORK_DIR="${RENDER_DIR:-$CHART_ROOT/.run/render}/gateway-cache"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"
readonly CONTAINER="kramerius-chart-gateway-cache-check"
readonly PORT="${GATEWAY_CACHE_PORT:-18080}"

image="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["gateway"]["image"]
print(f"docker.io/{image['repository']}:{image['tag']}")
PY
)"

# Rule 0 is per-user (the default), rule 1 is shared.
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/lua"
helm template kramerius "$CHART_ROOT" -f "$CHART_ROOT/values.minimal.yaml" \
    -f "$CHART_ROOT/ci/values.ci.yaml" \
    --set gateway.caching.enabled=true \
    --set 'gateway.caching.rules[0].pathTemplates[0]=/private/{id}' \
    --set 'gateway.caching.rules[0].ttl=300' \
    --set 'gateway.caching.rules[1].pathTemplates[0]=/public/{id}' \
    --set 'gateway.caching.rules[1].ttl=300' \
    --set 'gateway.caching.rules[1].shared=true' >"$WORK_DIR/manifest.yaml"
python3 "$CHART_ROOT/ci/manifests.py" extract "$WORK_DIR/manifest.yaml" "$WORK_DIR/rendered" \
  nginx.conf cache_config.lua response_cache.lua gateway_common.lua
cp "$WORK_DIR"/rendered/gateway-openresty-lua/*.lua "$WORK_DIR/lua/"

python3 - "$WORK_DIR/rendered/gateway-openresty-nginx/nginx.conf" \
    "$CHART_ROOT/ci/fixtures/gateway-cache-nginx.conf" "$WORK_DIR/nginx.conf" <<'PY'
import re, sys
rendered = open(sys.argv[1]).read()
block = re.search(r'^\s*map "\$http_authorization[^{]*\{.*?^\s*\}', rendered, re.S | re.M)
if not block:
    sys.exit("no $gw_per_user map in the rendered nginx.conf")
harness = open(sys.argv[2]).read().replace("# GW_PER_USER_MAP", block.group(0).strip())
open(sys.argv[3], "w").write(harness)
PY

cleanup() { "$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
cleanup

"$DOCKER" run -d --name "$CONTAINER" -p "127.0.0.1:$PORT:8080" \
  -v "$WORK_DIR/nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
  -v "$WORK_DIR/lua:/lua:ro" "$image" >/dev/null

for _ in $(seq 30); do
  curl -fs "http://127.0.0.1:$PORT/other" >/dev/null 2>&1 && break
  sleep 1
done

failed=0
# fetch <path> [curl args...] — the response body
fetch() {
  local path="$1"
  shift
  curl -fs "$@" "http://127.0.0.1:$PORT$path"
}

# expect_served_from_cache <description> <yes|no> <path> [curl args...]
# Warms the cache anonymously, then compares what the caller gets with what
# the anonymous caller got.
expect_served_from_cache() {
  local description="$1" expected="$2" path="$3"
  shift 3
  local cached mine outcome
  fetch "$path" >/dev/null
  cached="$(fetch "$path")"
  mine="$(fetch "$path" "$@")"

  outcome="no"
  [[ "$mine" == "$cached" ]] && outcome="yes"
  if [[ "$outcome" != "$expected" ]]; then
    echo "FAIL $description: served from cache: $outcome, expected $expected"
    failed=1
    return
  fi

  echo "ok   $description"
}

expect_served_from_cache "anonymous request gets the cached response" yes /private/1
expect_served_from_cache "request with Authorization bypasses a per-user rule" no /private/2 \
  -H "Authorization: Bearer someone"
expect_served_from_cache "CDK reader request bypasses a per-user rule" no /private/3 \
  -H "CDK-TOKEN-PARAMETERS: header_ip_address=192.0.2.1"
expect_served_from_cache "request with Authorization still uses a shared rule" yes /public/1 \
  -H "Authorization: Bearer someone"

# A per-user response must not be stored for the next anonymous caller either.
own="$(fetch /private/4 -H "Authorization: Bearer someone")"
next="$(fetch /private/4)"
if [[ "$own" == "$next" ]]; then
  echo "FAIL a per-user response is not stored for the next caller"
  failed=1
else
  echo "ok   a per-user response is not stored for the next caller"
fi

if [[ "$failed" -ne 0 ]]; then
  "$DOCKER" logs "$CONTAINER" 2>&1 | tail -20
fi
exit "$failed"
