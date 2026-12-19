#!/usr/bin/env bash
set -euo pipefail

CHART_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCKER="${DOCKER:-$(command -v docker)}"
CONTAINER="khc-renovate-validator-$$"
readonly RENOVATE_IMAGE="renovate/renovate:45.41.2"
cleanup() {
  "$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

"$DOCKER" run --rm --name "$CONTAINER" \
  -v "$CHART_ROOT:/usr/src/app" -w /usr/src/app \
  "$RENOVATE_IMAGE" renovate-config-validator
