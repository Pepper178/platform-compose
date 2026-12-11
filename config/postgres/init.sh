#!/usr/bin/env bash
# postgres-init (one-shot, every `make up`): one role + one database per service, passwords from .env.
# Compose edition of platform-infra manifests/postgres/databases.yaml (Database CRs) and role-secrets.yaml.
# Idempotent: creates what is missing and re-applies every password, so a rotated .env value takes effect on the
# next run. SQL goes to psql on stdin; passwords never appear in argv or in the log.
set -euo pipefail
export PGHOST=postgres PGUSER=postgres PGPASSWORD="$POSTGRES_PASSWORD"
log() { echo "postgres-init: $*"; }

for i in $(seq 1 60); do pg_isready -q && break; [ "$i" = 60 ] && { log "Postgres not ready"; exit 1; }; sleep 2; done

q() { psql -X -q -v ON_ERROR_STOP=1 "$@"; }
lit() { printf "'%s'" "${1//\'/\'\'}"; }   # SQL string literal

# role:password-variable:database ("-" = role without its own database)
for spec in airflow:AIRFLOW_DB_PASSWORD:airflow polaris:POLARIS_DB_PASSWORD:polaris \
            metabase:METABASE_DB_PASSWORD:metabase raw_reader:RAW_READER_PASSWORD:-; do
  IFS=: read -r role var db <<<"$spec"
  pw="${!var:?$var is not set (run make env)}"
  q -d postgres <<SQL
SELECT format('CREATE ROLE %I LOGIN', $(lit "$role"))
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = $(lit "$role")) \gexec
ALTER ROLE "$role" LOGIN PASSWORD $(lit "$pw");
SQL
  if [ "$db" != - ]; then
    printf '%s\n' "SELECT format('CREATE DATABASE %I OWNER %I', '$db', '$role')
      WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = '$db') \gexec" | q -d postgres
    q -d "$db" -c "ALTER SCHEMA public OWNER TO \"$role\""
  fi
  log "role $role (database ${db/#-/none}): OK"
done

# Polaris' JDBC persistence uses currentSchema=polaris_schema and does not create it.
q -d polaris -c 'CREATE SCHEMA IF NOT EXISTS polaris_schema AUTHORIZATION polaris'

# Sample source database (filled by make seed-samples); raw_reader reads it (StarRocks JDBC catalog raw_olist).
printf '%s\n' "SELECT 'CREATE DATABASE sample_olist'
  WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'sample_olist') \gexec" | q -d postgres
q -d sample_olist < /samples/olist/schema.sql
log "database sample_olist: schema applied"
log "done"
