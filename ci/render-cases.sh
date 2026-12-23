#!/usr/bin/env bash
# Renders value combinations no profile exercises and asserts on the resulting
# structure. Each case is a regression a profile render alone would not catch.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly STANDARD=(-f "$CHART_ROOT/values.standard.yaml" -f "$CHART_ROOT/ci/values.ci.yaml")
readonly WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
failed=0

# check_render <case> <helm args...>: render, reject dangling mounts, then run
# the named assertion block in the Python below against the manifest.
check_render() {
  local case="$1"
  shift
  local manifest="$WORK/$case.yaml"

  if ! helm template kramerius "$CHART_ROOT" "$@" >"$manifest" 2>"$manifest.err"; then
    echo "FAIL $case: helm template failed: $(head -c 400 "$manifest.err")"
    failed=1
    return
  fi

  if ! python3 "$CHART_ROOT/ci/manifests.py" mounts "$manifest"; then
    echo "FAIL $case: dangling volumeMount"
    failed=1
    return
  fi

  if ! python3 - "$case" "$manifest" <<'PY'; then
import re
import sys

import yaml

case, manifest = sys.argv[1], sys.argv[2]
docs = [d for d in yaml.safe_load_all(open(manifest)) if d]


def find(kind, name):
    return next((d for d in docs if d.get("kind") == kind and d["metadata"]["name"] == name), None)


def log_volume(workload, volume_name, mount_path):
    pod = workload["spec"]["template"]["spec"]
    volume = next(v for v in pod["volumes"] if v["name"] == volume_name)
    mount = next(
        m for c in pod["containers"] for m in c.get("volumeMounts", []) if m["mountPath"] == mount_path
    )
    claims = [t["metadata"]["name"] for t in workload["spec"].get("volumeClaimTemplates") or []]
    return volume, mount, claims


if case == "tomcat-logs-existing-claim":
    shared = {
        "kramerius-public": "kramerius-public-tomcat-logs",
        "kramerius-curator": "kramerius-curator-tomcat-logs",
        "process-manager": "process-manager-tomcat-logs",
        "worker-curator": "worker-tomcat-logs",
    }
    for workload_name, volume_name in shared.items():
        volume, mount, claims = log_volume(find("StatefulSet", workload_name), volume_name, "/usr/local/tomcat/logs")
        assert volume["persistentVolumeClaim"]["claimName"] == "shared-logs", f"{workload_name}: wrong claim"
        assert mount.get("subPathExpr") == "$(POD_NAME)", f"{workload_name}: replicas would share one log directory"
        assert volume_name not in claims, f"{workload_name}: also renders a per-pod claim"

    volume, mount, _ = log_volume(find("StatefulSet", "worker-curator"), "worker-process-logs", "/root/.processplatform")
    assert volume["persistentVolumeClaim"]["claimName"] == "shared-process-logs", "worker process logs: wrong claim"
    assert "subPathExpr" not in mount, "worker process logs already write per-pod subdirectories"
elif case == "policy-database-provisioned":
    assert find("Cluster", "gateway-db"), "gateway-db must exist before the gw:state import"
    assert not find("Deployment", "gateway-policy-service"), "the publisher must not run before the import"
    lua = find("ConfigMap", "gateway-openresty-lua")["data"]["ratelimit_config.lua"]
    assert "policy_store = false" in lua, "the gateway must keep reading gw:state until the cutover"
elif case == "session-affinity-disabled":
    lua = find("ConfigMap", "gateway-openresty-lua")["data"]["ratelimit_config.lua"]
    affinity = lua.split("session_affinity = {", 1)[1]
    assert re.search(r"^\s*enabled\s*=\s*false,", affinity, re.M), "gateway.sessionAffinity.enabled=false must reach the balancer"
elif case == "stalled-process-disabled":
    detection = find("ConfigMap", "detection")
    assert detection, "detection must render"
    assert "stalled-process.sql" not in detection["data"], "a disabled detector must not be shipped"
elif case == "clickhouse-views-without-exchange":
    sql = find("ConfigMap", "clickhouse-maintenance")["data"]
    replaced = sorted(key for key, body in sql.items() if "CREATE OR REPLACE" in body)
    # CREATE OR REPLACE swaps via renameat2(RENAME_EXCHANGE), which NFS volumes reject.
    assert not replaced, f"CREATE OR REPLACE fails on NFS-backed ClickHouse: {replaced}"
    views = sum(body.count("CREATE VIEW") for body in sql.values())
    drops = sum(body.count("DROP VIEW IF EXISTS") for body in sql.values())
    assert views and views == drops, f"{views} CREATE VIEW, {drops} DROP VIEW IF EXISTS"
elif case in ("gateway-autoban-role-provisioned", "gateway-autoban-role-enabled"):
    # The CNPG owner of gateway-db is no superuser, so gwctl migrate cannot create the
    # role; CNPG must, whenever the database exists.
    roles = find("Cluster", "gateway-db")["spec"]["managed"]["roles"]
    role = next(r for r in roles if r["name"] == "gateway_autoban")
    for attribute in ("superuser", "createdb", "createrole", "replication", "bypassrls", "inherit"):
        assert role[attribute] is False, f"gateway_autoban must not have {attribute}"
    login = find("Secret", "gateway-autoban-login")
    if case == "gateway-autoban-role-provisioned":
        assert role["login"] is False, "no login while auto-ban is off"
        assert "passwordSecret" not in role
        assert login is None, "no login Secret while auto-ban is off"
    else:
        assert role["login"] is True
        assert role["passwordSecret"] == {"name": "gateway-autoban-login"}
        assert login["type"] == "kubernetes.io/basic-auth", "CNPG reads username and password"
        assert login["stringData"]["username"] == "gateway_autoban", "CNPG rejects a mismatched username"
        app = find("Secret", "gateway-autoban")["stringData"]["password"]
        assert login["stringData"]["password"] == app, "CNPG and the CronJob must use one password"
        # The policy image is usually private; the CronJob pulls it on any node.
        pod = find("CronJob", "autoban")["spec"]["jobTemplate"]["spec"]["template"]["spec"]
        assert pod.get("imagePullSecrets") == [{"name": "registry-pull-secret"}], \
            "autoban must pull the policy image with gateway.image.policy.pullSecret"
else:
    raise SystemExit(f"unknown case {case}")
PY
    echo "FAIL $case"
    failed=1
    return
  fi

  echo "ok   $case"
}

check_render tomcat-logs-existing-claim "${STANDARD[@]}" \
  --set krameriusPublic.tomcatLogs.type=existingClaim \
  --set krameriusPublic.tomcatLogs.existingClaim=shared-logs \
  --set krameriusCurator.tomcatLogs.type=existingClaim \
  --set krameriusCurator.tomcatLogs.existingClaim=shared-logs \
  --set processManager.tomcatLogs.type=existingClaim \
  --set processManager.tomcatLogs.existingClaim=shared-logs \
  --set workersDefaults.tomcatLogs.type=existingClaim \
  --set workersDefaults.tomcatLogs.existingClaim=shared-logs \
  --set workersDefaults.processLogs.type=existingClaim \
  --set workersDefaults.processLogs.existingClaim=shared-process-logs

check_render policy-database-provisioned "${STANDARD[@]}" \
  --set gateway.policyStore.database.provision=true

check_render session-affinity-disabled "${STANDARD[@]}" \
  --set gateway.sessionAffinity.enabled=false

# Budgets of a disabled detector are not validated: turning it off must not
# require valid values for it.
check_render stalled-process-disabled \
  -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set observability.detection.enabled=true \
  --set observability.detection.clickhousePassword=ci-detector \
  --set observability.detection.detectors.stalledProcess.enabled=false \
  --set observability.detection.detectors.stalledProcess.maxRunningMinutes.default=0

# Every view the maintenance hook can render, so none slips back to CREATE OR REPLACE.
check_render clickhouse-views-without-exchange \
  -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set observability.otel.signals.logs.enabled=true \
  --set observability.blackbox.enabled=true

check_render gateway-autoban-role-provisioned "${STANDARD[@]}" \
  --set gateway.policyStore.database.provision=true

check_render gateway-autoban-role-enabled \
  -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml"

exit "$failed"
