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
  local -a extra_args=()
  shift
  if [[ "$annotation" == detection-config ]]; then
    extra_args=(--set observability.detection.enabled=true --set observability.detection.detectors.stalledProcess.enabled=true --set observability.detection.clickhousePassword=ci-detector --set observability.detection.processDatabasePassword=ci-process)
  elif [[ "$annotation" == blackbox-vector-config ]]; then
    extra_args=(--set observability.blackbox.enabled=true)
  fi
  helm template kramerius "$CHART_ROOT" \
      -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" \
      "${extra_args[@]}" "$@" |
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
for annotation in clickhouse-config otel-collector-config hyperdx-credentials gateway-openresty blackbox-vector-config; do
  expect_rollout "ClickHouse password rotation rolls $annotation" \
    "$annotation" rolls "$PASSWORD_CHANGE"
done

expect_rollout "routing kramerius-agents rolls the gateway" \
  gateway-openresty rolls "agents.enabled=false"
expect_rollout "a new library name renders the documents again" \
  gateway-openresty rolls "agents.libraryName=Other Library"
expect_rollout "the MCP server on or off changes the gateway's includes" \
  gateway-openresty rolls "agents.mcp.enabled=false"
expect_rollout "a detection threshold change rolls the detector" \
  detection-config rolls "observability.detection.detectors.errorBudgetBurn.burnRate1h=9"
expect_rollout "process detector password rotation rolls ClickHouse" \
  clickhouse-config rolls "observability.detection.processDatabasePassword=rotated"

sql_file="$CHART_ROOT/files/observability/detection/error-budget-burn.sql"
sql_backup="$(mktemp)"
cp "$sql_file" "$sql_backup"
trap 'cp "$sql_backup" "$sql_file"; rm -f "$sql_backup"' EXIT
before_sql="$(checksum detection-config)"
printf '\n-- rollout check mutation\n' >>"$sql_file"
after_sql="$(checksum detection-config)"
cp "$sql_backup" "$sql_file"
rm -f "$sql_backup"
trap - EXIT
if [[ -n "$before_sql" && "$before_sql" != "$after_sql" ]]; then
  echo "ok   detector SQL changes roll the detector"
else
  echo "FAIL detector SQL changes roll the detector: checksum did not change"
  failed=1
fi
expect_rollout "a new client token rolls kramerius-agents, which reads it at start" \
  agents rolls "agents.clientToken=rotated"
expect_rollout "a new client token rolls the gateway, whose render reads it too" \
  gateway-openresty rolls "agents.clientToken=rotated"
expect_rollout "a terms-of-service URL rolls the gateway" \
  gateway-openresty rolls "gateway.termsOfServiceUrl=https://example.org/other-terms"
expect_rollout "a terms-of-service URL rolls kramerius-agents, which links to it too" \
  agents rolls "gateway.termsOfServiceUrl=https://example.org/other-terms"

geoip_script="$CHART_ROOT/files/observability/download-geoip.sh"
geoip_backup="$(mktemp)"
cp "$geoip_script" "$geoip_backup"
trap 'cp "$geoip_backup" "$geoip_script"; rm -f "$geoip_backup"' EXIT
before_geoip="$(checksum gateway-openresty)"
printf '\n# rollout check mutation\n' >>"$geoip_script"
after_geoip="$(checksum gateway-openresty)"
cp "$geoip_backup" "$geoip_script"
rm -f "$geoip_backup"
trap - EXIT
if [[ -n "$before_geoip" && "$before_geoip" != "$after_geoip" ]]; then
  echo "ok   GeoIP download config changes roll the gateway"
else
  echo "FAIL GeoIP download config changes roll the gateway: checksum did not change"
  failed=1
fi

# A checksum that hashes rendered metadata changes with the helm.sh/chart label, so every
# release restarted ClickHouse and the collector. A version bump alone must roll nothing.
all_checksums() {
  helm template kramerius "$1" -f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml" |
    awk '$1 ~ /^checksum\// { print $1, $2 }' | sort
}
bumped_chart="$(mktemp -d)"
cp -r "$CHART_ROOT/." "$bumped_chart/"
sed -i 's/^version: .*/version: 99.0.0/' "$bumped_chart/Chart.yaml"
if diff <(all_checksums "$CHART_ROOT") <(all_checksums "$bumped_chart") >"$bumped_chart.diff"; then
  echo "ok   a chart version bump alone rolls no pod"
else
  echo "FAIL a chart version bump alone rolls pods: $(grep -c '^>' "$bumped_chart.diff") checksum(s) changed"
  failed=1
fi
rm -rf "$bumped_chart" "$bumped_chart.diff"

exit "$failed"
