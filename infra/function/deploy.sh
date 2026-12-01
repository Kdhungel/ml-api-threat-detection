#!/usr/bin/env bash
# Deploys the detector Cloud Function and its daily Cloud Scheduler job, each
# with its own least-privilege service account.
#
# Identities and what each may do:
#   FUNCTION_SA (the function runs as this)
#     - roles/bigquery.jobUser on the project: may run query jobs
#     - roles/bigquery.dataViewer on DATASET: read the requests view, signal
#       functions and feature_scale
#     - roles/bigquery.dataViewer on the raw log TABLE only (RAW_TABLE): a view only
#       works if the reader can also read the table underneath. With
#       LOG_PIPELINE="team" this read grant is the one change made to a team resource.
#     - roles/bigquery.dataEditor on the alerts TABLE only: write alerts, nothing else
#   SCHEDULER_SA (Cloud Scheduler calls the function as this)
#     - permission to invoke this one function, nothing else
#   BUILD_SA (Cloud Build builds the function as this; created by infra/api/deploy.sh)
#     - for function builds it also needs to write to the gcf-artifacts repository
#       and read the function source bucket, which Cloud Functions creates on first
#       deploy; granted project-wide here because those resources do not exist yet
#       (broader than ideal, see notes)
#   The function refuses unauthenticated calls. Scheduler proves who it is with an
#   OIDC token whose audience is the function's URL.
#
# Safe to run more than once: every step creates or updates.
# Run after infra/bigquery/setup.sh (and infra/api/deploy.sh with LOG_PIPELINE="own").
# Needs: roles/owner, or the roles listed in infra/README.md.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$REPO_ROOT/infra/config.sh"
require_project

FN_EMAIL="$(sa_email "$FUNCTION_SA")"
SCHED_EMAIL="$(sa_email "$SCHEDULER_SA")"
BUILD_EMAIL="$(sa_email "$BUILD_SA")"

echo "Enabling APIs"
gcloud services enable cloudfunctions.googleapis.com run.googleapis.com cloudbuild.googleapis.com \
  artifactregistry.googleapis.com cloudscheduler.googleapis.com iam.googleapis.com \
  --project="$PROJECT_ID"

# ---------------------------------------------------------------- service accounts

echo "Service accounts"
ensure_sa "$FUNCTION_SA" "ml-api detector function"
ensure_sa "$SCHEDULER_SA" "ml-api detector scheduler"
ensure_sa "$BUILD_SA" "ml-api image builds"

echo "Granting the function's account its BigQuery permissions"
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:$FN_EMAIL" --role="roles/bigquery.jobUser" --condition=None >/dev/null
BQQ=(bq --project_id="$PROJECT_ID" --location="$REGION" query --use_legacy_sql=false --quiet
     --maximum_bytes_billed="$MAX_BYTES_BILLED")
"${BQQ[@]}" "GRANT \`roles/bigquery.dataViewer\` ON SCHEMA \`$PROJECT_ID.$DATASET\` TO \"serviceAccount:$FN_EMAIL\"" >/dev/null
RAW_GRANT="GRANT \`roles/bigquery.dataViewer\` ON TABLE \`$PROJECT_ID.$RAW_TABLE\` TO \"serviceAccount:$FN_EMAIL\""
if ! "${BQQ[@]}" "$RAW_GRANT" >/dev/null 2>&1; then
  # Needs bigquery.tables.setIamPolicy on the raw table, which a teammate's dataset
  # may not give us. Only live data needs it, so warn and carry on.
  echo "  WARNING: could not grant read on $RAW_TABLE. Live detection needs it. Ask the"
  echo "  dataset owner to run:  bq query --use_legacy_sql=false '$RAW_GRANT'"
fi
"${BQQ[@]}" "GRANT \`roles/bigquery.dataEditor\` ON TABLE \`$PROJECT_ID.$DATASET.alerts\` TO \"serviceAccount:$FN_EMAIL\"" >/dev/null

echo "Granting the build account what function builds need"
for role in roles/logging.logWriter roles/artifactregistry.writer roles/storage.objectViewer; do
  gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$BUILD_EMAIL" \
    --role="$role" --condition=None >/dev/null
done

# ---------------------------------------------------------------- function

# Package the function with its own copy of the detection query.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp "$REPO_ROOT/detection/function/main.py" "$REPO_ROOT/detection/function/requirements.txt" "$STAGE/"
mkdir "$STAGE/sql"
cp "$REPO_ROOT/detection/queries/detect_alerts.sql" "$STAGE/sql/"

# --no-allow-unauthenticated is passed only when creating the function. On a
# redeploy it makes gcloud re-set the access policy, which Editor cannot do; access
# set once stays as it is (private, scheduler only) across redeploys.
AUTH_FLAG=()
gcloud functions describe "$FUNCTION_NAME" --gen2 --region="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1 \
  || AUTH_FLAG=(--no-allow-unauthenticated)
echo "Deploying $FUNCTION_NAME"
gcloud functions deploy "$FUNCTION_NAME" "${AUTH_FLAG[@]}" \
  --gen2 --runtime=python312 --region="$REGION" --project="$PROJECT_ID" \
  --source="$STAGE" --entry-point=run_detection --trigger-http \
  --service-account="$FN_EMAIL" \
  --build-service-account="projects/$PROJECT_ID/serviceAccounts/$BUILD_EMAIL" \
  --set-env-vars="PROJECT_ID=$PROJECT_ID,DATASET=$DATASET,BQ_LOCATION=$REGION,MAX_BYTES_BILLED=$MAX_BYTES_BILLED" \
  --update-labels="$LABELS" \
  --memory=512Mi --timeout=540s --min-instances=0 --max-instances="$FUNCTION_MAX_INSTANCES"

URL="$(gcloud functions describe "$FUNCTION_NAME" --gen2 --region="$REGION" \
  --project="$PROJECT_ID" --format='value(serviceConfig.uri)')"

echo "Allowing only $SCHEDULER_SA to invoke it"
# Reading the policy needs less than changing it, so a binding the project owner
# already added (Editor cannot set it) is detected and left alone.
if gcloud run services get-iam-policy "$FUNCTION_NAME" --region="$REGION" --project="$PROJECT_ID" \
     --format=json | grep -q "serviceAccount:$SCHED_EMAIL"; then
  echo "  already allowed"
else
  gcloud functions add-invoker-policy-binding "$FUNCTION_NAME" --region="$REGION" \
    --project="$PROJECT_ID" --member="serviceAccount:$SCHED_EMAIL" >/dev/null
fi

# ---------------------------------------------------------------- schedule
# Cloud Scheduler jobs do not support labels.

SCHED_ARGS=(--location="$REGION" --project="$PROJECT_ID" --schedule="$SCHEDULE" --time-zone="UTC"
  --uri="$URL" --http-method=POST --message-body='{}'
  --oidc-service-account-email="$SCHED_EMAIL" --oidc-token-audience="$URL")
if gcloud scheduler jobs describe "$SCHEDULER_JOB" --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Updating schedule $SCHEDULER_JOB"
  gcloud scheduler jobs update http "$SCHEDULER_JOB" "${SCHED_ARGS[@]}" --update-headers="Content-Type=application/json"
else
  echo "Creating schedule $SCHEDULER_JOB"
  gcloud scheduler jobs create http "$SCHEDULER_JOB" "${SCHED_ARGS[@]}" --headers="Content-Type=application/json"
fi

echo "Done. Function: $URL"
echo "Run it once by hand (you need roles/run.invoker on it, or project owner):"
echo "  curl -X POST -H \"Authorization: Bearer \$(gcloud auth print-identity-token)\" \\"
echo "       -H 'Content-Type: application/json' -d '{\"window_end\": \"2026-10-12T00:00:00Z\"}' $URL"
