#!/usr/bin/env bash
# BigQuery setup.
#
# STATUS: NOT RUN YET. Nothing here has been executed against BigQuery.
#
# Safe to run more than once. What it does:
#   1. Enables the BigQuery API.
#   2. Creates two datasets in Toronto, if missing (labelled):
#        ml_api_detection  views, signal functions, alerts, test data
#        ml_api_logs_raw   where the Cloud Logging sink writes raw API logs; every
#                          table in it deletes day-partitions after RAW_RETENTION_DAYS
#   3. Rebuilds the tables for generated data and loads the CSV files
#      (request_logs, ground_truth, feature_scale, prototype_expected).
#      Fully reproducible, so a re-run replaces them instead of appending.
#   4. Creates, only if missing: alerts (never wiped), ground_truth_live (filled
#      by infra/traffic/vm.sh after a live run).
#   5. If the sink has created its raw table: sets its expiry and partition
#      filter, and creates the flattened view requests_live over it. The sink
#      creates that table when the first log arrives, so run this again after that.
#   6. Points the views `requests` and `ground_truth_active` at generated or live
#      data (REQUESTS_SOURCE in infra/config.sh).
#   7. Creates the signal table functions (detection/queries/signal_*.sql) and the
#      dashboard views.
#
# Needs: gcloud + bq, and on the project roles/bigquery.admin and
# roles/serviceusage.serviceUsageAdmin (see infra/README.md).
# Generate the data first:
#   .venv/bin/python traffic/generate.py && .venv/bin/python detection/prototype/evaluate.py
# Run:  bash infra/bigquery/setup.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$REPO_ROOT/infra/config.sh"
require_project

SQL_DIR="$REPO_ROOT/infra/bigquery/sql"
QUERIES_DIR="$REPO_ROOT/detection/queries"
OUT_DIR="$REPO_ROOT/traffic/output"
RAW_TABLE="$RAW_DATASET.${LOG_NAME//[\/.]/_}"   # the sink names its table after the log name

for f in request_logs ground_truth feature_scale prototype_expected; do
  [[ -f "$OUT_DIR/$f.csv" ]] || {
    echo "Missing $OUT_DIR/$f.csv. Run traffic/generate.py, then detection/prototype/evaluate.py." >&2; exit 1; }
done

# Every bq call names the project and region, and every query is capped at
# MAX_BYTES_BILLED, so nothing depends on (or changes) the machine's defaults.
BQ=(bq --project_id="$PROJECT_ID" --location="$REGION")
QUERY=("${BQ[@]}" query --use_legacy_sql=false --quiet --maximum_bytes_billed="$MAX_BYTES_BILLED")

sql() {   # run SQL text, filling in the placeholders some files use
  local text="${1//__RAW_TABLE__/$PROJECT_ID.$RAW_TABLE}"
  "${QUERY[@]}" "${text//__LABELS__/$BQ_LABELS}" >/dev/null
}
run_sql() { echo "  $(basename "$1")"; sql "$(cat "$1")"; }
table_exists() { "${BQ[@]}" show "$PROJECT_ID:$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------- 1. API

echo "Enabling the BigQuery API (no-op if already enabled)"
gcloud services enable bigquery.googleapis.com --project="$PROJECT_ID"

# ---------------------------------------------------------------- 2. datasets

echo "Datasets"
sql "CREATE SCHEMA IF NOT EXISTS $DATASET
  OPTIONS (location = '$REGION', labels = __LABELS__,
           description = 'Model-theft detection: request views, signals, alerts, test data')"
sql "CREATE SCHEMA IF NOT EXISTS $RAW_DATASET
  OPTIONS (location = '$REGION', labels = __LABELS__,
           default_partition_expiration_days = $RAW_RETENTION_DAYS,
           description = 'Raw API logs from the Cloud Logging sink. Patient-derived: kept $RAW_RETENTION_DAYS days.')"
# Keep labels and retention in step with config.sh if the datasets already existed.
sql "ALTER SCHEMA $DATASET SET OPTIONS (labels = __LABELS__)"
sql "ALTER SCHEMA $RAW_DATASET SET OPTIONS (labels = __LABELS__, default_partition_expiration_days = $RAW_RETENTION_DAYS)"

# A dataset's region cannot be changed. If one with this name already exists
# elsewhere, stop rather than put patient-derived data outside Canada.
for ds in "$DATASET" "$RAW_DATASET"; do
  actual="$("${BQ[@]}" show --format=json --dataset "$PROJECT_ID:$ds" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["location"])')"
  [[ "$actual" == "$REGION" ]] || { echo "Dataset $ds is in $actual, expected $REGION. Stopping." >&2; exit 1; }
done

# ---------------------------------------------------------------- 3. generated data

echo "Rebuilding tables for generated data"
for t in request_logs ground_truth feature_scale prototype_expected; do
  run_sql "$SQL_DIR/$t.sql"
done
# The tables were just recreated empty, so a plain load cannot duplicate rows.
# No --autodetect: the schema comes from the table definitions.
# --max_bad_records=0: one malformed row fails the whole load instead of being skipped.
LOAD=("${BQ[@]}" load --source_format=CSV --skip_leading_rows=1 --max_bad_records=0)
for t in request_logs ground_truth feature_scale prototype_expected; do
  echo "  loading $t ($(du -h "$OUT_DIR/$t.csv" | cut -f1))"
  "${LOAD[@]}" "$PROJECT_ID:$DATASET.$t" "$OUT_DIR/$t.csv"
done

# ---------------------------------------------------------------- 4. kept tables

echo "Tables created only if missing"
run_sql "$SQL_DIR/alerts.sql"
run_sql "$SQL_DIR/ground_truth_live.sql"

# ---------------------------------------------------------------- 5. live logs

if table_exists "$RAW_TABLE"; then
  echo "Sink table $RAW_TABLE found: setting expiry, partition filter and labels; creating requests_live"
  sql "ALTER TABLE $RAW_TABLE SET OPTIONS (
    partition_expiration_days = $RAW_RETENTION_DAYS,
    require_partition_filter = TRUE,
    labels = __LABELS__)"
  run_sql "$SQL_DIR/requests_live.sql"
else
  echo "Sink table $RAW_TABLE not there yet (it appears with the first API log). Re-run this script after that."
  if [[ "$REQUESTS_SOURCE" == "live" ]]; then
    echo "REQUESTS_SOURCE=live needs the sink table. Stopping." >&2; exit 1
  fi
fi

# ---------------------------------------------------------------- 6. switch views

case "$REQUESTS_SOURCE" in
  generated) requests_from="$DATASET.request_logs";  truth_from="$DATASET.ground_truth" ;;
  live)      requests_from="$DATASET.requests_live"; truth_from="$DATASET.ground_truth_live" ;;
  *) echo "REQUESTS_SOURCE must be 'generated' or 'live'." >&2; exit 1 ;;
esac
echo "Views: requests -> $requests_from, ground_truth_active -> $truth_from"
sql "CREATE OR REPLACE VIEW $DATASET.requests
  OPTIONS (labels = __LABELS__, description = 'What every detection query reads. Currently: $requests_from')
  AS SELECT * FROM $requests_from"
sql "CREATE OR REPLACE VIEW $DATASET.ground_truth_active
  OPTIONS (labels = __LABELS__, description = 'Ground truth used by scoring. Currently: $truth_from')
  AS SELECT * FROM $truth_from"

# ---------------------------------------------------------------- 7. signals and dashboard

echo "Signal table functions"
for f in "$QUERIES_DIR"/signal_*.sql; do
  run_sql "$f"
done
echo "Dashboard views"
run_sql "$SQL_DIR/dashboard.sql"

# ---------------------------------------------------------------- check

echo "Row counts (generator: 159,035 requests, 34 callers, 1 scale row, 34 expected rows):"
"${BQ[@]}" query --use_legacy_sql=false --format=pretty --maximum_bytes_billed="$MAX_BYTES_BILLED" \
  "SELECT 'request_logs' AS tbl, COUNT(*) AS n_rows FROM $DATASET.request_logs
     WHERE request_time >= TIMESTAMP '1970-01-01'   -- the table requires a partition filter
   UNION ALL SELECT 'ground_truth', COUNT(*) FROM $DATASET.ground_truth
   UNION ALL SELECT 'feature_scale', COUNT(*) FROM $DATASET.feature_scale
   UNION ALL SELECT 'prototype_expected', COUNT(*) FROM $DATASET.prototype_expected"

echo "Done."
