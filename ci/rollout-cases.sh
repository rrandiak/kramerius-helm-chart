#!/usr/bin/env bash
# A config change must roll exactly the pods that read that config. Each case
# renders the maximal profile twice, with and without one --set, and compares
# the pod-template checksum annotations.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
failed=0

# checksum <annotation> [helm args...] — value of one checksum/<annotation> line
checksum() {
  local annotation="$1"
  shift
  helm template kramerius "$CHART_ROOT" \
      -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" "$@" |
    awk -v key="checksum/$annotation:" '$1 == key && !found { print $2; found = 1 }'
}

# expect_rollout <description> <annotation> <rolls|stays> <--set value>
expect_rollout() {
  local description="$1" annotation="$2" expected="$3" setting="$4"
  local before after outcome
  before="$(checksum "$annotation")"
  after="$(checksum "$annotation" --set "$setting")"

  if [[ -z "$before" ]]; then
    echo "FAIL $description: no checksum/$annotation annotation rendered"
    failed=1
    return
  fi

  outcome="stays"
  [[ "$before" != "$after" ]] && outcome="rolls"
  if [[ "$outcome" != "$expected" ]]; then
    echo "FAIL $description: checksum/$annotation $outcome, expected $expected"
    failed=1
    return
  fi

  echo "ok   $description"
}

readonly COLLECTOR_CHANGE="observability.otel.collector.decisionWait=11s"
expect_rollout "collector config change rolls the collector" \
  otel-collector-config rolls "$COLLECTOR_CHANGE"
expect_rollout "collector config change leaves ClickHouse alone" \
  clickhouse-config stays "$COLLECTOR_CHANGE"
expect_rollout "ClickHouse log level change rolls ClickHouse" \
  clickhouse-config rolls "observability.clickhouse.systemLogs.level=warning"

# Env from a Secret is read once at container start: every consumer must roll.
readonly PASSWORD_CHANGE="observability.clickhouse.password=rotated"
for annotation in clickhouse-config otel-collector-config hyperdx-credentials gateway-openresty; do
  expect_rollout "ClickHouse password rotation rolls $annotation" \
    "$annotation" rolls "$PASSWORD_CHANGE"
done

expect_rollout "routing kramerius-agents rolls the gateway" \
  gateway-openresty rolls "agents.enabled=false"
expect_rollout "a new library name renders the documents again" \
  gateway-openresty rolls "agents.libraryName=Other Library"
expect_rollout "the MCP server on or off changes the gateway's includes" \
  gateway-openresty rolls "agents.mcp.enabled=false"
expect_rollout "a new client token rolls kramerius-agents, which reads it at start" \
  agents rolls "agents.clientToken=rotated"
expect_rollout "a new client token rolls the gateway, whose render reads it too" \
  gateway-openresty rolls "agents.clientToken=rotated"
expect_rollout "a terms-of-service URL rolls the gateway" \
  gateway-openresty rolls "gateway.termsOfServiceUrl=https://example.org/other-terms"
expect_rollout "a terms-of-service URL rolls kramerius-agents, which links to it too" \
  agents rolls "gateway.termsOfServiceUrl=https://example.org/other-terms"

exit "$failed"
