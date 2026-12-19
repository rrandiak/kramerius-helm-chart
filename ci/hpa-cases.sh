#!/usr/bin/env bash
# Render the public workload with autoscaling off and on; no cluster required.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly MINIMAL=( -f "$CHART_ROOT/values.minimal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" )

check_render() {
  local description="$1" expected="$2"
  shift 2
  local rendered
  if ! rendered="$(helm template kramerius "$CHART_ROOT" "${MINIMAL[@]}" "$@")"; then
    echo "FAIL $description: helm template failed"
    return 1
  fi
  if ! python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
sets = [d for d in docs if d.get("kind") == "StatefulSet" and d.get("metadata", {}).get("name") == "kramerius-public"]
hpas = [d for d in docs if d.get("kind") == "HorizontalPodAutoscaler" and d.get("metadata", {}).get("name") == "kramerius-public"]
pbds = [d for d in docs if d.get("kind") == "PodDisruptionBudget" and d.get("metadata", {}).get("name") == "kramerius-public"]
case = sys.argv[1]
assert len(sets) == 1, "public StatefulSet missing/duplicated"
st = sets[0]
if case == "off":
    assert st["spec"].get("replicas") == 1, "replicas must be present"
    assert not hpas, "HPA must be absent"
    assert not pbds, "PDB must be absent"
elif case == "on":
    assert "replicas" not in st["spec"], "StatefulSet replicas must be omitted"
    assert len(hpas) == 1, "HPA missing/duplicated"
    hpa = hpas[0]["spec"]
    assert hpa["behavior"]["scaleUp"]["stabilizationWindowSeconds"] == 60
    assert hpa["behavior"]["scaleUp"]["policies"][0]["periodSeconds"] == 120
    assert hpa["behavior"]["scaleUp"]["policies"][0]["value"] == 1
    assert hpa["behavior"]["scaleDown"]["stabilizationWindowSeconds"] == 900
    assert len(pbds) == 1 and pbds[0]["spec"]["maxUnavailable"] == 1, "PDB must set maxUnavailable: 1"
elif case == "allowed":
    assert len(hpas) == 1, "allowed hard-affinity HPA missing"
else:
    raise AssertionError("unknown case")
' "$expected" <<<"$rendered"; then
    echo "FAIL $description: manifest assertion failed"
    return 1
  fi
  echo "ok   $description"
}

check_render "public autoscaling off keeps replicas and omits HPA/PDB" off
check_render "public autoscaling on emits HPA behavior, omits replicas, and emits PDB" on \
  --set krameriusPublic.autoscaling.enabled=true --set krameriusPublic.affinity.type=soft
check_render "public autoscaling with explicitly allowed hard affinity renders" allowed \
  --set krameriusPublic.autoscaling.enabled=true --set krameriusPublic.autoscaling.allowHardAffinity=true
