#!/usr/bin/env bash
# Renders every values profile in both networking modes and checks each result
# parses as YAML, keeps credentials inside Secrets and mounts only volumes its pods define. A template can render text that `helm template` accepts but
# the API server rejects; parsing here catches that before `helm install` does.
# Rendered manifests are kept in RENDER_DIR for the config checks that follow.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly RENDER_DIR="${RENDER_DIR:-$CHART_ROOT/.run/render}"
readonly PROFILES=(minimal standard cdk maximal)
readonly MODES=(ingress gatewayApi)

mkdir -p "$RENDER_DIR"
failed=0

for profile in "${PROFILES[@]}"; do
  for mode in "${MODES[@]}"; do
    out="$RENDER_DIR/$profile-$mode.yaml"
    if ! helm template kramerius "$CHART_ROOT" \
        -f "$CHART_ROOT/values.$profile.yaml" \
        -f "$CHART_ROOT/ci/values.ci.yaml" \
        --set "networking.mode=$mode" >"$out" 2>"$out.err"; then
      echo "FAIL render $profile/$mode: $(head -c 400 "$out.err")"
      failed=1
      continue
    fi

    if ! python3 "$CHART_ROOT/ci/manifests.py" parse "$out"; then
      echo "FAIL yaml   $profile/$mode"
      failed=1
      continue
    fi

    if ! python3 "$CHART_ROOT/ci/manifests.py" leaks "$out" ci-secret-placeholder; then
      echo "FAIL leak   $profile/$mode"
      failed=1
      continue
    fi

    if ! python3 "$CHART_ROOT/ci/manifests.py" mounts "$out"; then
      echo "FAIL mounts $profile/$mode"
      failed=1
      continue
    fi

    echo "ok   $profile/$mode"
  done
done

exit "$failed"
