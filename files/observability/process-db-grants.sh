#!/bin/sh
# Grant the ClickHouse PostgreSQL reader access to process state. This runs as
# the process database owner from the existing ClickHouse maintenance hook, so
# it applies to both fresh databases and upgrades where CNPG did not replay
# bootstrap SQL. Repeating every deploy also grants SELECT on newly-created tables.
set -eu

attempt=0
until psql -X -v ON_ERROR_STOP=1 -v process_owner="${PROCESS_DB_OWNER:?PROCESS_DB_OWNER is required}" <<'SQL'
SELECT format('GRANT CONNECT ON DATABASE %I TO process_detector', current_database()) \gexec
GRANT USAGE ON SCHEMA public TO process_detector;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO process_detector;
SELECT format(
    'ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public GRANT SELECT ON TABLES TO process_detector',
    :'process_owner'
) \gexec
SQL
do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 60 ]; then
        echo "FAIL process database grants: process_detector role or database is not ready"
        exit 1
    fi
    sleep 5
done

echo "ok   process database reader grants"
