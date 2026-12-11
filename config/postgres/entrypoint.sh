#!/usr/bin/env bash
# Postgres entrypoint for the CloudNativePG operand image (it has no docker-entrypoint.sh of its own).
# First start: initdb with the superuser password from $POSTGRES_PASSWORD (read from env, never argv).
# Every start: listen on all addresses, scram-sha-256 for every network client.
set -euo pipefail
: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is not set (run make env)}"
PGDATA="${PGDATA:-/var/lib/postgresql/data}"
export PGDATA

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  echo "postgres-entrypoint: initialising $PGDATA"
  mkdir -p "$PGDATA" && chmod 0700 "$PGDATA"
  pwfile="$(mktemp)"
  printf '%s\n' "$POSTGRES_PASSWORD" > "$pwfile"
  initdb --username=postgres --pwfile="$pwfile" --auth-local=peer --auth-host=scram-sha-256 \
         --encoding=UTF8 --locale=C.UTF-8 --data-checksums >/dev/null
  rm -f "$pwfile"
  cat >> "$PGDATA/pg_hba.conf" <<'EOF'
# platform-compose: every client on the compose network authenticates with a password
host all all 0.0.0.0/0 scram-sha-256
host all all ::/0      scram-sha-256
EOF
fi
unset POSTGRES_PASSWORD

exec postgres -c listen_addresses='*' -c password_encryption=scram-sha-256 \
  -c max_connections="${PG_MAX_CONNECTIONS:-200}" -c shared_buffers="${PG_SHARED_BUFFERS:-256MB}"
