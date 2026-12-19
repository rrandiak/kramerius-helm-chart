#!/bin/sh
# Brings everything the chart owns inside ClickHouse up to date: schema, curated
# views, the read-only mcp user and table retention. Run by the
# clickhouse-maintenance hook Job on every install and upgrade.
#
# Every step is idempotent, so the same run serves a fresh install and an
# upgrade: missing objects are created, changed ones are replaced, unchanged
# ones are left alone.
#
# Environment:
#   CH_HOST                       ClickHouse host
#   CLICKHOUSE_USER, CLICKHOUSE_PASSWORD
#                                 admin credentials; read by `clickhouse client`
#                                 itself, so they never appear in argv
#   RETENTION_ACCESS_LOGS, RETENTION_TRACES, RETENTION_LOGS, RETENTION_METRICS, RETENTION_BLACKBOX
#                                 days; 0 removes the TTL
#   ANONYMIZE_AFTER_DAYS          0 disables, otherwise clears raw IP columns
#   WAIT_FOR_TABLES               tables the OTEL collector is configured to
#                                 create (space-separated); views over them wait
#   TABLE_WAIT_SECONDS            how long to wait for those tables
#   MCP_PASSWORD                  set only when observability.mcp is enabled
#   DETECTOR_PASSWORD             set only when observability.detection is enabled
#
# No `set -e`: a failing step is reported and the remaining steps still run, so
# a broken view does not also block retention. The exit code reports failures.
set -u

SQL_DIR=/sql
failed=0

ch() { clickhouse client --host="$CH_HOST" "$@"; }

table_exists() { [ "$(ch --query "EXISTS TABLE $1")" = "1" ]; }

wait_for_clickhouse() {
  i=0
  until ch --query "SELECT 1" > /dev/null 2>&1; do
    i=$((i + 1))
    if [ "$i" -ge 60 ]; then
      echo "ClickHouse at $CH_HOST not reachable after 5 minutes."
      return 1
    fi
    sleep 5
  done
}

# The collector's exporter creates its tables when the collector starts, and
# the collector is rolled out alongside this Job, so on a fresh install they
# usually appear within seconds. Bounded, because a hook that never finishes
# blocks the whole deploy; whatever is still missing is reported and picked up
# by the next deploy.
wait_for_tables() {
  [ -n "${WAIT_FOR_TABLES:-}" ] || return 0
  deadline=$(( $(date +%s) + ${TABLE_WAIT_SECONDS:-300} ))
  for t in $WAIT_FOR_TABLES; do
    until table_exists "$t"; do
      if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "$t still does not exist after ${TABLE_WAIT_SECONDS:-300}s — is the OTEL collector running?"
        return 0
      fi
      sleep 5
    done
  done
}

# apply_sql <name> <file> [<db.table> the file depends on]
apply_sql() {
  if [ -n "${3:-}" ] && ! table_exists "$3"; then
    echo "$1: skipped, $3 does not exist."
    return 0
  fi
  ch --queries-file "$2" || return 1
  echo "$1: applied."
}

# sync_access <user> <role> <password> — the role's grants (<user>-access.sql)
# first, then the user that is granted the role. Skipped when the feature is
# disabled, which leaves the password unset.
sync_access() {
  [ -n "$3" ] || return 0
  apply_sql "$1-access" "$SQL_DIR/$1-access.sql" || return 1
  sync_user "$@"
}

# sync_user <user> <role> <password>
#
# Re-applied on every run: a password cannot be read back to compare, and
# setting it is cheap. Written to a file rather than passed as an argument:
# query parameters are not substituted inside IDENTIFIED BY, and an inline
# --query would put the password in argv.
sync_user() {
  pw=$(printf '%s' "$3" | sed -e 's/\\/\\\\/g' -e "s/'/\\\\'/g")
  f=$(mktemp)
  cat > "$f" <<SQL
CREATE USER IF NOT EXISTS $1 IDENTIFIED BY '$pw';
ALTER USER $1 IDENTIFIED BY '$pw';
GRANT $2 TO $1;
SET DEFAULT ROLE $2 TO $1;
SQL
  ch --queries-file "$f"
  rc=$?
  rm -f "$f"
  [ "$rc" -eq 0 ] && echo "$1 user: synced."
  return $rc
}

# apply_ttl <table in default> <time column> <days>
#
# The chart does not own the DDL of the otel_* tables — the collector's exporter
# creates them with the TTL it was configured with at that moment — so a changed
# retention only reaches an existing table through MODIFY TTL. Compared against
# engine_full first because MODIFY TTL rewrites every part of the table.
apply_ttl() {
  engine=$(ch --query "SELECT engine_full FROM system.tables WHERE database = 'default' AND name = {t:String}" --param_t="$1") || return 1
  # Absent: the exporter will create it with the configured TTL already.
  [ -n "$engine" ] || return 0
  if [ "$3" -le 0 ]; then
    case "$engine" in *" TTL "*) ;; *) return 0 ;; esac
    ch --query "ALTER TABLE default.$1 REMOVE TTL" || return 1
    echo "$1: TTL removed."
  else
    case "$engine" in *"TTL toDateTime($2) + toIntervalDay($3)"*) return 0 ;; esac
    ch --query "ALTER TABLE default.$1 MODIFY TTL toDateTime($2) + INTERVAL $3 DAY" || return 1
    echo "$1: TTL set to $3 days."
  fi
}

# Raw address fields are reset to their column defaults after the requested
# window. Reconcile each column every run so changing the value in either
# direction updates existing parts as well as future inserts.
apply_anonymization_ttl() {
  days=${ANONYMIZE_AFTER_DAYS:-0}
  definition=$(ch --query "SHOW CREATE TABLE default.nginx_access_logs") || return 1
  # clickhouse-client escapes newlines and backticks in SHOW CREATE output;
  # restore them so each decision below is based only on that column's line.
  definition=$(printf '%s' "$definition" | sed 's/\\n/\n/g; s/\\`/`/g')
  for column in remote_addr rl_client http_x_forwarded_for; do
    column_definition=$(printf '%s\n' "$definition" | sed -n "/\`$column\` /p")
    if [ "$days" -le 0 ]; then
      case "$column_definition" in
        *" TTL "*)
          ch --query "ALTER TABLE default.nginx_access_logs MODIFY COLUMN $column REMOVE TTL" || return 1
          ;;
      esac
    else
      case "$column_definition" in
        *" TTL toDateTime(timestamp) + toIntervalDay($days),"*) continue ;;
      esac
      ch --query "ALTER TABLE default.nginx_access_logs MODIFY COLUMN $column String TTL toDateTime(timestamp) + INTERVAL $days DAY" || return 1
    fi
  done
  echo "nginx_access_logs: address anonymization TTL reconciled ($days days)."
}

step() {
  "$@" || { echo "FAILED: $*"; failed=1; }
}

wait_for_clickhouse || exit 1

step apply_sql schema "$SQL_DIR/init.sql"
step sync_access mcp      mcp_reader      "${MCP_PASSWORD:-}"
step sync_access detector detector_reader "${DETECTOR_PASSWORD:-}"

wait_for_tables
step apply_sql views-otel        "$SQL_DIR/views-otel.sql"        default.otel_traces
step apply_sql views-otel-logs   "$SQL_DIR/views-otel-logs.sql"   default.otel_logs
step apply_sql views-spanmetrics "$SQL_DIR/views-spanmetrics.sql" default.otel_metrics_histogram
step apply_sql views-blackbox "$SQL_DIR/views-blackbox.sql" default.blackbox_measurements

step apply_ttl nginx_access_logs                  timestamp "$RETENTION_ACCESS_LOGS"
step apply_anonymization_ttl
step apply_ttl otel_traces                        Timestamp "$RETENTION_TRACES"
step apply_ttl otel_traces_trace_id_ts            Start     "$RETENTION_TRACES"
step apply_ttl otel_logs                          Timestamp "$RETENTION_LOGS"
step apply_ttl otel_metrics_gauge                 TimeUnix  "$RETENTION_METRICS"
step apply_ttl otel_metrics_sum                   TimeUnix  "$RETENTION_METRICS"
step apply_ttl otel_metrics_histogram             TimeUnix  "$RETENTION_METRICS"
step apply_ttl otel_metrics_exponential_histogram TimeUnix  "$RETENTION_METRICS"
step apply_ttl otel_metrics_summary               TimeUnix  "$RETENTION_METRICS"
step apply_ttl blackbox_measurements               timestamp "$RETENTION_BLACKBOX"

exit $failed
