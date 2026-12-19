#!/usr/bin/env bash
# Runs the Lua unit tests in ci/lua/ with `resty` against the real modules in
# files/gateway/, in the OpenResty version pinned in values.yaml — its -fat
# variant, because the `resty` CLI is a perl script the slim image lacks.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly DOCKER="${DOCKER:-$(command -v podman 2>/dev/null || command -v docker)}"

image="$(python3 - "$CHART_ROOT/values.yaml" <<'PY'
import sys, yaml
image = yaml.safe_load(open(sys.argv[1]))["gateway"]["image"]
print(f"docker.io/{image['repository']}:{image['tag']}-fat")
PY
)"

failed=0
for test in "$CHART_ROOT"/ci/lua/*_test.lua; do
  if ! "$DOCKER" run --rm -v "$CHART_ROOT/files/gateway:/lua:ro" -v "$test:/test.lua:ro" \
      "$image" resty --shdict 'rate_misc 1m' --shdict 'gateway_rl 1m' \
      --shdict 'gateway_dl 1m' --shdict 'gateway_cache_mem 1m' \
      --shdict 'gateway_cache_mem_meta 1m' -I /lua /test.lua; then
    failed=1
  fi
done

exit "$failed"
