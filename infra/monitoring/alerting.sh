#!/usr/bin/env bash
# Alert delivery: turns structured log entries into email notifications.
#
#   1. Log-based metrics (counters):
#        ml-api-alerts-created       detector entries with event = "alert_created"
#        ml-api-detector-failures    detector entries with event = "detector_run_failed"
#        ml-api-log-write-failures   API entries with event = "log_write_failed"
#                                    (requests served but not logged: the detector
#                                    would be blind to them)
#   2. An email notification channel (ALERT_EMAIL in infra/config.sh), labelled.
#   3. One alert policy per metric (labelled): notify when the count goes above 0.
#
# Log-based metrics do not support labels.
# Safe to run more than once: metrics, channel and policies are created or updated.
# Run after infra/function/deploy.sh (and infra/api/deploy.sh with LOG_PIPELINE="own").
# Needs the gcloud alpha and beta components: gcloud components install alpha beta
# Needs: roles/logging.configWriter and roles/monitoring.editor on the project.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$REPO_ROOT/infra/config.sh"
require_project
if [[ "$ALERT_EMAIL" == "FILL_ME_IN" ]]; then
  echo "Give the address to notify: ALERT_EMAIL=you@example.com bash infra/monitoring/alerting.sh" >&2; exit 1
fi

gcloud services enable monitoring.googleapis.com logging.googleapis.com --project="$PROJECT_ID"

# Both the function (2nd gen) and the API run on Cloud Run, so their stdout
# entries carry resource.type="cloud_run_revision" and the service name.
service_filter() { echo "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"$1\""; }

ensure_metric() {   # name, service, event, description
  local filter
  filter="$(service_filter "$2") AND jsonPayload.event=\"$3\""
  if gcloud logging metrics describe "$1" --project="$PROJECT_ID" >/dev/null 2>&1; then
    gcloud logging metrics update "$1" --log-filter="$filter" --description="$4" --project="$PROJECT_ID"
  else
    gcloud logging metrics create "$1" --log-filter="$filter" --description="$4" --project="$PROJECT_ID"
  fi
}
echo "Log-based metrics"
ensure_metric ml-api-alerts-created "$FUNCTION_NAME" alert_created "New model-theft alerts recorded by the detector"
ensure_metric ml-api-detector-failures "$FUNCTION_NAME" detector_run_failed "Detector runs that failed"
# Only our API writes log_write_failed events; the team's API does not.
if [[ "$LOG_PIPELINE" == "own" ]]; then
  ensure_metric ml-api-log-write-failures "$API_SERVICE" log_write_failed "API requests served but not logged"
fi

echo "Email notification channel"
CHANNEL="$(gcloud beta monitoring channels list --project="$PROJECT_ID" \
  --filter="type=\"email\" AND labels.email_address=\"$ALERT_EMAIL\"" --format='value(name)' | head -1)"
if [[ -z "$CHANNEL" ]]; then
  CHANNEL="$(gcloud beta monitoring channels create --project="$PROJECT_ID" \
    --display-name="ml-api alerts" --type=email --channel-labels=email_address="$ALERT_EMAIL" \
    --user-labels="$LABELS" --format='value(name)')"
fi

ensure_policy() {   # yaml file
  local file tmp name existing
  file="$1"
  tmp="$(mktemp)"
  sed -e "s|__CHANNEL__|$CHANNEL|g" "$file" > "$tmp"
  name="$(sed -n 's/^displayName: "\(.*\)"$/\1/p' "$file")"
  existing="$(gcloud alpha monitoring policies list --project="$PROJECT_ID" \
    --filter="displayName=\"$name\"" --format='value(name)' | head -1)"
  if [[ -n "$existing" ]]; then
    gcloud alpha monitoring policies update "$existing" --policy-from-file="$tmp" --project="$PROJECT_ID"
  else
    gcloud alpha monitoring policies create --policy-from-file="$tmp" --project="$PROJECT_ID"
  fi
  rm -f "$tmp"
}
echo "Alert policies"
for policy in "$REPO_ROOT"/infra/monitoring/policy_*.yaml; do
  [[ "$LOG_PIPELINE" != "own" && "$policy" == *policy_log_write_failed.yaml ]] && continue
  ensure_policy "$policy"
done

echo "Done. Notifications go to $ALERT_EMAIL."
