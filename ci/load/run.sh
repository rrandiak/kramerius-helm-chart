#!/usr/bin/env bash
# Render the real gateway config, then exercise it with isolated Docker services.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
readonly MAIN="/home/robert/code/work/github.com/rrandiak/kramerius-helm-chart"
readonly WORK_DIR="${RENDER_DIR:-$CHART_ROOT/.run/render}/load"
readonly DOCKER="${DOCKER:-docker}"
readonly DURATION="${LOAD_DURATION:-30s}"
readonly PORT="${LOAD_PORT:-18089}"
readonly SUFFIX="$$"
readonly NETWORK="gateway-load-$SUFFIX"
readonly REDIS="gateway-load-redis-$SUFFIX"
readonly STUB="gateway-load-stub-$SUFFIX"
readonly GATEWAY="gateway-load-nginx-$SUFFIX"
readonly GATEWAYS=("gateway-load-nginx-$SUFFIX-1" "gateway-load-nginx-$SUFFIX-2" "gateway-load-nginx-$SUFFIX-3")
readonly SINGLE="gateway-load-nginx-$SUFFIX-single"
readonly SCENARIO="gateway-load-k6-$SUFFIX"
readonly OPENRESTY_IMAGE="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
print(f"docker.io/{v['gateway']['image']['repository']}:{v['gateway']['image']['tag']}")
PY
)"
readonly REDIS_IMAGE="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))['gateway']['redis']['image']
print(f"docker.io/{v['repository']}:{v['tag']}")
PY
)"
readonly K6_IMAGE="grafana/k6:0.54.0"

cleanup() {
  "$DOCKER" rm -f "$SCENARIO" "$GATEWAY" "${GATEWAYS[@]}" "$SINGLE" "$STUB" "$REDIS" >/dev/null 2>&1 || true
  "$DOCKER" network rm "$NETWORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

scenario_path="${LOAD_SCENARIO:-all}"
case "$scenario_path" in
  all) scenarios=(overhead ratelimit fingerprint redis-down) ;;
  overhead|ratelimit|fingerprint|redis-down|replicas) scenarios=("$scenario_path") ;;
  *) echo "FAIL load scenario: unknown LOAD_SCENARIO=$scenario_path"; exit 2 ;;
esac

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/lua" "$WORK_DIR/errors"
helm template load "$CHART_ROOT" -f "$CHART_ROOT/values.minimal.yaml" \
  -f "$CHART_ROOT/ci/values.ci.yaml" -f "$CHART_ROOT/ci/load/values.load.yaml" \
  >"$WORK_DIR/manifest.yaml"
python3 "$CHART_ROOT/ci/manifests.py" extract "$WORK_DIR/manifest.yaml" "$WORK_DIR/rendered" \
  nginx.conf '*.lua'
cp "$WORK_DIR"/rendered/gateway-openresty-lua/*.lua "$WORK_DIR/lua/"
cp "$CHART_ROOT/files/gateway/429.body" "$CHART_ROOT/files/gateway/429.titles" "$WORK_DIR/errors/"
python3 - "$WORK_DIR/rendered/gateway-openresty-nginx/nginx.conf" "$WORK_DIR/nginx.conf" <<'PY'
import sys
text = open(sys.argv[1]).read().replace('worker_processes auto;', 'worker_processes 1;')
open(sys.argv[2], 'w').write(text)
PY

"$DOCKER" network create --subnet 172.29.0.0/24 "$NETWORK" >/dev/null
"$DOCKER" run -d --name "$REDIS" --network "$NETWORK" \
  --network-alias gateway-redis.luna-load.svc.cluster.local \
  --cpus=0.50 --memory=128m "$REDIS_IMAGE" redis-server --save '' --appendonly no >/dev/null
state_file="$CHART_ROOT/ci/load/gw-state.json"
if [[ "$scenario_path" == replicas ]]; then state_file="$CHART_ROOT/ci/load/replicas-state.json"; fi
"$DOCKER" exec -i "$REDIS" redis-cli -x SET gw:state <"$state_file" >/dev/null
"$DOCKER" exec "$REDIS" redis-cli SET gw:version 1 >/dev/null
"$DOCKER" run -d --name "$STUB" --network "$NETWORK" \
  --network-alias kramerius-public.luna-load.svc.cluster.local \
  --network-alias kramerius-curator.luna-load.svc.cluster.local \
  --cpus=0.50 --memory=128m \
  -v "$CHART_ROOT/ci/load/stub-nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
  "$OPENRESTY_IMAGE" >/dev/null
if [[ "$scenario_path" == replicas ]]; then
  for i in 1 2 3; do
    port=$((PORT + i - 1)); ip="172.29.0.$((i + 10))"
    "$DOCKER" run -d --name "${GATEWAYS[$((i - 1))]}" --network "$NETWORK" --ip "$ip" \
      --network-alias gateway-load --network-alias gateway-openresty-peers.luna-load.svc.cluster.local \
      -e "POD_IP=$ip" -p "127.0.0.1:$port:80" --cpus=0.75 --memory=384m \
      -v "$WORK_DIR/nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
      -v "$WORK_DIR/lua:/etc/nginx/lua:ro" -v "$WORK_DIR/errors:/etc/nginx/errors:ro" \
      "$OPENRESTY_IMAGE" >/dev/null
  done
else
  "$DOCKER" run -d --name "$GATEWAY" --network "$NETWORK" --ip 172.29.0.11 \
    --network-alias gateway-load --network-alias gateway-openresty-peers.luna-load.svc.cluster.local \
    -e POD_IP=172.29.0.11 \
    -p "127.0.0.1:$PORT:80" --cpus=1.00 --memory=512m \
    -v "$WORK_DIR/nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
    -v "$WORK_DIR/lua:/etc/nginx/lua:ro" -v "$WORK_DIR/errors:/etc/nginx/errors:ro" \
    "$OPENRESTY_IMAGE" >/dev/null
fi


dns_gateway="$GATEWAY"
if [[ "$scenario_path" == replicas ]]; then dns_gateway="${GATEWAYS[0]}"; fi
nameserver="$("$DOCKER" exec "$dns_gateway" awk '/^nameserver / {print $2; exit}' /etc/resolv.conf)"
if [[ -z "$nameserver" ]]; then
  echo "FAIL docker DNS: gateway /etc/resolv.conf has no nameserver"
  exit 1
fi
echo "ok   gateway resolves through Docker DNS nameserver $nameserver"

ready=0
for _ in $(seq 30); do
  if curl -fs "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
if [[ "$ready" -ne 1 ]]; then
  echo "FAIL gateway startup: gateway did not become ready"
  "$DOCKER" logs "$GATEWAY" 2>&1 | tail -40
  exit 1
fi
echo "ok   rendered gateway and aliased stub are ready"

if [[ "$scenario_path" == replicas ]]; then
  for i in 1 2 3; do
    port=$((PORT + i - 1))
    ready=0
    for _ in $(seq 30); do
      if curl -fs "http://127.0.0.1:$port/health" >/dev/null 2>&1; then ready=1; break; fi
      sleep 1
    done
    if [[ "$ready" -ne 1 ]]; then echo "FAIL gateway replica $i did not become ready"; exit 1; fi
  done
  gateway_urls="http://172.29.0.11,http://172.29.0.12,http://172.29.0.13"
  run_replica_mode() {
    local mode="$1" urls="$2"
    "$DOCKER" run --rm --network "$NETWORK" --cpus=1.00 --memory=384m \
      -e "MODE=$mode" -e "LOAD_DURATION=$DURATION" -e "GATEWAY_URLS=$urls" \
      -e STUB_URL=http://kramerius-public.luna-load.svc.cluster.local:8080 \
      -v "$CHART_ROOT/ci/load:/load:ro" "$K6_IMAGE" run /load/replicas.js
    echo "ok   replica scenario: $mode"
  }
  run_replica_mode global "$gateway_urls"
  run_replica_mode profile "$gateway_urls"
  "$DOCKER" stop "${GATEWAYS[2]}" >/dev/null
  sleep "${PEER_REFRESH_WAIT_SECONDS:-6}"
  run_replica_mode failover "http://172.29.0.11,http://172.29.0.12"
  run_replica_mode non-peer "http://172.29.0.11,http://172.29.0.12"
  "$DOCKER" stop "${GATEWAYS[@]}" >/dev/null
  "$DOCKER" run -d --name "$SINGLE" --network "$NETWORK" --ip 172.29.0.14 \
    --network-alias gateway-load --network-alias gateway-openresty-peers.luna-load.svc.cluster.local \
    -e POD_IP=172.29.0.14 -p "127.0.0.1:$((PORT + 3)):80" --cpus=0.75 --memory=384m \
    -v "$WORK_DIR/nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
    -v "$WORK_DIR/lua:/etc/nginx/lua:ro" -v "$WORK_DIR/errors:/etc/nginx/errors:ro" \
    "$OPENRESTY_IMAGE" >/dev/null
  ready=0
  for _ in $(seq 30); do
    if curl -fs "http://127.0.0.1:$((PORT + 3))/health" >/dev/null 2>&1; then ready=1; break; fi
    sleep 1
  done
  if [[ "$ready" -ne 1 ]]; then echo "FAIL single gateway did not become ready"; exit 1; fi
  run_replica_mode single "http://172.29.0.14"
  echo "ok   three-replica GCRA sync and peer security scenario"
  exit 0
fi

run_k6() {
  local scenario="$1" group="${2:-}"
  local -a group_env=()
  if [[ -n "$group" ]]; then group_env=(-e "RATE_GROUP=$group"); fi
  "$DOCKER" rm -f "$SCENARIO" >/dev/null 2>&1 || true
  "$DOCKER" run --name "$SCENARIO" --network "$NETWORK" --cpus=1.00 --memory=384m \
    -e "LOAD_DURATION=$DURATION" -e GATEWAY_URL=http://gateway-load \
    "${group_env[@]}" \
    -e STUB_URL=http://kramerius-public.luna-load.svc.cluster.local:8080 \
    -v "$CHART_ROOT/ci/load:/load:ro" "$K6_IMAGE" run "/load/$scenario.js"
  "$DOCKER" rm -f "$SCENARIO" >/dev/null
  echo "ok   $scenario${group:+/$group} scenario"
}

for scenario in "${scenarios[@]}"; do
  if [[ "$scenario" == redis-down ]]; then
    "$DOCKER" rm -f "$SCENARIO" >/dev/null 2>&1 || true
    "$DOCKER" run --name "$SCENARIO" --network "$NETWORK" --cpus=1.00 --memory=384m \
      -e "LOAD_DURATION=$DURATION" -e GATEWAY_URL=http://gateway-load \
      -v "$CHART_ROOT/ci/load:/load:ro" "$K6_IMAGE" run /load/redis-down.js &
    k6_pid=$!
    delay="${REDIS_DOWN_AFTER_SECONDS:-15}"
    sleep "$delay"
    "$DOCKER" stop "$REDIS" >/dev/null
    if ! wait "$k6_pid"; then echo "FAIL redis-down scenario: k6 failed"; exit 1; fi
    "$DOCKER" rm -f "$SCENARIO" >/dev/null
    "$DOCKER" start "$REDIS" >/dev/null
    echo "ok   redis-down scenario"
  else
    if [[ "$scenario" == ratelimit ]]; then
      run_k6 "$scenario" global
      run_k6 "$scenario" profile
    else
      run_k6 "$scenario"
    fi
  fi
done

if [[ " ${scenarios[*]} " == *" fingerprint "* ]]; then
  "$DOCKER" logs "$GATEWAY" >"$WORK_DIR/gateway.log" 2>&1
  python3 - "$WORK_DIR/gateway.log" <<'PY'
import json, sys
rows = []
for line in open(sys.argv[1], errors='replace'):
    try:
        row = json.loads(line)
    except (ValueError, TypeError):
        continue
    if row.get('request_uri', '').startswith('/fingerprint'):
        rows.append(row)
if not rows:
    raise SystemExit('FAIL fingerprint access log: no /fingerprint rows were logged')
if any(not row.get('hdr_fp') for row in rows):
    raise SystemExit('FAIL fingerprint access log: a row is missing hdr_fp')
print(f'ok   fingerprint access log: {len(rows)} rows have hdr_fp')
PY
fi
