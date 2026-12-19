#!/usr/bin/env bash
set -euo pipefail
name="gw-policy-db-$(date +%s)-${RANDOM}-$$"
port="${GW_POLICY_TEST_PORT:-55439}"
docker_cmd="${DOCKER:-docker}"
cleanup() { "$docker_cmd" rm -f "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT
"$docker_cmd" run --rm -d --name "$name" -e POSTGRES_PASSWORD=test -e POSTGRES_DB=policy -p "127.0.0.1:${port}:5432" postgres:17.4 >/dev/null
for _ in $(seq 1 60); do
  if "$docker_cmd" exec "$name" pg_isready -U postgres >/dev/null 2>&1; then break; fi
  sleep 1
done
GWCTL_AUTOBAN_PASSWORD=autoban-test \
GWCTL_AUTOBAN_TEST_URL="postgresql://gateway_autoban:autoban-test@127.0.0.1:${port}/policy" \
GWCTL_TEST_DATABASE_URL="postgresql://postgres:test@127.0.0.1:${port}/policy" \
  uv run pytest -q tests/test_integration.py
