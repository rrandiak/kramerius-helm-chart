#!/usr/bin/env bash
# Fails when Chart.yaml's version is already in the published repo index.
# `helm package` + `helm repo index` would otherwise overwrite the released
# package of that version in place, so clusters pinned to it change under them.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly INDEX="${1:?usage: version-unpublished.sh <path to published index.yaml>}"

version="$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["version"])' \
  "$CHART_ROOT/Chart.yaml")"

if [[ ! -f "$INDEX" ]]; then
  echo "ok   $version (no published index yet)"
  exit 0
fi

if python3 - "$INDEX" "$version" <<'PY'
import sys, yaml
entries = yaml.safe_load(open(sys.argv[1])).get("entries", {}).get("kramerius", [])
sys.exit(0 if any(entry["version"] == sys.argv[2] for entry in entries) else 1)
PY
then
  echo "FAIL chart version $version is already published — bump Chart.yaml"
  exit 1
fi

echo "ok   $version is not published yet"
