#!/usr/bin/env bash
# One-time, operator-confirmed import. Redis gw:state is deliberately never deleted.
set -euo pipefail

usage() {
  echo "Usage: $0 <namespace> <release> [--yes] [--direct] [--image IMAGE]" >&2
  exit 2
}

[[ $# -ge 2 ]] || usage
namespace="$1"
release="$2"
shift 2
yes=false
direct=false
image=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) yes=true ;;
    --direct) direct=true ;;
    --image) [[ $# -ge 2 ]] || usage; image="$2"; shift ;;
    *) usage ;;
  esac
  shift
done

pg_port=15432
redis_port=16379
pids=()

# Docker is already needed for --image, so it stands in for a missing local redis-cli;
# the image matches the gateway Redis.
redis() {
  if command -v redis-cli >/dev/null; then
    redis-cli "$@"
  else
    docker run --rm -i --network host "${REDIS_CLI_IMAGE:-redis:7.4.12-alpine}" redis-cli "$@"
  fi
}
cleanup() {
  for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
}
trap cleanup EXIT

if [[ "$direct" != true ]]; then
  kubectl -n "$namespace" port-forward svc/gateway-db-rw "$pg_port:5432" >/dev/null 2>&1 &
  pids+=("$!")
  kubectl -n "$namespace" port-forward svc/gateway-redis "$redis_port:6379" >/dev/null 2>&1 &
  pids+=("$!")
  redis_up=false
  for _ in $(seq 1 50); do
    if redis -h 127.0.0.1 -p "$redis_port" PING >/dev/null 2>&1; then redis_up=true; break; fi
    sleep 0.2
  done
  # kubectl port-forward runs in the background with its output discarded, so a wrong
  # context or namespace only shows up here.
  [[ "$redis_up" == true ]] || {
    echo "Cannot reach svc/gateway-redis in namespace $namespace through kubectl context" \
      "'$(kubectl config current-context 2>/dev/null)'. Set KUBECONFIG or the context." >&2
    exit 1
  }
  export GWCTL_DATABASE_URL="${GWCTL_DATABASE_URL:-postgresql://gateway:${GATEWAY_DB_PASSWORD:?set GATEWAY_DB_PASSWORD}@127.0.0.1:${pg_port}/gateway}"
  export GWCTL_REDIS_URL="redis://127.0.0.1:${redis_port}/0"
fi

run_gwctl() {
  if [[ -n "$image" ]]; then
    docker run --rm --network host -e GWCTL_DATABASE_URL -e GWCTL_REDIS_URL "$image" "$@"
  else
    gwctl_bin="${GWCTL_BIN:-gwctl}"
    command -v "$gwctl_bin" >/dev/null || { echo 'gwctl or --image is required' >&2; exit 1; }
    "$gwctl_bin" "$@"
  fi
}

work="$(mktemp -d)"
trap 'cleanup; rm -rf "$work"' EXIT
if [[ "$direct" == true ]]; then
  redis -u "$GWCTL_REDIS_URL" --raw GET gw:state >"$work/state.json"
  [[ -s "$work/state.json" ]] || { echo 'Redis key gw:state is empty' >&2; exit 1; }
else
  redis -h 127.0.0.1 -p "$redis_port" --raw GET gw:state >"$work/state.json"
  [[ -s "$work/state.json" ]] || { echo 'Redis key gw:state is empty' >&2; exit 1; }
fi

if [[ "$yes" != true ]]; then
  echo "This imports gw:state from Redis into PostgreSQL for ${release} in ${namespace}."
  read -r -p 'Continue? [y/N] ' answer
  [[ "$answer" == y || "$answer" == Y || "$answer" == yes ]] || { echo 'Import cancelled'; exit 1; }
fi
# The policy service creates the schema when it starts, but the import runs
# before the service is enabled, so the database may still be empty.
run_gwctl migrate
run_gwctl import --from-redis
run_gwctl snapshot >"$work/snapshot.json"
python3 - "$work/state.json" "$work/snapshot.json" <<'PY'
import json, sys
old = json.load(open(sys.argv[1]))
new = json.load(open(sys.argv[2]))
profiles = old.get("users", old.get("user_profiles", []))
legacy_rules = old.get("rules", [])
def normalized_profile(profile):
    normalized = {key: profile.get(key) for key in ("name", "ip", "username", "hdr_fp")}
    normalized["headers"] = profile.get("headers") or {}
    return normalized

def normalized_ban(ban):
    return {"target": ban.get("target"), "source": "operator", "kind": ban.get("kind", "ban"), "expires_at": ban.get("expires_at")}

legacy = {
    "peak": {"from": (old.get("peak") or {}).get("from", 9), "to": (old.get("peak") or {}).get("to", 17)},
    "profiles": [normalized_profile(p) for p in profiles],
    "bans": sorted((normalized_ban(b) for b in old.get("bans", [])), key=lambda b: b["target"] or ""),
}
def normalized_rule(rule):
    return {"endpoints": rule.get("endpoints", []), "rl_window": rule.get("rl_window", 60), "rl_peak": rule.get("rl_peak", 100), "rl_off": rule.get("rl_off", 100), "dl_window": rule.get("dl_window", 3600), "dl_peak": rule.get("dl_peak", 1 << 30), "dl_off": rule.get("dl_off", 1 << 30)}
expected = {}
for rule in legacy_rules:
    refs = rule.get("user_refs", [])
    if not refs:
        expected.setdefault("<global>", []).append(normalized_rule(rule))
    else:
        for name in refs:
            expected.setdefault(name, []).append(normalized_rule(rule))
actual = {"<global>": [{"endpoints": r["pathTemplates"], "rl_window": r["windowSeconds"], "rl_peak": r["peakMaxRequests"], "rl_off": r["offPeakMaxRequests"], "dl_window": r["dlWindowSeconds"], "dl_peak": r["peakMaxBytes"], "dl_off": r["offPeakMaxBytes"]} for r in new["global_rules"]]}
for name, rules in new["profile_rules"].items():
    actual[name] = [{"endpoints": r["pathTemplates"], "rl_window": r["windowSeconds"], "rl_peak": r["peakMaxRequests"], "rl_off": r["offPeakMaxRequests"], "dl_window": r["dlWindowSeconds"], "dl_peak": r["peakMaxBytes"], "dl_off": r["offPeakMaxBytes"]} for r in rules]
if expected != actual:
    raise SystemExit("FAIL migration comparison: compiled rule fields differ from gw:state")
compiled_bans = [
    {"target": ban["target"], "source": ban["source"], "kind": ban["kind"], "expires_at": ban["expires_at"]}
    for kind in ("cidrs", "fingerprints")
    for ban in new["bans"][kind]
]
compiled_bans.sort(key=lambda ban: ban["target"])
if legacy["bans"] != compiled_bans:
    raise SystemExit("FAIL migration comparison: compiled bans differ from gw:state")
compiled_profiles = [normalized_profile(p) for p in new["profiles"]]
if legacy["profiles"] != compiled_profiles:
    print(json.dumps({"legacy_profiles": legacy["profiles"], "compiled_profiles": compiled_profiles}, indent=2, sort_keys=True), file=sys.stderr)
    raise SystemExit("FAIL migration comparison: compiled profiles differ from gw:state")
compiled = {
    "peak": new["peak"],
    "profiles": compiled_profiles,
    "bans": compiled_bans,
    "rules": expected,
}
compiled["rules"] = actual
legacy["rules"] = expected
print("Normalized comparison (legacy | PostgreSQL import):")
print(json.dumps({"legacy": legacy, "compiled": compiled}, indent=2, sort_keys=True))
print("Profile order before:", " -> ".join(p["name"] for p in legacy["profiles"]))
print("Profile order after: ", " -> ".join(p["name"] for p in compiled["profiles"]))
PY
