#!/usr/bin/env bash
# Feed representative nginx JSON through the rendered parse_nginx VRL. This
# replaces the file source with stdin and the ClickHouse sink with console so
# the pinned Vector image exercises the actual transform without GeoIP/DB.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly RENDER_DIR="${RENDER_DIR:-$CHART_ROOT/.run/render}"
readonly CONFIG_DIR="$RENDER_DIR/vector-cases"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"
readonly CONTAINER="kramerius-vector-check-$$"
mkdir -p "$CONFIG_DIR"
helm template kramerius "$CHART_ROOT" -f "$CHART_ROOT/values.maximal.yaml" \
  -f "$CHART_ROOT/ci/values.ci.yaml" >"$CONFIG_DIR/render.yaml"
python3 "$CHART_ROOT/ci/manifests.py" extract "$CONFIG_DIR/render.yaml" "$CONFIG_DIR/extracted" vector.yaml
python3 - "$CONFIG_DIR/extracted/vector-config/vector.yaml" "$CONFIG_DIR/vector.yaml" <<'PY'
import sys, yaml
src, dst = sys.argv[1:]
cfg = yaml.safe_load(open(src))
cfg['sources'] = {'stdin': {'type': 'stdin'}}
cfg.pop('enrichment_tables', None)
cfg['transforms']['parse_nginx']['inputs'] = ['stdin']
del cfg['transforms']['enrich_geoip']
cfg['sinks'] = {'console': {'type': 'console', 'inputs': ['parse_nginx'], 'target': 'stdout', 'encoding': {'codec': 'json'}}}
open(dst, 'w').write(yaml.safe_dump(cfg, sort_keys=False))
PY

image="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))['observability']['vector']['image']
print(f"{image['repository']}:{image['tag']}")
PY
)"
failed=0
expect_case() {
  local class="$1" ua="$2"
  local input output
  input="$(python3 - "$ua" <<'PY'
import json, sys
print(json.dumps({'time_local':'19/Dec/2026:10:00:00 +0000','remote_addr':'192.0.2.1','request_method':'GET','request_uri':'/mcp','status':200,'body_bytes_sent':1,'request_time':'0.01','http_referer':'','http_user_agent':sys.argv[1],'client_app':'kramerius-agents','has_cookie':True,'header_names':'accept','hdr_fp':'fp-test','extra_headers':{'dnt':'','from':'agent'}}))
PY
)"
  if ! output="$(printf '%s\n' "$input" | "$DOCKER" run --rm --name "$CONTAINER" -i -v "$CONFIG_DIR/vector.yaml:/cfg/vector.yaml:ro" "$image" --config /cfg/vector.yaml 2>&1)"; then
    echo "FAIL Vector $class: $output"; failed=1; return
  fi
  if ! python3 - "$class" "$output" <<'PY'
import json, sys
expected, output = sys.argv[1:]
events = [json.loads(line) for line in output.splitlines() if line.startswith('{')]
assert events, output
event = events[-1]
assert event['ua_class'] == expected, event
assert event['client_app'] == 'kramerius-agents', event
assert event['hdr_fp'] == 'fp-test', event
assert event['has_cookie'] is True, event
assert event['extra_headers'] == {'from':'agent'}, event
PY
  then echo "FAIL Vector $class: assertions failed"; failed=1; else echo "ok   Vector UA class $class + fingerprint"; fi
}
expect_case browser 'Mozilla/5.0 Chrome/125.0 Safari/537.36'
expect_case ai-crawler 'Mozilla/5.0 compatible; GPTBot/1.0'
expect_case search-bot 'Mozilla/5.0 (compatible; Googlebot/2.1)'
expect_case script 'python-requests/2.32'
expect_case headless 'HeadlessChrome/125.0'
expect_case agent-tool 'kramerius-agents/1.2.3'
expect_case none ''
expect_case other 'SomeUnclassifiedClient/1.0'
exit "$failed"
