#!/usr/bin/env bash
# Polls an overlapping JSON measurement window with the rendered Vector config
# and proves ReplacingMergeTree FINAL removes duplicate poll rows.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"
readonly PYTHON_IMAGE="python:3.13.2-alpine"
readonly RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/blackbox-check.XXXXXX")"
readonly SUFFIX="$$"
readonly NETWORK="blackbox-check-$SUFFIX"
readonly CLICKHOUSE="blackbox-clickhouse-$SUFFIX"
readonly STUB="blackbox-stub-$SUFFIX"
readonly IMAGE="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["observability"]["clickhouse"]["image"]
print(f"docker.io/{image['repository']}:{image['tag']}")
PY
)"
readonly VECTOR="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["observability"]["vector"]["image"]
print(f"docker.io/{image['repository']}:{image['tag']}")
PY
)"
cleanup() {
  "$DOCKER" rm -f "$CLICKHOUSE" "$STUB" >/dev/null 2>&1 || true
  "$DOCKER" network rm "$NETWORK" >/dev/null 2>&1 || true
  rm -rf "$RUN_DIR"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

mkdir -p "$RUN_DIR"
helm template kramerius "$CHART_ROOT" \
  -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set observability.blackbox.enabled=true \
  --set-string observability.blackbox.sources[0].name=dk \
  --set-string observability.blackbox.sources[0].url=http://blackbox-stub:8080/measurements \
  --set observability.blackbox.sources[0].intervalSecs=3 \
  >"$RUN_DIR/rendered.yaml"
python3 "$CHART_ROOT/ci/manifests.py" extract "$RUN_DIR/rendered.yaml" "$RUN_DIR/config" vector.yaml
sed -i 's#http://clickhouse.kramerius.svc.cluster.local:8123#http://blackbox-clickhouse:8123#' \
  "$RUN_DIR/config/blackbox-vector-config/vector.yaml"

"$DOCKER" network create "$NETWORK" >/dev/null
"$DOCKER" run -d --name "$STUB" --network "$NETWORK" --network-alias blackbox-stub \
  -v "$CHART_ROOT/ci/fixtures/blackbox-measurements.py:/stub.py:ro" \
  "$PYTHON_IMAGE" python /stub.py >/dev/null
"$DOCKER" run -d --name "$CLICKHOUSE" --network "$NETWORK" --network-alias blackbox-clickhouse \
  -e CLICKHOUSE_USER=admin -e CLICKHOUSE_PASSWORD=ci-admin \
  "$IMAGE" >/dev/null

as_admin() {
  "$DOCKER" exec -i "$CLICKHOUSE" clickhouse client --user admin --password ci-admin "$@"
}
for _ in $(seq 60); do
  as_admin --query "SELECT 1" >/dev/null 2>&1 && break
  sleep 1
done
as_admin --query "SELECT 1" >/dev/null
as_admin --query "CREATE TABLE default.blackbox_measurements (timestamp DateTime64(3), source LowCardinality(String), probe LowCardinality(String), value_s Float32, status LowCardinality(String)) ENGINE=ReplacingMergeTree() ORDER BY (source, probe, timestamp)"

"$DOCKER" run --rm --network "$NETWORK" \
  -e CLICKHOUSE_USER=admin -e CLICKHOUSE_PASSWORD=ci-admin \
  -v "$RUN_DIR/config/blackbox-vector-config:/cfg:ro" "$VECTOR" \
  --config /cfg/vector.yaml >"$RUN_DIR/vector.log" 2>&1 &
vector_pid=$!
sleep 12
kill "$vector_pid" 2>/dev/null || true
wait "$vector_pid" 2>/dev/null || true

raw="$(as_admin --query "SELECT count() FROM default.blackbox_measurements")"
final="$(as_admin --query "SELECT count() FROM default.blackbox_measurements FINAL")"
if [[ "$raw" -ge 4 ]]; then echo "ok   overlapping polls write repeated probe rows"; else echo "FAIL overlapping polls write repeated probe rows: got $raw"; tail -50 "$RUN_DIR/vector.log"; "$DOCKER" logs "$CLICKHOUSE" 2>&1 | tail -40; as_admin --query "SYSTEM FLUSH LOGS" >/dev/null 2>&1 || true; as_admin --query "SELECT exception FROM system.query_log WHERE type='ExceptionWhileProcessing' ORDER BY event_time DESC LIMIT 3 FORMAT Vertical" 2>&1 || true; exit 1; fi
if [[ "$final" == 2 ]]; then echo "ok   FINAL deduplicates the overlapping window"; else echo "FAIL FINAL deduplicates the overlapping window: expected 2, got $final"; tail -30 "$RUN_DIR/vector.log"; exit 1; fi
