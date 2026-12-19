#!/usr/bin/env bash
# Exercise the rendered internal health endpoint in the pinned OpenResty image.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly WORK_DIR="${RENDER_DIR:-$CHART_ROOT/.run/render}/gateway-health"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"
readonly CONTAINER="kramerius-chart-gateway-health-$$"
readonly PORT="${GATEWAY_HEALTH_PORT:-18081}"

image="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["gateway"]["image"]
print(f"docker.io/{image['repository']}:{image['tag']}")
PY
)"

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
helm template kramerius "$CHART_ROOT" -f "$CHART_ROOT/values.minimal.yaml" \
  -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set 'gateway.trustedProxyCidrs={10.200.0.0/16}' >"$WORK_DIR/manifest.yaml"
python3 "$CHART_ROOT/ci/manifests.py" extract "$WORK_DIR/manifest.yaml" "$WORK_DIR/rendered" \
  nginx.conf '*.lua' 429.body 429.titles

cleanup() { "$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
cleanup

"$DOCKER" run -d --name "$CONTAINER" -p "127.0.0.1:$PORT:80" \
  -v "$WORK_DIR/rendered/gateway-openresty-nginx/nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
  -v "$WORK_DIR/rendered/gateway-openresty-lua:/etc/nginx/lua:ro" \
  -v "$WORK_DIR/rendered/gateway-openresty-errors:/etc/nginx/errors:ro" \
  --tmpfs /var/log/nginx --tmpfs /var/cache/nginx \
  "$image" openresty -g 'daemon off;' >/dev/null

status=""
for _ in $(seq 30); do
  status="$(curl -sS -o "$WORK_DIR/body" -w '%{http_code}' "http://127.0.0.1:$PORT/_gw/healthz" 2>/dev/null || true)"
  [[ "$status" == 200 ]] && break
  sleep 1
done
if [[ "$status" != 200 ]]; then
  echo "FAIL gateway health endpoint: HTTP ${status:-no response}, expected 200"
  "$DOCKER" logs "$CONTAINER" 2>&1 | tail -20
  exit 1
fi
echo "ok   gateway /_gw/healthz returns 200"

if "$DOCKER" logs "$CONTAINER" 2>&1 | grep -F '/_gw/healthz' >/dev/null; then
  echo "FAIL gateway health endpoint is access-logged"
  exit 1
fi
echo "ok   gateway /_gw/healthz has no access log line"
