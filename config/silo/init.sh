#!/bin/sh
# silo-init (one-shot, every `make up`): buckets, policies (policies/*.json) and one user per service.
# Compose edition of platform-infra values/base/silo.yaml (buckets, policies, users) and its bucket-lifecycle Job.
# Idempotent: existing buckets are kept, policies and user secrets are re-applied (a rotated .env value takes effect
# on the next run). Credentials go through MC_HOST_* env vars, never argv.
set -eu
log() { echo "silo-init: $*"; }
export MC_HOST_silo="http://silo-root:${SILO_ROOT_PASSWORD}@silo:9000"

i=0
until mc ready silo >/dev/null 2>&1; do
  i=$((i + 1)); [ "$i" -ge 60 ] && { log "Silo not ready"; exit 1; }; sleep 2
done

for b in warehouse ldz starrocks-data airflow-logs dbt-artifacts; do
  mc mb --ignore-existing --quiet "silo/$b" >/dev/null
done
log "buckets: OK"

# dbt run artifacts expire after 30 days (same as the cluster)
rules="$(mc ilm rule ls silo/dbt-artifacts 2>/dev/null || true)"   # the mc image has no grep
case "$rules" in
  *xpir*) ;;
  *) mc ilm rule add --expire-days 30 silo/dbt-artifacts >/dev/null ;;
esac
log "dbt-artifacts: 30-day expiry"

for p in /config/policies/*.json; do
  mc admin policy create silo "$(basename "$p" .json)" "$p" >/dev/null
done
log "policies: OK"

# user:secret-variable:policy. `mc admin user add` takes the secret as an argument: it is visible to `ps` on the
# Docker host for the moment the command runs (one-shot container), and never logged.
for spec in polaris:SILO_POLARIS_SECRET:polaris-rw starrocks:SILO_STARROCKS_SECRET:starrocks-rw \
            ldz-reader:SILO_LDZ_READER_SECRET:ldz-read ldz-writer:SILO_LDZ_WRITER_SECRET:ldz-write \
            airflow:SILO_AIRFLOW_SECRET:airflow-rw; do
  user="${spec%%:*}"; rest="${spec#*:}"; var="${rest%%:*}"; policy="${rest#*:}"
  secret=""
  eval "secret=\${$var:?$var is not set (run make env)}"
  mc admin user add silo "$user" "$secret" >/dev/null
  mc admin policy attach silo "$policy" --user "$user" >/dev/null 2>&1 || true   # already attached: not an error
  log "user $user -> $policy"
done
log "done"
