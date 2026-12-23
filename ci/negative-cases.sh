#!/usr/bin/env bash
# Renders that MUST fail, each with the message an operator needs to see.
# A required value that silently renders a broken manifest is worse than an
# error, so these guard the `fail` calls themselves.
set -euo pipefail

readonly CHART_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
failed=0

# expect_failure <description> <expected message fragment> <helm args...>
expect_failure() {
  local description="$1" expected="$2"
  shift 2

  local output
  if output="$(helm template kramerius "$CHART_ROOT" "$@" 2>&1 >/dev/null)"; then
    echo "FAIL $description: rendered, expected an error"
    failed=1
    return
  fi

  if [[ "$output" != *"$expected"* ]]; then
    echo "FAIL $description: wrong error: ${output:0:300}"
    failed=1
    return
  fi

  echo "ok   $description"
}

readonly MAXIMAL=(-f "$CHART_ROOT/values.maximal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml")
readonly MINIMAL=(-f "$CHART_ROOT/values.minimal.yaml" -f "$CHART_ROOT/ci/values.ci.yaml")

expect_failure "mcp without authToken" "observability.mcp.authToken is required" \
  "${MAXIMAL[@]}" --set observability.mcp.authToken=
expect_failure "detection without a ClickHouse password" \
  "observability.detection.clickhousePassword is required" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=
expect_failure "header cohort requires a positive IP threshold" \
  "observability.detection.detectors.headerCohort.minIps must be greater than zero" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci --set observability.detection.detectors.headerCohort.minIps=0
expect_failure "header cohort cookie percentage is bounded" \
  "observability.detection.detectors.headerCohort.maxCookiePct must be between 0 and 100" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci --set observability.detection.detectors.headerCohort.maxCookiePct=101
expect_failure "foreign fleet requires a positive IP threshold" \
  "observability.detection.detectors.foreignFleet.minIps must be greater than zero" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci --set observability.detection.detectors.foreignFleet.minIps=0
expect_failure "foreign fleet local percentage is bounded" \
  "observability.detection.detectors.foreignFleet.maxLocalPct must be between 0 and 100" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci --set observability.detection.detectors.foreignFleet.maxLocalPct=101
expect_failure "foreign fleet needs local countries" \
  "observability.detection.detectors.foreignFleet.localCountries must be a non-empty list" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci --set 'observability.detection.detectors.foreignFleet.localCountries=null'
expect_failure "foreign fleet language codes are plain codes" \
  "observability.detection.detectors.foreignFleet.localLanguages entries must be 2-3 letter codes" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci --set 'observability.detection.detectors.foreignFleet.localLanguages={cs;x}'
expect_failure "fake crawler lookup cap is positive" \
  "observability.detection.detectors.fakeCrawler.maxLookups must be greater than zero" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci --set observability.detection.detectors.fakeCrawler.maxLookups=0
expect_failure "blackbox detector requires ingestion" \
  "observability.detection.detectors.blackbox.enabled requires observability.blackbox.enabled" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci --set observability.detection.detectors.blackbox.enabled=true
expect_failure "blackbox ingestion requires a source" \
  "observability.blackbox.sources must contain at least one source" \
  "${MAXIMAL[@]}" --set observability.blackbox.enabled=true --set-json 'observability.blackbox.sources=[]'
expect_failure "blackbox source URL must be HTTP(S)" \
  "observability.blackbox.sources[].url must be an http(s) URL with a path" \
  "${MAXIMAL[@]}" --set observability.blackbox.enabled=true --set observability.blackbox.sources[0].name=dk --set observability.blackbox.sources[0].url=ftp://example.org/measurements
expect_failure "stalled-process detection without a PostgreSQL credential" \
  "observability.detection.processDatabasePassword or observability.detection.processDatabaseExistingSecret is required" \
  "${MAXIMAL[@]}" --set observability.detection.enabled=true --set observability.detection.clickhousePassword=ci-detector --set observability.detection.detectors.stalledProcess.enabled=true --set observability.detection.processDatabasePassword= --set observability.detection.processDatabaseExistingSecret=
expect_failure "observability without a ClickHouse password" \
  "observability.clickhouse.password is required" \
  "${MAXIMAL[@]}" --set observability.clickhouse.password=
expect_failure "observability without a HyperDX apiKey" "observability.hyperdx.apiKey is required" \
  "${MAXIMAL[@]}" --set observability.hyperdx.apiKey=
expect_failure "ClickHouse backup without a URL" "observability.clickhouse.backup.url is required" \
  "${MAXIMAL[@]}" --set observability.clickhouse.backup.enabled=true --set observability.clickhouse.backup.url=
expect_failure "ClickHouse backup without S3 credentials" "observability.clickhouse.backup.accessKeyId and secretAccessKey are required" \
  "${MAXIMAL[@]}" --set observability.clickhouse.backup.enabled=true --set observability.clickhouse.backup.url=https://s3.example.org/bucket/ch
expect_failure "kramerius-public with the old default Tomcat password" \
  "krameriusPublic.env.TOMCAT_PASSWORD is required" \
  "${MINIMAL[@]}" --set krameriusPublic.env.TOMCAT_PASSWORD=changeme
expect_failure "kramerius-public autoscaling with hard affinity" \
  "krameriusPublic.autoscaling.allowHardAffinity must be true" \
  "${MINIMAL[@]}" --set krameriusPublic.autoscaling.enabled=true
expect_failure "kramerius-public autoscaling without readiness" \
  "krameriusPublic.readinessProbe is required" \
  "${MINIMAL[@]}" --set krameriusPublic.autoscaling.enabled=true \
  --set krameriusPublic.affinity.type=soft --set krameriusPublic.readinessProbe=null
expect_failure "kramerius-curator without a Tomcat password" \
  "krameriusCurator.env.TOMCAT_PASSWORD is required" \
  "${MINIMAL[@]}" --set krameriusCurator.env.TOMCAT_PASSWORD=

expect_failure "removed gateway.rateLimits is rejected, not ignored" "gateway.rateLimits was removed" \
  "${MINIMAL[@]}" --set 'gateway.rateLimits[0].pathPrefix=/'
expect_failure "removed Vector buffer storage is rejected" "observability.vector.buffer.storage was removed" \
  "${MAXIMAL[@]}" --set observability.vector.buffer.storage.size=1Gi
expect_failure "removed GeoIP downloader image is rejected" "observability.vector.geoip.image was removed" \
  "${MAXIMAL[@]}" --set observability.vector.geoip.image.repository=alpine
expect_failure "removed GeoIP updater schedule is rejected" "observability.vector.geoip.updater.schedule was removed" \
  "${MAXIMAL[@]}" --set observability.vector.geoip.updater.schedule='0 4 5 * *'

expect_failure "exposed mcp without a TLS secret" "networking.mcp.tlsSecretName is required" \
  "${MAXIMAL[@]}" --set networking.mcp.tlsSecretName=
expect_failure "policy store conflicts with the rollback management client" \
  "gateway.policyStore.enabled and gateway.managementClient.enabled cannot both be true" \
  "${MINIMAL[@]}" --set gateway.policyStore.enabled=true --set gateway.managementClient.enabled=true
expect_failure "policy publisher interval must be positive" \
  "gateway.policyStore.publishIntervalSeconds must be at least 1" \
  "${MINIMAL[@]}" --set gateway.policyStore.enabled=true --set gateway.policyStore.publishIntervalSeconds=0
expect_failure "auto-ban requires the policy store" \
  "gateway.autoBan.enabled requires gateway.policyStore.enabled" \
  "${MINIMAL[@]}" --set gateway.managementClient.enabled=false --set gateway.autoBan.enabled=true
expect_failure "auto-ban requires its detector credential" \
  "gateway.autoBan.password is required" \
  "${MINIMAL[@]}" --set gateway.managementClient.enabled=false --set gateway.policyStore.enabled=true \
  --set gateway.autoBan.enabled=true --set observability.enabled=true --set observability.detection.enabled=true \
  --set observability.detection.clickhousePassword=ci --set gateway.autoBan.password=
expect_failure "auto-ban rejects an unknown mode" \
  "gateway.autoBan.mode must be dryrun or enforce" \
  "${MINIMAL[@]}" --set gateway.managementClient.enabled=false --set gateway.policyStore.enabled=true \
  --set gateway.autoBan.enabled=true --set gateway.autoBan.password=ci --set gateway.autoBan.mode=fast \
  --set observability.enabled=true --set observability.detection.enabled=true \
  --set observability.detection.clickhousePassword=ci
expect_failure "fleet trigger requires its detector" \
  "gateway.autoBan.triggers.fleet.enabled requires observability.detection.detectors.foreignFleet.enabled" \
  "${MINIMAL[@]}" --set gateway.managementClient.enabled=false --set gateway.policyStore.enabled=true \
  --set gateway.autoBan.enabled=true --set gateway.autoBan.password=ci --set gateway.autoBan.triggers.fleet.enabled=true \
  --set observability.enabled=true --set observability.detection.enabled=true \
  --set observability.detection.clickhousePassword=ci --set observability.detection.detectors.foreignFleet.enabled=false
expect_failure "Slack route requires its host" "networking.slack.host is required" \
  "${MINIMAL[@]}" --set gateway.policyStore.enabled=true --set gateway.slack.enabled=true \
  --set gateway.slack.signingSecret=ci --set networking.slack.tlsSecretName=slack-tls
expect_failure "Slack route requires a signing secret" \
  "gateway.slack.signingSecret or gateway.slack.existingSecret is required" \
  "${MINIMAL[@]}" --set gateway.policyStore.enabled=true --set gateway.slack.enabled=true \
  --set networking.slack.host=slack.example.org --set networking.slack.tlsSecretName=slack-tls

expect_failure "agents without a library name" "agents.libraryName is required" \
  "${MAXIMAL[@]}" --set agents.libraryName=
expect_failure "NetworkPolicies without an ingress namespace selector" \
  "networkPolicies.ingressController.namespaceSelector must not be empty" \
  "${MAXIMAL[@]}" --set networkPolicies.enabled=true
expect_failure "agents with an API URL Kramerius does not serve" \
  "agents.krameriusApiUrl must end with /api/client/v7.0" \
  "${MAXIMAL[@]}" --set agents.krameriusApiUrl=https://example.org/search
expect_failure "agents calling a Kramerius URL it does not serve" \
  "agents.krameriusUpstreamUrl must end with /api/client/v7.0" \
  "${MAXIMAL[@]}" --set agents.krameriusUpstreamUrl=http://kramerius-public:8080/search
expect_failure "a terms URL that would break the Link header" \
  "gateway.termsOfServiceUrl must be an http(s) URL" \
  "${MAXIMAL[@]}" --set 'gateway.termsOfServiceUrl=https://example.org/a>b'
expect_failure "a credential in the access log" \
  '"authorization" carries credentials and is never logged' \
  "${MINIMAL[@]}" --set 'gateway.accessLog.extraHeaders={Authorization}'
expect_failure "a header name nginx cannot turn into a variable" \
  '"x_bad" is not a header name' \
  "${MINIMAL[@]}" --set 'gateway.accessLog.extraHeaders={x_bad}'
expect_failure "anonymization cannot clear the detector window" \
  "observability.clickhouse.anonymizeAfterDays must be 0 or at least 1" \
  "${MAXIMAL[@]}" --set observability.clickhouse.anonymizeAfterDays=0.5
expect_failure "a shared log claim without its name" \
  "krameriusPublic.tomcatLogs.existingClaim is required when type is existingClaim" \
  "${MINIMAL[@]}" --set krameriusPublic.tomcatLogs.type=existingClaim
expect_failure "a log storage type the chart does not render" \
  'workersDefaults.processLogs.type must be pvc, nfs or existingClaim, got "hostPath"' \
  "${MINIMAL[@]}" --set workersDefaults.processLogs.type=hostPath

exit "$failed"
