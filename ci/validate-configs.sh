#!/usr/bin/env bash
# Validates generated configs with the tools that will run them, using the image
# versions pinned in values.yaml. `helm lint` sees only YAML; a VRL type error, a
# collector pipeline naming a missing exporter, or a Lua syntax error all render
# fine and fail only in the pod. Reads the maximal profile, which enables them all.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly RENDER_DIR="${RENDER_DIR:-$CHART_ROOT/.run/render}"
readonly CONFIG_DIR="$RENDER_DIR/configs"
readonly MANIFEST="$RENDER_DIR/maximal-ingress.yaml"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"

# image_of <values path> — "repository:tag" as pinned in values.yaml
image_of() {
  python3 - "$CHART_ROOT/values.yaml" "$1" <<'PY'
import sys, yaml
node = yaml.safe_load(open(sys.argv[1]))
for key in sys.argv[2].split("."):
    node = node[key]
repository = node["repository"]
# Podman resolves no short names; Docker treats docker.io/ as the default anyway.
if "." not in repository.split("/")[0]:
    repository = f"docker.io/{repository}"
print(f"{repository}:{node['tag']}")
PY
}

if [[ ! -f "$MANIFEST" ]]; then
  echo "FAIL $MANIFEST missing — run ci/render-matrix.sh first"
  exit 1
fi

rm -rf "$CONFIG_DIR"
python3 "$CHART_ROOT/ci/manifests.py" extract "$MANIFEST" "$CONFIG_DIR" \
  vector.yaml collector.yaml nginx.conf '*.lua'

failed=0

for lua in "$CONFIG_DIR"/*/*.lua; do
  if ! luajit -bl "$lua" >/dev/null; then
    echo "FAIL lua    ${lua#"$CONFIG_DIR"/}"
    failed=1
  fi
done
echo "ok   lua syntax ($(ls "$CONFIG_DIR"/*/*.lua | wc -l) files)"

# nginx -t parses the rendered config, log_format included, and runs no Lua
# phase, so it needs no Redis or upstream. The /var/log/nginx and cache paths
# are emptyDirs in the pod; tmpfs stands in for them here.
gateway_image="$(image_of gateway.image)"
if "$DOCKER" run --rm \
    -v "$CONFIG_DIR/gateway-openresty-nginx/nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
    -v "$CONFIG_DIR/gateway-openresty-lua:/etc/nginx/lua:ro" \
    --tmpfs /var/log/nginx --tmpfs /var/cache/nginx \
    "$gateway_image" openresty -t >"$CONFIG_DIR/nginx.log" 2>&1; then
  echo "ok   nginx -t ($gateway_image)"
else
  echo "FAIL nginx -t ($gateway_image):"
  tail -20 "$CONFIG_DIR/nginx.log"
  failed=1
fi

vector_image="$(image_of observability.vector.image)"
if "$DOCKER" run --rm -v "$CONFIG_DIR/vector-config:/cfg:ro" \
    -e CLICKHOUSE_USER=ci -e CLICKHOUSE_PASSWORD=ci "$vector_image" \
    validate --no-environment /cfg/vector.yaml >"$CONFIG_DIR/vector.log" 2>&1; then
  echo "ok   vector validate ($vector_image)"
else
  echo "FAIL vector validate ($vector_image):"
  tail -20 "$CONFIG_DIR/vector.log"
  failed=1
fi

collector_image="$(image_of observability.otel.collector.image)"
if "$DOCKER" run --rm -v "$CONFIG_DIR/otel-collector-config:/cfg:ro" \
    -e CLICKHOUSE_USER=ci -e CLICKHOUSE_PASSWORD=ci "$collector_image" \
    validate --config=/cfg/collector.yaml >"$CONFIG_DIR/collector.log" 2>&1; then
  echo "ok   otelcol validate ($collector_image)"
else
  echo "FAIL otelcol validate ($collector_image):"
  tail -20 "$CONFIG_DIR/collector.log"
  failed=1
fi

exit "$failed"
