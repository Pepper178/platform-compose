#!/usr/bin/env bash
# make up / make init: wait until every one-shot init service has exited 0 and every long-running service is up
# (healthy, where it has a healthcheck). Prints the last log lines of anything that failed; exit 1 then.
# Not `docker compose up --wait`: it reports a one-shot container that exited 0 as a failure.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
INITS=(postgres-init silo-init polaris-admin-bootstrap polaris-init starrocks-init airflow-init metabase-init)
TIMEOUT="${WAIT_TIMEOUT:-900}"   # seconds, for each wait below
rc=0
fail() { echo "wait-ready: $1 FAILED ($2):"; docker compose logs --no-log-prefix --tail=20 "$1" | sed 's/^/  /'; rc=1; }

for s in "${INITS[@]}"; do
  id="$(docker compose ps -a -q "$s")"
  [[ -n "$id" ]] || { echo "wait-ready: $s has no container"; rc=1; continue; }
  code="$(timeout "$TIMEOUT" docker wait "$id" || echo timeout)"
  if [[ "$code" == 0 ]]; then echo "wait-ready: $s done"; else fail "$s" "exit $code"; fi
done

for s in $(docker compose config --services); do
  [[ " ${INITS[*]} " == *" $s "* ]] && continue
  id="$(docker compose ps -a -q "$s")"
  [[ -n "$id" ]] || { echo "wait-ready: $s has no container"; rc=1; continue; }
  end=$((SECONDS + TIMEOUT))
  while :; do
    state="$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id")"
    case "$state" in
      "running healthy" | "running none") echo "wait-ready: $s up"; break ;;
      "running starting") ;;
      *) fail "$s" "$state"; break ;;
    esac
    ((SECONDS < end)) || { fail "$s" "still starting after ${TIMEOUT}s"; break; }
    sleep 3
  done
done
exit "$rc"
