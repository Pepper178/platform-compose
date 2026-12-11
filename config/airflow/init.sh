#!/usr/bin/env bash
# airflow-init (one-shot, every `make up`): wait for git-sync's first checkout, migrate the metadata DB, import pools.
# Idempotent. Pools come from pools.json (same definitions as platform-infra manifests/airflow).
set -euo pipefail
log() { echo "airflow-init: $*"; }

dags="${AIRFLOW__CORE__DAGS_FOLDER:-/git/current/dags}"
for i in $(seq 1 100); do
  [ -d "$dags" ] && break
  [ "$i" = 100 ] && { log "no DAG checkout at $dags after 5 minutes (see: docker compose logs git-sync)"; exit 1; }
  sleep 3
done
log "DAG checkout: $(readlink /git/current | sed 's#.*/##' | cut -c1-12)"

airflow db migrate >/tmp/migrate.log 2>&1 || { tail -40 /tmp/migrate.log; exit 1; }
log "metadata DB: migrated"

airflow pools import /config/pools.json >/dev/null
log "pools: $(python -c 'import json;print(", ".join(f"{k}={v["slots"]}" for k,v in json.load(open("/config/pools.json")).items()))')"
log "done"
