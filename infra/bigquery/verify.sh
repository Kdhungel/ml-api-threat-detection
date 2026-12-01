#!/usr/bin/env bash
# Runs the detector on the generated week in BigQuery, then checks it against
# the Python prototype and prints the score.
#
# STATUS: NOT RUN YET. Needs infra/bigquery/setup.sh to have run first.
#
#   1. Dry run: prints how many bytes the detection query would read.
#   2. Detection: runs detect_alerts.sql for 2026-10-05 to 2026-10-12 (UTC).
#   3. Runs it again: the alert count must not change (no duplicates).
#   4. verify_prototype.sql: PASS if it returns no rows.
#   5. score.sql: caught / missed / false positives / not enough data / hard negatives.
#
# Run:  bash infra/bigquery/verify.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$REPO_ROOT/infra/config.sh"
require_project

WINDOW=(--parameter="window_start:TIMESTAMP:2026-10-05 00:00:00"
        --parameter="window_end:TIMESTAMP:2026-10-12 00:00:00")
RUN_TIME=(--parameter="run_time:TIMESTAMP:$(date -u '+%Y-%m-%d %H:%M:%S')")
Q=(bq --project_id="$PROJECT_ID" --location="$REGION" query --use_legacy_sql=false
   --maximum_bytes_billed="$MAX_BYTES_BILLED")
# SQL files go in on stdin: as an argument, their leading "-- comment" is read as a bq flag.
DETECT="$REPO_ROOT/detection/queries/detect_alerts.sql"

count_alerts() {
  "${Q[@]}" --format=csv "${WINDOW[@]}" \
    "SELECT COUNT(*) FROM $DATASET.alerts WHERE window_start = @window_start AND window_end = @window_end" | tail -1
}

echo "1. Dry run (bytes the detection query would read):"
"${Q[@]}" --dry_run "${WINDOW[@]}" "${RUN_TIME[@]}" < "$DETECT"

echo "2. Detection run"
"${Q[@]}" "${WINDOW[@]}" "${RUN_TIME[@]}" < "$DETECT"
first="$(count_alerts)"
echo "   alerts for the window: $first"

echo "3. Same window again (must not add rows)"
RUN_TIME=(--parameter="run_time:TIMESTAMP:$(date -u '+%Y-%m-%d %H:%M:%S')")
"${Q[@]}" "${WINDOW[@]}" "${RUN_TIME[@]}" < "$DETECT"
second="$(count_alerts)"
[[ "$first" == "$second" ]] && echo "   PASS: still $second" || echo "   FAIL: $first -> $second"

echo "4. SQL vs prototype (PASS = no rows):"
"${Q[@]}" --format=pretty "${WINDOW[@]}" < "$REPO_ROOT/detection/scoring/verify_prototype.sql"

echo "5. Score:"
"${Q[@]}" --format=pretty "${WINDOW[@]}" < "$REPO_ROOT/detection/scoring/score.sql"
