#!/usr/bin/env bash
# Removes every resource the infra/ scripts create. Does not delete the project.
#
# STATUS: not run yet; run after grading.
#
# Asks you to type the project id before deleting anything. Each step skips
# resources that are already gone, so it is safe to run more than once.
# DELETES DATA: both BigQuery datasets (all logs, alerts and test tables) go.
#
# Order: things that call or depend on others first, identities last.
# Needs: roles/owner (or the union of the roles in infra/README.md).

set -uo pipefail   # no -e: keep going when something is already deleted

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/infra/config.sh"
require_project

read -r -p "This deletes all ml-api resources in $PROJECT_ID. Type the project id to continue: " answer
[[ "$answer" == "$PROJECT_ID" ]] || { echo "Cancelled."; exit 1; }

P=(--project="$PROJECT_ID")
step() { echo; echo "== $*"; }
quiet() { "$@" --quiet >/dev/null 2>&1 && echo "   deleted" || echo "   not found or already gone"; }

step "Cloud Scheduler job $SCHEDULER_JOB"
quiet gcloud scheduler jobs delete "$SCHEDULER_JOB" --location="$REGION" "${P[@]}"

step "Cloud Function $FUNCTION_NAME"
quiet gcloud functions delete "$FUNCTION_NAME" --gen2 --region="$REGION" "${P[@]}"

step "Cloud Run service $API_SERVICE"
quiet gcloud run services delete "$API_SERVICE" --region="$REGION" "${P[@]}"

step "Traffic VM $VM_NAME and firewall rule $FIREWALL_RULE"
quiet gcloud compute instances delete "$VM_NAME" --zone="$ZONE" "${P[@]}"
quiet gcloud compute firewall-rules delete "$FIREWALL_RULE" "${P[@]}"

step "Alert policies, notification channel, log-based metrics"
for name in "ml-api: new detector alerts" "ml-api: detector run failed" "ml-api: API requests not logged"; do
  for id in $(gcloud alpha monitoring policies list "${P[@]}" --filter="displayName=\"$name\"" --format='value(name)' 2>/dev/null); do
    quiet gcloud alpha monitoring policies delete "$id" "${P[@]}"
  done
done
for id in $(gcloud beta monitoring channels list "${P[@]}" --filter='displayName="ml-api alerts"' --format='value(name)' 2>/dev/null); do
  quiet gcloud beta monitoring channels delete "$id" --force "${P[@]}"
done
for m in ml-api-alerts-created ml-api-detector-failures ml-api-log-write-failures; do
  quiet gcloud logging metrics delete "$m" "${P[@]}"
done

step "Log sink $SINK_NAME"
quiet gcloud logging sinks delete "$SINK_NAME" "${P[@]}"

# The team's log dataset is never deleted: only ours (LOG_PIPELINE="own") is.
[[ "$LOG_PIPELINE" == "own" ]] && OUR_DATASETS=("$DATASET" "$RAW_DATASET") || OUR_DATASETS=("$DATASET")
step "BigQuery datasets ${OUR_DATASETS[*]} (all tables, views, functions)"
for ds in "${OUR_DATASETS[@]}"; do
  bq --project_id="$PROJECT_ID" rm -r -f -d "$PROJECT_ID:$ds" >/dev/null 2>&1 && echo "   deleted $ds" || echo "   $ds not found"
done

step "Secrets"
quiet gcloud secrets delete "$KEY_HASHES_SECRET" "${P[@]}"
quiet gcloud secrets delete "$TRAFFIC_KEYS_SECRET" "${P[@]}"

step "Artifact Registry repository $AR_REPO and build source bucket"
quiet gcloud artifacts repositories delete "$AR_REPO" --location="$REGION" "${P[@]}"
gcloud storage rm -r "gs://$PROJECT_ID-ml-api-build-src" "${P[@]}" >/dev/null 2>&1 \
  && echo "   bucket deleted" || echo "   bucket not found"

step "Project-level role bindings of the ml-api service accounts"
remove_binding() {   # sa id, role
  gcloud projects remove-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$(sa_email "$1")" \
    --role="$2" --condition=None --quiet >/dev/null 2>&1 && echo "   removed $2 from $1" || true
}
remove_binding "$FUNCTION_SA" roles/bigquery.jobUser
remove_binding "$API_SA" roles/logging.logWriter
for role in roles/logging.logWriter roles/artifactregistry.writer roles/storage.objectViewer; do
  remove_binding "$BUILD_SA" "$role"
done

step "Service accounts"
for sa in "$SCHEDULER_SA" "$FUNCTION_SA" "$API_SA" "$BUILD_SA" "$VM_SA"; do
  quiet gcloud iam service-accounts delete "$(sa_email "$sa")" "${P[@]}"
done

echo
echo "Done. Left in place on purpose: the project, its enabled APIs, and anything"
echo "Google creates by itself (for example Cloud Functions' gcf-artifacts repository"
echo "and source bucket). Check Billing > Reports over the next day for any remaining cost."
