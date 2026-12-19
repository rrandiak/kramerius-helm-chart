#!/usr/bin/env bash
# Runs the management client's unit tests in its own image (pinned in
# values.yaml), with files/gateway mounted where the Deployment mounts it.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"

image="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["gateway"]["managementClient"]["image"]
print(f"docker.io/library/{image['repository']}:{image['tag']}")
PY
)"

"$DOCKER" run --rm -e PYTHONDONTWRITEBYTECODE=1 \
  -v "$CHART_ROOT/files/gateway:/app:ro" -v "$CHART_ROOT/ci/python:/tests:ro" \
  "$image" python -m unittest discover -s /tests -p '*_test.py' -v
