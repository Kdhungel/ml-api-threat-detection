#!/usr/bin/env bash
# Cloud Logging sink: copies the API's request logs into BigQuery.
#
# STATUS: not used. Only for LOG_PIPELINE="own"; the project uses the team's sink.
#
# The API (api/app/logs.py) writes one structured entry per patient to the log
# LOG_NAME. This sink sends every entry of that log, and nothing else, to the
# RAW_DATASET dataset. With --use-partitioned-tables the sink creates ONE table,
# named after the log, partitioned by day on the entry's timestamp (which the
# API sets to the request time). The table appears with the first entry; then
# run infra/bigquery/setup.sh again to set its expiry and create the live view.
#
# Log sinks do not support labels.
# Safe to run more than once: creates the sink, or updates it if it exists.
# Run after infra/bigquery/setup.sh (the dataset must exist).
# Needs: roles/logging.configWriter and roles/bigquery.admin on the project.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$REPO_ROOT/infra/config.sh"
require_project

if [[ "$LOG_PIPELINE" != "own" ]]; then
  echo "LOG_PIPELINE is \"$LOG_PIPELINE\" in infra/config.sh: detection reads the team's API logs," >&2
  echo "so this script is not needed and would duplicate the team's log sink. Nothing done." >&2
  exit 1
fi

DESTINATION="bigquery.googleapis.com/projects/$PROJECT_ID/datasets/$RAW_DATASET"
FILTER="logName=\"projects/$PROJECT_ID/logs/$LOG_NAME\""

gcloud services enable logging.googleapis.com --project="$PROJECT_ID"

if gcloud logging sinks describe "$SINK_NAME" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Updating sink $SINK_NAME"
  gcloud logging sinks update "$SINK_NAME" "$DESTINATION" --log-filter="$FILTER" \
    --use-partitioned-tables --project="$PROJECT_ID"
else
  echo "Creating sink $SINK_NAME"
  gcloud logging sinks create "$SINK_NAME" "$DESTINATION" --log-filter="$FILTER" \
    --use-partitioned-tables --description="API request logs to BigQuery ($LOG_NAME)" \
    --project="$PROJECT_ID"
fi

# The sink writes as its own Google-managed identity. Least privilege: it may
# edit data in the raw dataset only, nothing else in the project.
WRITER="$(gcloud logging sinks describe "$SINK_NAME" --project="$PROJECT_ID" --format='value(writerIdentity)')"
echo "Granting $WRITER write access to $RAW_DATASET only"
bq --project_id="$PROJECT_ID" --location="$REGION" query --use_legacy_sql=false --quiet \
  --maximum_bytes_billed="$MAX_BYTES_BILLED" \
  "GRANT \`roles/bigquery.dataEditor\` ON SCHEMA \`$PROJECT_ID.$RAW_DATASET\` TO \"${WRITER}\"" >/dev/null

echo "Done. Entries in log '$LOG_NAME' will land in $RAW_DATASET."
