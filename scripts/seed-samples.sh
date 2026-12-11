#!/usr/bin/env bash
# make seed-samples [LOAD_DATE=yyyy-mm-dd]: load the Olist sample data. Runs on the Docker host. Safe to re-run.
# Compose edition of platform-infra scripts/seed-samples.sh (same datasets, layout and stamping).
#  1. Downloads olistbr/brazilian-ecommerce + olistbr/marketing-funnel-olist into samples/.data/ (gitignored)
#     with the Kaggle CLI in a container. Credentials stay on this machine; one of:
#       ~/.kaggle/kaggle.json | KAGGLE_USERNAME + KAGGLE_KEY | KAGGLE_API_TOKEN
#     FORCE_DOWNLOAD=1 re-downloads. SAMPLES_DIR=<dir> uses CSVs you already have (same two sub-folders).
#  2. sample_olist (Postgres): TRUNCATE + COPY each table in one transaction (the schema comes from postgres-init).
#  3. ldz (Silo): uploads the two marketing CSVs (plus a trailing load_date column) to
#       ldz/olist_marketing/{marketing_qualified_leads,closed_deals}/load_date=<LOAD_DATE>/  as Silo user ldz-writer.
#  4. Re-runs starrocks-init, which creates the raw_ldz views once files have landed.
#  Data license: CC BY-NC-SA 4.0 (non-commercial). Never commit it or bake it into an image.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
DATA="${SAMPLES_DIR:-$ROOT/samples/.data}"
LOAD_DATE="${LOAD_DATE:-$(date +%F)}"
PYTHON_IMAGE="$(docker compose config --format json | python3 -c 'import json,sys;print(json.load(sys.stdin)["services"]["polaris-init"]["image"])')"
KAGGLE_PIP="kaggle==2.2.5 six==1.17.0"     # kaggle 2.2.5 imports six without declaring it

log() { echo "seed-samples: $*"; }
die() { echo "seed-samples: ERROR: $*" >&2; exit 1; }
[[ "$LOAD_DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "LOAD_DATE must be yyyy-mm-dd"
[[ -f .env ]] || die ".env missing: run make up first"
docker compose ps --status running --services | grep -qx postgres || die "postgres is not running: run make up first"
docker compose ps --status running --services | grep -qx silo || die "silo is not running: run make up first"

# ---------------------------------------------------------------- 1. download
download() {
  local args=()
  if [[ -n "${KAGGLE_API_TOKEN:-}" ]]; then args+=(-e KAGGLE_API_TOKEN)
  elif [[ -n "${KAGGLE_USERNAME:-}" && -n "${KAGGLE_KEY:-}" ]]; then args+=(-e KAGGLE_USERNAME -e KAGGLE_KEY)
  elif [[ -f "$HOME/.kaggle/kaggle.json" ]]; then args+=(-v "$HOME/.kaggle/kaggle.json:/tmp/.kaggle/kaggle.json:ro")
  else die "no Kaggle credentials (~/.kaggle/kaggle.json, KAGGLE_USERNAME+KAGGLE_KEY or KAGGLE_API_TOKEN)"; fi
  mkdir -p "$DATA"
  docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp "${args[@]}" -v "$DATA:/data" "$PYTHON_IMAGE" sh -ec "
    pip -q install --user --no-warn-script-location $KAGGLE_PIP 2>&1 | grep -v notice || true
    export PATH=\$HOME/.local/bin:\$PATH
    kaggle datasets download olistbr/brazilian-ecommerce  -p /data/brazilian-ecommerce --unzip -q --force
    kaggle datasets download olistbr/marketing-funnel-olist -p /data/marketing-funnel  --unzip -q --force"
}
if [[ "${FORCE_DOWNLOAD:-0}" == 1 || ! -f "$DATA/brazilian-ecommerce/olist_orders_dataset.csv" \
      || ! -f "$DATA/marketing-funnel/olist_marketing_qualified_leads_dataset.csv" ]]; then
  log "downloading datasets from Kaggle"; download
else
  log "datasets already in $DATA (FORCE_DOWNLOAD=1 to refresh)"
fi

# ---------------------------------------------------------------- 2. Postgres sample_olist
# psql inside the postgres container as the OS user postgres (peer authentication: no password needed)
psql() { docker compose exec -T postgres psql -X -q -v ON_ERROR_STOP=1 -d sample_olist "$@"; }

declare -A FILES=(
  [customers]=olist_customers_dataset.csv
  [geolocation]=olist_geolocation_dataset.csv
  [orders]=olist_orders_dataset.csv
  [order_items]=olist_order_items_dataset.csv
  [order_payments]=olist_order_payments_dataset.csv
  [order_reviews]=olist_order_reviews_dataset.csv
  [products]=olist_products_dataset.csv
  [sellers]=olist_sellers_dataset.csv
  [product_category_name_translation]=product_category_name_translation.csv
)
TABLES=(customers geolocation orders order_items order_payments order_reviews products sellers
        product_category_name_translation)
for t in "${TABLES[@]}"; do
  f="$DATA/brazilian-ecommerce/${FILES[$t]}"
  [[ -f "$f" ]] || die "missing $f"
  # one transaction per table: truncate + load, so a re-run never doubles rows
  psql -1 -c "TRUNCATE olist.$t" -c "\\copy olist.$t FROM pstdin WITH (FORMAT csv, HEADER true, ENCODING 'UTF8')" < "$f"
  log "loaded olist.$t"
done
psql -c "ANALYZE" >/dev/null

# ---------------------------------------------------------------- 3. Silo ldz
# Landed files get a trailing `load_date` column (header + one value per row). StarRocks 4.1.8 returns no rows
# when a FILES() path column (columns_from_path) is filtered or aggregated, so raw_ldz reads the date from the
# file itself. The load_date=<date>/ folder layout stays. Source columns are not changed.
stamp() { # <local csv> -> stdout; aborts on multi-line records (odd quote count on a line)
  awk -v d="$LOAD_DATE" '
    { sub(/\r$/, "") }
    { q = gsub(/"/, "\""); if (q % 2) { print "multi-line CSV record at line " NR > "/dev/stderr"; exit 2 } }
    NR == 1 { print $0 ",load_date"; next }
    { print $0 "," d }' "$1"
}
upload() { # <local file> <object path under bucket ldz>
  stamp "$1" >/dev/null || die "cannot stamp $1"
  # mc in a one-off silo-init container; the ldz-writer secret goes through the environment, never argv
  stamp "$1" | docker compose --progress quiet run --rm -T --no-deps --entrypoint sh \
    -e SILO_LDZ_WRITER_SECRET silo-init -c \
    'MC_HOST_ldz="http://ldz-writer:${SILO_LDZ_WRITER_SECRET}@silo:9000" mc pipe --quiet "ldz/ldz/$0" >/dev/null' "$2"
}
SILO_LDZ_WRITER_SECRET="$(sed -n 's/^SILO_LDZ_WRITER_SECRET=//p' .env)"
export SILO_LDZ_WRITER_SECRET
upload "$DATA/marketing-funnel/olist_marketing_qualified_leads_dataset.csv" \
  "olist_marketing/marketing_qualified_leads/load_date=$LOAD_DATE/olist_marketing_qualified_leads_dataset.csv"
upload "$DATA/marketing-funnel/olist_closed_deals_dataset.csv" \
  "olist_marketing/closed_deals/load_date=$LOAD_DATE/olist_closed_deals_dataset.csv"
unset SILO_LDZ_WRITER_SECRET
log "uploaded marketing CSVs to ldz/olist_marketing/*/load_date=$LOAD_DATE/"

# ---------------------------------------------------------------- 4. row counts
log "row counts (sample_olist.olist):"
for t in "${TABLES[@]}"; do
  printf '  %-36s %9s\n' "$t" "$(psql -A -t -c "SELECT count(*) FROM olist.$t")"
done

# ---------------------------------------------------------------- 5. refresh raw_ldz views
log "re-running starrocks-init so it creates/refreshes the raw_ldz views"
docker compose up -d --force-recreate --no-deps starrocks-init >/dev/null 2>&1
rc="$(docker wait "$(docker compose ps -a -q starrocks-init)")"
docker compose logs --no-log-prefix starrocks-init | grep -E 'raw_ldz|done' | sed 's/^/  /' || true
[[ "$rc" == 0 ]] || die "starrocks-init failed (docker compose logs starrocks-init)"
