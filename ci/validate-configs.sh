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
  'vector*.yaml' collector.yaml nginx.conf '*.lua'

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

# The optional blackbox poller is off in the maximal values profile; render it
# explicitly so its independent Vector config is validated as well.
helm template kramerius "$CHART_ROOT" \
  -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set observability.blackbox.enabled=true >"$RENDER_DIR/blackbox.yaml"
python3 "$CHART_ROOT/ci/manifests.py" extract "$RENDER_DIR/blackbox.yaml" "$CONFIG_DIR" 'vector.yaml'
vector_image="$(image_of observability.vector.image)"
for vector_config in "$CONFIG_DIR/vector-config"/vector*.yaml; do
  config_name="${vector_config##*/}"
  if "$DOCKER" run --rm -v "$CONFIG_DIR/vector-config:/cfg:ro" \
      -e CLICKHOUSE_USER=ci -e CLICKHOUSE_PASSWORD=ci "$vector_image" \
      validate --no-environment "/cfg/$config_name" >"$CONFIG_DIR/$config_name.log" 2>&1; then
    echo "ok   vector validate $config_name ($vector_image)"
  else
    echo "FAIL vector validate $config_name ($vector_image):"
    tail -20 "$CONFIG_DIR/$config_name.log"
    failed=1
  fi
done

# Vector 0.43 cannot load an absent MMDB table. The rendered fallback pipeline
# omits those lookups and returns empty fields; run it against a real access
# line with no databases, sending the transformed event to a console sink.
mkdir -p "$CONFIG_DIR/empty-geoip"
python3 - "$CONFIG_DIR/vector-config/vector-no-geoip.yaml" "$CONFIG_DIR/vector-no-geoip-runtime.yaml" <<'PY'
import sys, yaml
config = yaml.safe_load(open(sys.argv[1]))
config["data_dir"] = "/tmp"
config["sinks"] = {"output": {
    "type": "console", "inputs": ["enrich_geoip"], "target": "stdout",
    "encoding": {"codec": "json"},
}}
yaml.safe_dump(config, open(sys.argv[2], "w"), sort_keys=False)
PY
cat >"$CONFIG_DIR/access.log" <<'JSON'
{"time_local":"19/Dec/2026:14:00:00 +0100","remote_addr":"8.8.8.8","request_method":"GET","request_uri":"/search/api/client/v7.0/search?query=a","status":"200","body_bytes_sent":"10","request_time":"0.025","http_referer":"","http_user_agent":"","actor":"","rl_client":"","trace_id":"","cache_status":"","request_length":"100","http_accept":"","http_accept_language":"","http_accept_encoding":"","http_sec_ch_ua":"","http_sec_ch_ua_mobile":"","http_sec_ch_ua_platform":"","http_sec_fetch_site":"","http_sec_fetch_mode":"","http_sec_fetch_dest":"","http_x_forwarded_for":"","has_cookie":0,"header_names":"","hdr_fp":"","extra_headers":{},"upstream_response_time":"0.025","upstream_addr":"10.0.0.1:8080","upstream_status":"200"}
JSON
runtime_container="kramerius-vector-no-geoip-$$"
cleanup_vector() { "$DOCKER" rm -f "$runtime_container" >/dev/null 2>&1 || true; }
trap cleanup_vector EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
cleanup_vector
if "$DOCKER" run -d --name "$runtime_container" \
    -v "$CONFIG_DIR/vector-no-geoip-runtime.yaml:/cfg/vector.yaml:ro" \
    -v "$CONFIG_DIR/access.log:/var/log/nginx/access.log:ro" \
    -v "$CONFIG_DIR/empty-geoip:/var/lib/vector-geoip:ro" \
    "$vector_image" --config /cfg/vector.yaml --quiet >/dev/null; then
  processed=""
  for _ in $(seq 30); do
    processed="$("$DOCKER" logs "$runtime_container" 2>&1 || true)"
    [[ "$processed" == *'"country_code":""'* ]] && break
    sleep 1
  done
  if [[ "$processed" == *'"country_code":""'* ]]; then
    echo "ok   vector starts and processes a line without GeoIP MMDBs ($vector_image)"
  else
    echo "FAIL vector without GeoIP MMDBs: no processed event with empty country_code"
    printf '%s\n' "$processed" | tail -20
    failed=1
  fi
else
  echo "FAIL vector starts without GeoIP MMDBs ($vector_image)"
  failed=1
fi
cleanup_vector
trap - EXIT

if "$DOCKER" run --rm -v "$CONFIG_DIR/blackbox-vector-config:/cfg:ro" \
    -e CLICKHOUSE_USER=ci -e CLICKHOUSE_PASSWORD=ci "$vector_image" \
    validate --no-environment /cfg/vector.yaml >"$CONFIG_DIR/blackbox-vector.log" 2>&1; then
  echo "ok   blackbox vector validate ($vector_image)"
else
  echo "FAIL blackbox vector validate ($vector_image):"
  tail -20 "$CONFIG_DIR/blackbox-vector.log"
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
