#!/bin/sh
# Runs every detector in /detectors once and notifies on state changes only.
# Run by the detection CronJob.
#
# A detector is one SQL file returning zero rows when healthy and one row per
# affected entity otherwise, with the columns
#   detector, entity, severity, summary, value, threshold
# (detector, entity) is the identity; default.detections holds the latest state
# of each. Only ok -> firing and firing -> ok are announced, so a condition
# that lasts a day is one message and one resolution, not 288.
#
# Environment:
#   CH_HOST                       ClickHouse host
#   CLICKHOUSE_USER, CLICKHOUSE_PASSWORD
#                                 the read-only `detector` account (INSERT on
#                                 default.detections only); read by
#                                 `clickhouse client` itself, never in argv
#   WEBHOOK_URL                   Slack incoming webhook; empty = dry run, the
#                                 transitions are only logged
#   DETECTOR_PARAMS               --param_<name>=<value> thresholds for the queries
#
# No `set -e`: one broken detector is reported and the others still run.
set -u

readonly DETECTOR_DIR=${DETECTOR_DIR:-/detectors}
failed=0
crawler_failed=0

# DNS is outside SQL. Run this once before the SQL detectors, then let its
# bounded, forward-confirmed results decide which claims are safe to call fake.
if [ "${VERIFY_CRAWLERS:-}" = true ]; then
  if ! sh "$DETECTOR_DIR/crawler-verify.sh"; then
    echo "FAILED: crawler DNS verification"
    crawler_failed=1
    failed=1
  fi
fi

ch() {
  # Every query is bounded: with concurrencyPolicy Forbid, one hung query would
  # otherwise block every later run, and detection would stop without a sound.
  # shellcheck disable=SC2086 # DETECTOR_PARAMS is a list of separate arguments
  clickhouse client --host="$CH_HOST" --max_execution_time="${DETECTOR_QUERY_TIMEOUT:-60}" \
    ${DETECTOR_PARAMS:-} "$@"
}

# notify <FIRING|RESOLVED> <detector> <entity> <summary> <query file>
notify() {
  text=$(printf '*%s* `%s` %s\n%s\nRe-run: ```%s```' "$1" "$2" "$3" "$4" "$(cat "$5")")
  if [ -z "${WEBHOOK_URL:-}" ]; then
    echo "dry-run: $1 $2 $3: $4"
    return 0
  fi

  payload=$(mktemp)
  text_b64=$(printf '%s' "$text" | base64 | tr -d '\n')
  clickhouse client --host="$CH_HOST" --param_text="$text_b64" \
    --query "SELECT base64Decode({text:String}) AS text FORMAT JSONEachRow" >"$payload" || return 1
  wget -q -O /dev/null --header "Content-Type: application/json" \
    --post-file "$payload" "$WEBHOOK_URL"
  rc=$?
  rm -f "$payload"
  [ "$rc" -eq 0 ] && echo "notified: $1 $2 $3"
  return $rc
}

# run_detector <file> — evaluate, announce transitions, then record state
run_detector() {
  file=$1
  name=$(basename "$file" .sql)
  if [ "$name" = fake-crawler ] && [ "$crawler_failed" -ne 0 ]; then
    echo "SKIPPED: fake-crawler (DNS verification failed)"
    return 0
  fi
  query=$(cat "$file")
  current="current AS ($query)"
  previous="previous AS (SELECT entity, summary, first_seen FROM default.detections FINAL
    WHERE detector = {detector:String} AND state = 'firing')"

  transitions=$(ch --param_detector="$name" --query "
    WITH $current, $previous
    SELECT 'FIRING', entity, replaceAll(summary, '\t', ' ') FROM current
    WHERE entity NOT IN (SELECT entity FROM previous)
    UNION ALL
    SELECT 'RESOLVED', entity, replaceAll(summary, '\t', ' ') FROM previous
    WHERE entity NOT IN (SELECT entity FROM current)
    FORMAT TSVRaw") || return 1

  # SQL parameters are parsed as ClickHouse expressions, not literal strings.
  # Base64 keeps comments, quotes and newlines in the stored query unambiguous.
  query_b64=$(printf '%s' "$query" | base64 | tr -d '\n')
  ch --param_detector="$name" --param_query="$query_b64" --query "
    INSERT INTO default.detections
      (detector, entity, state, severity, summary, value, threshold, first_seen, evaluated_at, query)
    WITH $current, $previous
    SELECT c.detector, c.entity, 'firing', c.severity, c.summary, c.value, c.threshold,
           if(p.entity = '', now64(3), p.first_seen), now64(3), base64Decode({query:String})
    FROM current AS c LEFT JOIN previous AS p ON c.entity = p.entity" || return 1

  ch --param_detector="$name" --query "
    INSERT INTO default.detections
      (detector, entity, state, severity, summary, value, threshold, first_seen, evaluated_at, query)
    WITH $current
    SELECT detector, entity, 'ok', severity, summary, value, threshold, first_seen, now64(3), query
    FROM default.detections FINAL
    WHERE detector = {detector:String} AND state = 'firing'
      AND entity NOT IN (SELECT entity FROM current)" || return 1

  [ -n "$transitions" ] || return 0
  printf '%s\n' "$transitions" | while IFS="$(printf '\t')" read -r kind entity summary; do
    notify "$kind" "$name" "$entity" "$summary" "$file" || echo "notify failed: $kind $name $entity"
  done
}

for file in "$DETECTOR_DIR"/*.sql; do
  [ -e "$file" ] || continue
  if [ -n "${DETECTOR_FILTER:-}" ] && [ "$(basename "$file" .sql)" != "$DETECTOR_FILTER" ]; then
    continue
  fi
  run_detector "$file" || { echo "FAILED: $(basename "$file")"; failed=1; }
done

exit $failed
