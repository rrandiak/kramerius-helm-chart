#!/usr/bin/env bash
# Guards NetworkPolicy selectors against rendered workload labels so label drift
# cannot silently cut off a client or widen access to unrelated pods.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly MANIFEST="$(mktemp)"
trap 'rm -f "$MANIFEST"' EXIT

helm template kramerius "$CHART_ROOT" -f "$CHART_ROOT/values.maximal.yaml" \
  -f "$CHART_ROOT/ci/values.ci.yaml" \
  --set networkPolicies.enabled=true \
  --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci \
  --set gateway.managementClient.enabled=false \
  --set gateway.policyStore.enabled=true --set gateway.autoBan.enabled=true --set gateway.autoBan.password=ci \
  --set observability.clickhouse.backup.enabled=true --set observability.clickhouse.backup.url=https://s3.example.org/b --set observability.clickhouse.backup.accessKeyId=ci --set observability.clickhouse.backup.secretAccessKey=ci \
  --set observability.blackbox.enabled=true \
  --set 'networkPolicies.ingressController.namespaceSelector.matchLabels.kubernetes\.io/metadata\.name=ingress-nginx' \
  >"$MANIFEST"

python3 - "$MANIFEST" <<'PY'
import sys
import yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
policies = {d["metadata"]["name"]: d["spec"] for d in docs if d.get("kind") == "NetworkPolicy"}
pods = {}
for d in docs:
    kind, spec = d.get("kind"), d.get("spec", {})
    if kind in ("Deployment", "StatefulSet", "Job"):
        labels = spec.get("template", {}).get("metadata", {}).get("labels", {})
    elif kind == "CronJob":
        labels = spec.get("jobTemplate", {}).get("spec", {}).get("template", {}).get("metadata", {}).get("labels", {})
    else:
        continue
    if labels:
        pods[d["metadata"]["name"]] = labels

def matches(selector, labels):
    if not all(labels.get(k) == v for k, v in (selector or {}).get("matchLabels", {}).items()):
        return False
    for expr in (selector or {}).get("matchExpressions", []):
        key, op, vals = expr["key"], expr["operator"], expr.get("values", [])
        present = key in labels
        if op == "In" and (not present or labels[key] not in vals): return False
        if op == "NotIn" and present and labels[key] in vals: return False
        if op == "Exists" and not present: return False
        if op == "DoesNotExist" and present: return False
    return True

rules = {
    "clickhouse-ingress": ("clickhouse", ["gateway-openresty", "blackbox-vector", "otel-collector", "hyperdx", "mcp-clickhouse", "clickhouse-maintenance", "deploy-marker", "detection", "autoban", "clickhouse-backup"]),
    "gateway-redis-ingress": ("gateway-redis", ["gateway-openresty", "gateway-policy-service" if "gateway-policy-service" in pods else "gateway-management-client"]),
    "mongodb-ingress": ("mongodb", ["hyperdx"]),
    "hyperdx-ingress": ("hyperdx", []),
    "mcp-clickhouse-ingress": ("mcp-clickhouse", []),
    "kramerius-agents-ingress": ("kramerius-agents", ["gateway-openresty"]),
}
errors = []
all_pods = sorted(pods.items())
for name, (target, clients) in rules.items():
    if name not in policies:
        errors.append(f"missing {name}")
        continue
    spec = policies[name]
    if target not in pods:
        errors.append(f"{name}: missing target {target} in rendered workloads")
        continue
    target_ok = matches(spec.get("podSelector"), pods[target])
    if not target_ok:
        errors.append(f"{name}: podSelector does not match rendered target {target}")
    else:
        print(f"ok   {name}: target selector matches {target}")
    allowed = [peer.get("podSelector", {}) for rule in spec.get("ingress", []) for peer in rule.get("from", []) if "podSelector" in peer]
    allow_ok = True
    for client in clients:
        if client not in pods:
            errors.append(f"{name}: missing expected client {client} in rendered workloads")
            allow_ok = False
        elif not any(matches(selector, pods[client]) for selector in allowed):
            errors.append(f"{name}: does not allow rendered client {client}")
            allow_ok = False
    if allow_ok:
        print(f"ok   {name}: allowed clients match rendered pod labels")

    # A namespaceSelector-only peer targets pods outside this release's namespace.
    # Check local pods only against peers that can select local pods.
    local_allowed = [
        peer.get("podSelector", {})
        for rule in spec.get("ingress", [])
        for peer in rule.get("from", [])
        if "podSelector" in peer and "namespaceSelector" not in peer
    ]
    unexpected = [
        pod_name for pod_name, labels in all_pods
        if pod_name not in clients and any(matches(selector, labels) for selector in local_allowed)
    ]
    if unexpected:
        errors.append(f"{name}: unexpected rendered pods are allowed: {', '.join(unexpected)}")
    else:
        print(f"ok   {name}: no other rendered pod is allowed")
for error in errors: print(f"FAIL {error}")
if errors: raise SystemExit(1)
PY
