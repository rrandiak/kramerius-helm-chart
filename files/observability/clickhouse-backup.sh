#!/bin/sh
# Credentials are interpolated only into a mode-0600 query file. ClickHouse
# BACKUP does not expose parameters for S3 credentials, so --queries-file keeps
# them out of argv and the client log while its environment is inherited from
# Kubernetes Secrets.
set -eu

sql_file=/tmp/clickhouse-backup.sql
umask 077

sql_quote() {
  # ClickHouse SQL string literals escape backslash before escaping a quote.
  printf "%s" "$1" | sed "s/\\\\/\\\\\\\\/g; s/'/\\\\'/g"
}

url=$(sql_quote "$BACKUP_URL")
key=$(sql_quote "$S3_ACCESS_KEY_ID")
secret=$(sql_quote "$S3_SECRET_ACCESS_KEY")
now=${BACKUP_TIMESTAMP:-$(date -u +%Y%m%dT%H%M%SZ)}
epoch_day=${BACKUP_EPOCH_DAY:-$(( $(date -u +%s) / 86400 ))}
every=${FULL_EVERY_DAYS:-7}
case "$every" in ''|*[!0-9]*) echo "invalid FULL_EVERY_DAYS" >&2; exit 1 ;; esac
[ "$every" -gt 0 ] || { echo "FULL_EVERY_DAYS must be positive" >&2; exit 1; }
base_day=$((epoch_day / every * every))
base_epoch=$((base_day * 86400))
base_date=$(date -u -d "@$base_epoch" +%Y%m%d)
base_url="${url}/full-${base_date}"
run_url="${url}/incr-${now}"

if [ $((epoch_day % every)) -eq 0 ]; then
  mode=full
else
  mode=incremental
fi

if [ "$mode" = incremental ]; then
  probe_file=/tmp/clickhouse-backup-base-probe.sql
  printf "SET log_queries = 0;\nSELECT coalesce(sum(length(data)), 0) > 0 FROM s3('%s/metadata/*/*.sql', '%s', '%s', 'RawBLOB', 'data String');\n" \
    "$base_url" "$key" "$secret" >"$probe_file"
  chmod 600 "$probe_file"
  if base_exists=$(clickhouse-client --host "$CH_HOST" \
      --multiquery --queries-file "$probe_file" 2>/dev/null) \
      && [ "$base_exists" = 1 ]; then
    :
  else
    echo "clickhouse-backup: base backup not found at ${base_url}; taking a full backup"
    mode=full
  fi
  rm -f "$probe_file"
fi

tables=${BACKUP_TABLES:-}
if [ -n "$tables" ]; then
  table_sql=
  old_ifs=$IFS
  IFS=,
  for table in $tables; do
    case "$table" in *[!A-Za-z0-9_]*|'') echo "invalid backup table name" >&2; exit 1 ;; esac
    table_sql="${table_sql}${table_sql:+, }default.\"${table}\""
  done
  IFS=$old_ifs
  table_sql="TABLE ${table_sql}"
else
  table_sql='DATABASE default'
fi

if [ "$mode" = full ]; then
  printf 'SET log_queries = 0;\nBACKUP %s TO S3(\x27%s\x27, \x27%s\x27, \x27%s\x27);\n' \
    "$table_sql" "$base_url" "$key" "$secret" >"$sql_file"
else
  printf 'SET log_queries = 0;\nBACKUP %s TO S3(\x27%s\x27, \x27%s\x27, \x27%s\x27) SETTINGS base_backup = S3(\x27%s\x27, \x27%s\x27, \x27%s\x27);\n' \
    "$table_sql" "$run_url" "$key" "$secret" "$base_url" "$key" "$secret" >"$sql_file"
fi
chmod 600 "$sql_file"
clickhouse-client --host "$CH_HOST" --multiquery --queries-file "$sql_file"
rm -f "$sql_file"
