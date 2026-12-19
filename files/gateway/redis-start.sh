#!/bin/sh
# Starts the gateway Redis with AOF persistence (redis.conf: appendonly yes).
#
# The first start with AOF on an instance that so far had only RDB snapshots
# needs care: started straight with `appendonly yes`, Redis creates a new empty
# AOF, loads THAT and ignores dump.rdb — gw:state (bans, rules, profiles) gone.
# So that one start loads dump.rdb with AOF off, switches AOF on at runtime
# (which writes the AOF from the loaded data), shuts down cleanly, and only then
# starts normally. The migration instance listens on a private unix socket with
# no TCP port, so nothing can write to it meanwhile and it needs no password.
set -eu

readonly CONF=/etc/redis/redis.conf
readonly DATA_DIR=/data
readonly SOCKET=/tmp/redis-aof-migration.sock

migrate_rdb_to_aof() {
  redis-server "$CONF" --appendonly no --port 0 --unixsocket "$SOCKET" --requirepass "" &
  pid=$!
  until redis-cli -s "$SOCKET" ping >/dev/null 2>&1; do
    sleep 0.2
  done

  redis-cli -s "$SOCKET" config set appendonly yes >/dev/null
  until redis-cli -s "$SOCKET" info persistence | grep -q '^aof_enabled:1'; do
    sleep 0.2
  done
  until redis-cli -s "$SOCKET" info persistence | grep -q '^aof_rewrite_in_progress:0'; do
    sleep 0.2
  done

  redis-cli -s "$SOCKET" shutdown >/dev/null 2>&1 || true
  wait "$pid" || true
  echo "redis-start: migrated dump.rdb into the AOF"
}

if [ -f "$DATA_DIR/dump.rdb" ] && [ ! -d "$DATA_DIR/appendonlydir" ]; then
  migrate_rdb_to_aof
fi

exec redis-server "$CONF"
