#!/usr/bin/env bash
# Runs the detector on any window in BigQuery, then scores the alerts against
# the active ground truth. Use it for the live demo, where the window is today.
#
# STATUS: NOT RUN YET.
#
#   bash infra/bigquery/run_window.sh                        today (UTC), 00:00 to 24:00
#   bash infra/bigquery/run_window.sh 2026-10-05 2026-10-12  any window [start, end)
#
# The detection MERGE never duplicates alerts, so running it twice is harmless.
# Scoring reads ground_truth_active, which follows REQUESTS_SOURCE.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$REPO_ROOT/infra/config.sh"
require_project

START="${1:-$(date -u '+%Y-%m-%d')}"
END="${2:-$(python3 -c "import datetime as d; print((d.date.fromisoformat('$START') + d.timedelta(days=1)).isoformat())")}"
WINDOW=(--parameter="window_start:TIMESTAMP:$START 00:00:00" --parameter="window_end:TIMESTAMP:$END 00:00:00")
Q=(bq --project_id="$PROJECT_ID" --location="$REGION" query --use_legacy_sql=false
   --maximum_bytes_billed="$MAX_BYTES_BILLED")

echo "Window $START to $END (UTC), requests from: $REQUESTS_SOURCE"
echo "1. Dry run (bytes the detection query would read):"
# SQL files go in on stdin: as an argument, their leading "-- comment" is read as a bq flag.
"${Q[@]}" --dry_run "${WINDOW[@]}" --parameter="run_time:TIMESTAMP:$(date -u '+%Y-%m-%d %H:%M:%S')" \
  < "$REPO_ROOT/detection/queries/detect_alerts.sql"
echo "2. Detection"
"${Q[@]}" "${WINDOW[@]}" --parameter="run_time:TIMESTAMP:$(date -u '+%Y-%m-%d %H:%M:%S')" \
  < "$REPO_ROOT/detection/queries/detect_alerts.sql"
echo "3. Score"
"${Q[@]}" --format=pretty "${WINDOW[@]}" < "$REPO_ROOT/detection/scoring/score.sql"
