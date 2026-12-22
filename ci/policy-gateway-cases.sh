#!/usr/bin/env bash
# End-to-end policy snapshot checks using rendered Lua and isolated containers.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"
readonly BUSYBOX_IMAGE="busybox:1.36.1"
readonly OPENRESTY_IMAGE="openresty/openresty:1.27.1.2-13-alpine"
readonly POSTGRES_IMAGE="postgres:16.16-alpine"
readonly REDIS_IMAGE="redis:7.4.2-alpine"
readonly SUFFIX="$$"
readonly NETWORK="policy-gw-$SUFFIX"
readonly PG="policy-pg-$SUFFIX"
readonly REDIS="policy-redis-$SUFFIX"
readonly SERVICE="policy-service-$SUFFIX"
readonly BACKEND="policy-backend-$SUFFIX"
readonly GATEWAY="policy-gateway-$SUFFIX"
readonly POLICY_IMAGE="gateway-policy-ci:$SUFFIX"
readonly PORT="${POLICY_GATEWAY_PORT:-18083}"
readonly WORK="${RENDER_DIR:-$CHART_ROOT/.run/render}/policy-gateway-$SUFFIX"
failed=0

cleanup() {
  "$DOCKER" rm -f "$GATEWAY" "$BACKEND" "$SERVICE" "$REDIS" "$PG" >/dev/null 2>&1 || true
  "$DOCKER" network rm "$NETWORK" >/dev/null 2>&1 || true
  "$DOCKER" image rm "$POLICY_IMAGE" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
mkdir -p "$WORK"
mkdir -p "$WORK/www"
printf 'snapshot-ok\n' >"$WORK/www/index.html"
printf 'snapshot-ok\n' >"$WORK/www/allow-limit"
printf 'snapshot-ok\n' >"$WORK/www/profile-limit"
cat >"$WORK/policy.yaml" <<'YAML'
peak: {from: 0, to: 23}
profiles:
  - name: fp-profile
    hdr_fp: PROFILE_FP
rules:
  - name: allow-limit
    endpoints: [/allow-limit]
    rl_window: 60
    rl_peak: 1
    rl_off: 1
  - name: profile-limit
    endpoints: [/profile-limit]
    profile_refs: [fp-profile]
    rl_window: 60
    rl_peak: 1
    rl_off: 1
allowlist: []
YAML

python3 - "$WORK/policy.yaml" <<'PY'
import hashlib, sys
fingerprint = hashlib.md5(b"accept,user-agent|application/json||").hexdigest()
path = sys.argv[1]
text = open(path).read().replace("PROFILE_FP", fingerprint)
open(path, "w").write(text)
PY

"$DOCKER" build -f "$CHART_ROOT/files/gateway/policy/Containerfile" -t "$POLICY_IMAGE" "$CHART_ROOT/files/gateway/policy" >/dev/null
"$DOCKER" network create "$NETWORK" >/dev/null
"$DOCKER" run -d --name "$PG" --network "$NETWORK" --network-alias gateway-db-rw \
  -e POSTGRES_DB=gateway -e POSTGRES_USER=gateway -e POSTGRES_PASSWORD=ci "$POSTGRES_IMAGE" >/dev/null
"$DOCKER" run -d --name "$REDIS" --network "$NETWORK" \
  --network-alias gateway-redis.kramerius.svc.cluster.local "$REDIS_IMAGE" >/dev/null
"$DOCKER" run -d --name "$BACKEND" --network "$NETWORK" \
  --network-alias kramerius-public.kramerius.svc.cluster.local \
  --network-alias kramerius-curator.kramerius.svc.cluster.local \
  -v "$WORK/www:/www:ro" "$BUSYBOX_IMAGE" httpd -f -p 8080 -h /www >/dev/null

for _ in $(seq 1 60); do
  "$DOCKER" exec "$PG" pg_isready -U gateway -d gateway >/dev/null 2>&1 && break
  sleep 1
done
"$DOCKER" run -d --name "$SERVICE" --network "$NETWORK" \
  -e PGHOST=gateway-db-rw -e PGPORT=5432 -e PGDATABASE=gateway -e PGUSER=gateway -e PGPASSWORD=ci \
  -e GWCTL_REDIS_URL=redis://gateway-redis.kramerius.svc.cluster.local:6379/0 \
  -e PUBLISH_INTERVAL_SECONDS=2 "$POLICY_IMAGE" serve >/dev/null

for _ in $(seq 1 60); do
  if "$DOCKER" run --rm --network "$NETWORK" -e GWCTL_DATABASE_URL -e GWCTL_REDIS_URL \
      "$POLICY_IMAGE" status >/dev/null 2>&1; then break; fi
  sleep 1
done

export GWCTL_DATABASE_URL=postgresql://gateway:ci@gateway-db-rw:5432/gateway
export GWCTL_REDIS_URL=redis://gateway-redis.kramerius.svc.cluster.local:6379/0
"$DOCKER" run --rm --network "$NETWORK" -v "$WORK/policy.yaml:/policy.yaml:ro" \
  -e GWCTL_DATABASE_URL -e GWCTL_REDIS_URL "$POLICY_IMAGE" apply -f /policy.yaml --yes >/dev/null
"$DOCKER" run --rm --network "$NETWORK" -e GWCTL_DATABASE_URL -e GWCTL_REDIS_URL \
  "$POLICY_IMAGE" ban add 198.51.100.10/32 --reason "policy test" >/dev/null
"$DOCKER" run --rm --network "$NETWORK" -e GWCTL_DATABASE_URL -e GWCTL_REDIS_URL \
  "$POLICY_IMAGE" allow add 203.0.113.8/32 --reason "policy test" >/dev/null
# A header set only the fingerprint case sends: plain curl ("accept,user-agent|*/*||")
# is what every other case sends, and banning it would answer them all with 403.
ban_fp="$(python3 -c 'import hashlib; print(hashlib.md5(b"accept,user-agent|application/x-fp-ban-test||").hexdigest())')"
"$DOCKER" run --rm --network "$NETWORK" -e GWCTL_DATABASE_URL -e GWCTL_REDIS_URL \
  "$POLICY_IMAGE" ban add --fp "$ban_fp" --reason "fingerprint test" >/dev/null
auto_fp="$(python3 -c 'import hashlib; print(hashlib.md5(b"accept,user-agent|application/x-fp-auto-ban||").hexdigest())')"
throttle_fp="$(python3 -c 'import hashlib; print(hashlib.md5(b"accept,user-agent|application/x-fp-throttle||").hexdigest())')"
# B1a (gwctl autoban run) is not on this base; seed the same policy rows directly.
"$DOCKER" exec "$PG" psql -U gateway -d gateway -v ON_ERROR_STOP=1 -c \
  "INSERT INTO bans(target_cidr,reason,source,kind,created_by,expires_at) VALUES('198.51.100.20/32','automatic test','auto','ban','ci',now()+interval '5 minutes'); INSERT INTO bans(target_fp,reason,source,kind,created_by,expires_at) VALUES('$auto_fp','automatic fingerprint test','auto','ban','ci',now()+interval '5 minutes'),('$throttle_fp','automatic throttle test','auto','throttle','ci',now()+interval '5 minutes');" >/dev/null
"$DOCKER" run --rm --network "$NETWORK" -e GWCTL_DATABASE_URL -e GWCTL_REDIS_URL \
  "$POLICY_IMAGE" publish --force >/dev/null

helm template policy "$CHART_ROOT" -f "$CHART_ROOT/values.minimal.yaml" \
  -f "$CHART_ROOT/ci/values.ci.yaml" --set networking.enabled=false \
  --set gateway.managementClient.enabled=false --set gateway.policyStore.enabled=true \
  --set 'gateway.trustedProxyCidrs={0.0.0.0/0}' \
  --set gateway.autoBan.throttle.maxRequests=2 --set gateway.autoBan.throttle.windowSeconds=60 \
  >"$WORK/manifest.yaml"
python3 "$CHART_ROOT/ci/manifests.py" extract "$WORK/manifest.yaml" "$WORK/rendered" \
  nginx.conf '*.lua' 429.body 429.titles
mkdir -p "$WORK/lua" "$WORK/errors"
cp "$WORK/rendered/gateway-openresty-lua"/*.lua "$WORK/lua/"
cp "$WORK/rendered/gateway-openresty-errors"/* "$WORK/errors/"

"$DOCKER" run -d --name "$GATEWAY" --network "$NETWORK" -p "127.0.0.1:$PORT:80" \
  -v "$WORK/rendered/gateway-openresty-nginx/nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
  -v "$WORK/lua:/etc/nginx/lua:ro" -v "$WORK/errors:/etc/nginx/errors:ro" \
  "$OPENRESTY_IMAGE" >/dev/null

http_code() {
  local path="$1"
  shift
  curl -sS -o /dev/null -w '%{http_code}' "$@" "http://127.0.0.1:$PORT$path"
}
expect_code() {
  local description="$1" expected="$2" path="$3" actual
  shift 3
  actual="$(http_code "$path" "$@")"
  if [[ "$actual" == "$expected" ]]; then
    echo "ok   $description"
  else
    echo "FAIL $description: got HTTP $actual, expected $expected"
    failed=1
  fi
}

for _ in $(seq 1 60); do curl -fsS "http://127.0.0.1:$PORT/_gw/healthz" >/dev/null 2>&1 && break; sleep 1; done
expect_code "CIDR ban blocks the gateway request" 403 / -H 'X-Forwarded-For: 198.51.100.10'
expect_code "fingerprint ban blocks the gateway request" 403 / -H 'Accept: application/x-fp-ban-test' -H 'User-Agent: curl/8.0' -H 'X-Forwarded-For: 198.51.100.11'
expect_code "an unbanned fingerprint from the same address passes" 200 / -H 'User-Agent: curl/8.0' -H 'X-Forwarded-For: 198.51.100.11'
expect_code "automatic CIDR ban returns 429" 429 / -H 'X-Forwarded-For: 198.51.100.20'
auto_headers="$(curl -sS -D - -o "$WORK/auto-ban.body" -H 'Accept: application/x-fp-auto-ban' -H 'User-Agent: curl/8.0' -H 'X-Forwarded-For: 198.51.100.21' "http://127.0.0.1:$PORT/")"
auto_retry="$(printf '%s\n' "$auto_headers" | awk 'tolower($1)=="retry-after:" {gsub("\\r", "", $2); print $2}')"
if [[ "$auto_retry" =~ ^[0-9]+$ ]] && (( auto_retry > 0 && auto_retry <= 300 )) \
    && rg -q 'temporary automatic restriction' "$WORK/auto-ban.body"; then
  echo "ok   automatic fingerprint ban returns 429 with Retry-After and temporary notice"
else
  echo "FAIL automatic fingerprint ban headers/body: Retry-After='$auto_retry'"
  failed=1
fi
expect_code "automatic throttle permits the configured burst" 200 / -H 'Accept: application/x-fp-throttle' -H 'User-Agent: curl/8.0' -H 'X-Forwarded-For: 198.51.100.22'
expect_code "automatic throttle permits its second configured request" 200 / -H 'Accept: application/x-fp-throttle' -H 'User-Agent: curl/8.0' -H 'X-Forwarded-For: 198.51.100.22'
expect_code "automatic throttle rejects beyond its configured limit" 429 / -H 'Accept: application/x-fp-throttle' -H 'User-Agent: curl/8.0' -H 'X-Forwarded-For: 198.51.100.22'
expect_code "another fingerprint is unaffected by automatic throttle" 200 / -H 'Accept: application/x-fp-throttle-other' -H 'User-Agent: curl/8.0' -H 'X-Forwarded-For: 198.51.100.22'

allow_code="$(http_code /allow-limit -H 'Accept: */*' -H 'User-Agent: policy-check' -H 'X-Forwarded-For: 203.0.113.8')"
allow_code2="$(http_code /allow-limit -H 'Accept: */*' -H 'User-Agent: policy-check' -H 'X-Forwarded-For: 203.0.113.8')"
if [[ "$allow_code" == 200 && "$allow_code2" == 200 ]]; then echo "ok   allowlisted client passes beyond the configured rate limit"; else echo "FAIL allowlist bypass: got $allow_code then $allow_code2"; failed=1; fi

profile_code="$(http_code /profile-limit -H 'Accept: application/json' -H 'User-Agent: profile-check' -H 'X-Forwarded-For: 192.0.2.77')"
profile_code2="$(http_code /profile-limit -H 'Accept: application/json' -H 'User-Agent: profile-check' -H 'X-Forwarded-For: 192.0.2.77')"
if [[ "$profile_code" == 200 && "$profile_code2" == 429 ]]; then echo "ok   header fingerprint profile applies its rate limit"; else echo "FAIL fingerprint profile limit: got $profile_code then $profile_code2"; failed=1; fi

"$DOCKER" stop "$SERVICE" >/dev/null
"$DOCKER" run --rm --network "$NETWORK" -e GWCTL_DATABASE_URL -e GWCTL_REDIS_URL \
  "$POLICY_IMAGE" ban add 198.51.100.12/32 --reason "publisher stopped" >/dev/null
expect_code "gateway keeps its last snapshot while publisher is stopped" 200 / -H 'X-Forwarded-For: 198.51.100.12'
"$DOCKER" start "$SERVICE" >/dev/null
for _ in $(seq 1 60); do
  [[ "$(http_code / -H 'X-Forwarded-For: 198.51.100.12' 2>/dev/null || true)" == 403 ]] && break
  sleep 1
done
expect_code "restarted publisher updates the gateway snapshot" 403 / -H 'X-Forwarded-For: 198.51.100.12'

"$DOCKER" exec "$REDIS" redis-cli FLUSHALL >/dev/null
for _ in $(seq 1 60); do
  [[ "$("$DOCKER" exec "$REDIS" redis-cli GET gw:snapshot 2>/dev/null || true)" != "" ]] && break
  sleep 1
done
if [[ -n "$("$DOCKER" exec "$REDIS" redis-cli GET gw:snapshot 2>/dev/null || true)" ]]; then
  echo "ok   Redis FLUSHALL is repaired by the next publisher tick"
else
  echo "FAIL Redis FLUSHALL recovery: snapshot was not republished"
  failed=1
fi

if [[ "$failed" -ne 0 ]]; then "$DOCKER" logs "$GATEWAY" 2>&1 | tail -40; fi
exit "$failed"
