#!/usr/bin/env bash
set -euo pipefail

CHART_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RUN_DIR="$CHART_ROOT/.run/smoke"
KIND_BIN="$CHART_ROOT/.run/bin/kind"
KIND_VERSION="v0.27.0"
NODE_IMAGE="kindest/node:v1.31.4"
readonly CURL_IMAGE="curlimages/curl:8.11.1"
GATEWAY_API_VERSION="v1.2.1"
CNPG_VERSION="v1.25.0"
CLUSTER="khc-smoke-$$"
STATS_FILE="$RUN_DIR/docker-stats.log"
mkdir -p "$RUN_DIR" "$(dirname "$KIND_BIN")"

if ! command -v kind >/dev/null 2>&1; then
  if [[ ! -x "$KIND_BIN" ]]; then
    curl -fsSL "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-amd64" -o "$KIND_BIN"
    chmod 0755 "$KIND_BIN"
  fi
  KIND_BIN="$KIND_BIN"
else
  KIND_BIN="$(command -v kind)"
fi
"$KIND_BIN" version

export KUBECONFIG="$RUN_DIR/kubeconfig"
cleanup() {
  if [[ -n "${STATS_PID:-}" ]]; then
    kill "$STATS_PID" >/dev/null 2>&1 || true
    wait "$STATS_PID" >/dev/null 2>&1 || true
  fi
  "$KIND_BIN" delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'status=$?; echo "FAIL smoke: line ${LINENO} (exit ${status})" >&2; exit "$status"' ERR

sample_memory() {
  "${DOCKER:-docker}" stats --no-stream --format 'docker stats {{.Name}} {{.MemUsage}}' \
    "$CLUSTER-control-plane" | tee -a "$STATS_FILE"
}

"$KIND_BIN" create cluster --name "$CLUSTER" --image "$NODE_IMAGE" --kubeconfig "$KUBECONFIG" --wait 90s
sample_memory
node_image_bytes="$("${DOCKER:-docker}" image inspect "$NODE_IMAGE" --format '{{.Size}}')"
python3 -c 'import sys; print(f"kind node image (unpacked): {int(sys.argv[1]) / 1024**2:.1f} MiB")' "$node_image_bytes"
kubectl apply -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
kubectl apply -f "https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/${CNPG_VERSION}/config/crd/bases/postgresql.cnpg.io_clusters.yaml"
kubectl wait --for=condition=Established --timeout=120s crd/gateways.gateway.networking.k8s.io crd/httproutes.gateway.networking.k8s.io crd/clusters.postgresql.cnpg.io
echo "ok   smoke cluster and pinned CRDs"

for profile in minimal standard cdk maximal; do
  for mode in ingress gatewayApi; do
    mode_name="${mode,,}"
    release="smoke-${profile}-${mode_name}"
    dry_namespace="smoke-${profile}-${mode_name}"
    kubectl create namespace "$dry_namespace" >/dev/null
    kubectl label namespace "$dry_namespace" app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
    kubectl annotate namespace "$dry_namespace" \
      "meta.helm.sh/release-name=$release" "meta.helm.sh/release-namespace=$dry_namespace" --overwrite >/dev/null
    helm install "$release" "$CHART_ROOT" --dry-run=server --namespace "$dry_namespace" \
      -f "$CHART_ROOT/values.${profile}.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" \
      --set namespace="$dry_namespace" --set networking.mode="$mode" >/dev/null
    echo "ok   server dry-run ${profile} / ${mode}"
  done
done

rendered="$RUN_DIR/observability.yaml"
kubectl create namespace smoke --dry-run=client -o yaml | kubectl apply -f - >/dev/null
helm template smoke "$CHART_ROOT" --namespace smoke -f "$CHART_ROOT/ci/values.ci.yaml" \
  -f "$CHART_ROOT/ci/smoke/values.observability.yaml" > "$rendered"
python3 "$CHART_ROOT/ci/manifests.py" select "$rendered" "$RUN_DIR/observability-selected.yaml" >/dev/null
kubectl apply --server-side --field-manager=khc-smoke -f "$RUN_DIR/observability-selected.yaml"
sample_memory
echo "ok   apply observability subset and discovered dependencies"

kubectl wait -n smoke --for=condition=Ready pod -l app.kubernetes.io/name=clickhouse --timeout=240s
sample_memory
echo "ok   ClickHouse Ready"
python3 "$CHART_ROOT/ci/manifests.py" select "$rendered" "$RUN_DIR/maintenance.yaml" --maintenance >/dev/null
kubectl apply --server-side --field-manager=khc-smoke -f "$RUN_DIR/maintenance.yaml"
kubectl wait -n smoke --for=condition=complete job/clickhouse-maintenance --timeout=360s
echo "ok   clickhouse-maintenance Complete"
for name in otel-collector hyperdx mcp-clickhouse; do
  kubectl rollout status -n smoke "deployment/$name" --timeout=240s
  echo "ok   ${name} Ready"
done
sample_memory

kubectl apply --server-side --field-manager=khc-smoke -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: mcp-smoke-curl
  namespace: smoke
  labels:
    app.kubernetes.io/name: mcp-smoke-curl
spec:
  restartPolicy: Never
  containers:
    - name: curl
      image: $CURL_IMAGE
      command: ["sh", "-c", "sleep 3600"]
      env:
        - name: MCP_TOKEN
          valueFrom:
            secretKeyRef:
              name: mcp-clickhouse
              key: auth-token
YAML
kubectl wait -n smoke --for=condition=Ready pod/mcp-smoke-curl --timeout=120s

mcp_post() {
  local payload="$1"
  kubectl exec -n smoke mcp-smoke-curl -- sh -c \
    'curl -fsS -D /tmp/headers -o /tmp/body -H "Authorization: Bearer $MCP_TOKEN" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d "$1" http://mcp-clickhouse.smoke.svc.cluster.local:8000/mcp && cat /tmp/headers && printf "\\nBODY\\n" && cat /tmp/body' sh "$payload"
}

initialize='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"khc-smoke","version":"1.0"}}}'
initialize_response="$(mcp_post "$initialize")"
session_id="$(printf '%s\n' "$initialize_response" | awk 'BEGIN{IGNORECASE=1} /^Mcp-Session-Id:/ {gsub("\r", ""); print $2}')"
if [[ -n "$session_id" ]]; then
  kubectl exec -n smoke mcp-smoke-curl -- sh -c \
    'curl -fsS -D /tmp/headers -o /tmp/body -H "Authorization: Bearer $MCP_TOKEN" -H "Mcp-Session-Id: $1" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d "$2" http://mcp-clickhouse.smoke.svc.cluster.local:8000/mcp && cat /tmp/headers && printf "\\nBODY\\n" && cat /tmp/body' sh "$session_id" '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null
fi
if [[ -n "$session_id" ]]; then
  tools_response="$(kubectl exec -n smoke mcp-smoke-curl -- sh -c 'curl -fsS -D /tmp/headers -o /tmp/body -H "Authorization: Bearer $MCP_TOKEN" -H "Mcp-Session-Id: $1" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d "$2" http://mcp-clickhouse.smoke.svc.cluster.local:8000/mcp && cat /tmp/headers && printf "\\nBODY\\n" && cat /tmp/body' sh "$session_id" '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')"
else
  tools_response="$(mcp_post '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')"
fi
printf '%s' "$tools_response" | python3 -c 'import json,sys; s=sys.stdin.read().split("BODY\n",1)[-1]; d=json.loads(next(x[6:] for x in s.splitlines() if x.startswith("data: ")) if "data: " in s else s); assert any(t.get("name")=="run_query" for t in d.get("result",{}).get("tools",[])), d'
echo "ok   MCP initialize and tools/list includes run_query"

query='{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run_query","arguments":{"query":"SELECT count() FROM default.schema_notes"}}}'
if [[ -n "$session_id" ]]; then
  query_response="$(kubectl exec -n smoke mcp-smoke-curl -- sh -c 'curl -fsS -D /tmp/headers -o /tmp/body -H "Authorization: Bearer $MCP_TOKEN" -H "Mcp-Session-Id: $1" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d "$2" http://mcp-clickhouse.smoke.svc.cluster.local:8000/mcp && cat /tmp/headers && printf "\\nBODY\\n" && cat /tmp/body' sh "$session_id" "$query")"
else
  query_response="$(mcp_post "$query")"
fi
printf '%s' "$query_response" | python3 -c 'import json,re,sys; s=sys.stdin.read().split("BODY\n",1)[-1]; d=json.loads(next(x[6:] for x in s.splitlines() if x.startswith("data: ")) if "data: " in s else s); result=d.get("result",{}); content=" ".join(str(x.get("text","")) for x in result.get("content",[]) if isinstance(x,dict)); numbers=[int(n) for n in re.findall(r"\b\d+\b",content)]; assert any(n>0 for n in numbers), d'
echo "ok   MCP run_query schema_notes count > 0"

kubectl get events -n smoke -o json | python3 -c 'import json,re,sys; events=json.load(sys.stdin)["items"]; sizes={}; [(sizes.setdefault(match.group(1),int(match.group(2)))) for event in events if (match:=re.search(r"Successfully pulled image \"([^\"]+)\".*Image size: (\d+) bytes",event.get("message","")))]; assert sizes, "no image pull sizes found in smoke events"; [print(f"pulled image (unpacked): {image} {size / 1024**2:.1f} MiB") for image,size in sizes.items()]; print(f"total workload image size (unpacked): {sum(sizes.values()) / 1024**3:.2f} GiB")'

kubectl delete pod -n smoke mcp-smoke-curl --wait=false >/dev/null
sample_memory
echo "ok   observability smoke complete"
