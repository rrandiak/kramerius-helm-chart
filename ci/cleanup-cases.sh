#!/usr/bin/env bash
# A terminated container check must remove the resources it already created.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly DOCKER="${DOCKER:-docker}"
readonly PREFIX="kramerius-detection-check-"
log_file="$(mktemp "${TMPDIR:-/tmp}/cleanup-check.XXXXXX")"
child=""
cleanup() {
  if [[ -n "$child" ]]; then
    kill "$child" >/dev/null 2>&1 || true
    wait "$child" >/dev/null 2>&1 || true
  fi
  rm -f "$log_file"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

"$CHART_ROOT/ci/detection-cases.sh" >"$log_file" 2>&1 &
child=$!
deadline=$((SECONDS + 120))
seen=""
while (( SECONDS < deadline )); do
  seen="$("$DOCKER" ps -a --format '{{.Names}}' | awk -v p="$PREFIX" 'index($0,p)==1 {print; exit}')"
  if [[ -n "$seen" ]]; then
    break
  fi
  if ! kill -0 "$child" 2>/dev/null; then
    cat "$log_file"
    echo "FAIL cleanup on TERM: detection ended before creating its first container"
    exit 1
  fi
  sleep 1
done
if [[ -z "$seen" ]]; then
  cat "$log_file"
  echo "FAIL cleanup on TERM: no detection container appeared within 120 s"
  exit 1
fi
kill -TERM "$child"
wait "$child" >/dev/null 2>&1 || true
child=""
deadline=$((SECONDS + 30))
while (( SECONDS < deadline )); do
  containers="$("$DOCKER" ps -a --format '{{.Names}}' | awk -v p="$PREFIX" 'index($0,p)==1 {print}')"
  networks="$("$DOCKER" network ls --format '{{.Name}}' | awk -v p="$PREFIX" 'index($0,p)==1 {print}')"
  if [[ -z "$containers" && -z "$networks" ]]; then
    echo "ok   TERM removes detection containers and network"
    exit 0
  fi
  sleep 1
done
echo "FAIL cleanup on TERM: resources remain (${containers:-none}; ${networks:-none})"
exit 1
