#!/usr/bin/env bash
set -euo pipefail

CHART_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCKER="${DOCKER:-$(command -v docker)}"
CONTAINER="khc-renovate-validator-$$"
cleanup() {
  "$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true
}
trap cleanup EXIT

"$DOCKER" run --rm --name "$CONTAINER" \
  -v "$CHART_ROOT:/usr/src/app" -w /usr/src/app \
  renovate/renovate:45.41.2 renovate-config-validator
