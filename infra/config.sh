# Shared settings for every script in infra/. Each script sources this file.
#
# ALERT_EMAIL is given when running infra/monitoring/alerting.sh (see below).

PROJECT_ID="cloud-computing-project-510701"
REGION="northamerica-northeast2"      # Toronto: patient-derived data stays in Canada
ZONE="northamerica-northeast2-a"      # for the traffic VM

# Labels on every resource that supports them (gcloud format, and BigQuery format).
LABELS="project=ml-api-threat,owner=kritish"
BQ_LABELS='[("project", "ml-api-threat"), ("owner", "kritish")]'

# ---------------------------------------------------------------- BigQuery
# BigQuery names cannot contain hyphens, so datasets use underscores.
DATASET="ml_api_detection"            # views, signal functions, alerts, test data
RAW_RETENTION_DAYS=90                # raw logs hold patient measurements; see notes
MAX_BYTES_BILLED=1000000000           # 1 GB cap on every query job

# What the `requests` view (and the ground truth used for scoring) reads:
# "generated" = traffic/generate.py output, "live" = the API's logs via the sink.
REQUESTS_SOURCE="generated"

# ---------------------------------------------------------------- logging
# Only used with LOG_PIPELINE="own" (below). The team's API logs to stdout and
# its sink filters on jsonPayload.caller_id instead.
# Our API writes request rows to this log, our sink filters on it and names its
# BigQuery table after it.
LOG_NAME="api_requests"
SINK_NAME="ml-api-logs-to-bq"

# ---------------------------------------------------------------- model API (Cloud Run)
AR_REPO="ml-api-images"               # Artifact Registry (Docker) repository
API_SERVICE="ml-api-model"
API_SA="ml-api-model"                 # runtime identity: log writer + one secret
BUILD_SA="ml-api-build"               # Cloud Build identity (no default build account)
API_MAX_INSTANCES=3
API_MIN_INSTANCES=0
KEY_HASHES_SECRET="ml-api-key-hashes" # {sha256(key): caller_id}, read by the API
# true = anyone may reach the URL and the API's own X-API-Key check decides.
# false = only identities with the invoker role (use if an org policy forbids public access).
API_PUBLIC="true"

# ---------------------------------------------------------------- which API and logs detection reads
# "team": the team's API (Cloud Run service prediction-api) and its log sink
#         api-logs-bigquery, which writes to cloud_run_logs.run_googleapis_com_stdout.
#         These scripts only READ that table. They never change, deploy over or
#         delete the team's API, sink or dataset. api/deploy.sh and sink.sh refuse to run.
# "own":  this repository's api/ deployed by api/deploy.sh, with its own sink (sink.sh)
#         into ml_api_logs_raw, which these scripts manage.
LOG_PIPELINE="team"
if [[ "$LOG_PIPELINE" == "team" ]]; then
  RAW_DATASET="cloud_run_logs"
  RAW_TABLE="cloud_run_logs.run_googleapis_com_stdout"
  LOGS_SERVICE="prediction-api"       # the sink table can hold other services' logs: keep only this one
else
  RAW_DATASET="ml_api_logs_raw"
  RAW_TABLE="ml_api_logs_raw.${LOG_NAME//[\/.]/_}"   # the sink names its table after the log name
  LOGS_SERVICE="$API_SERVICE"
fi

# ---------------------------------------------------------------- detector (Cloud Function)
FUNCTION_NAME="ml-api-detector"
FUNCTION_SA="ml-api-detector"
FUNCTION_MAX_INSTANCES=1
SCHEDULER_SA="ml-api-scheduler"
SCHEDULER_JOB="ml-api-detector-daily"
SCHEDULE="0 6 * * *"                  # daily, 06:00 UTC

# ---------------------------------------------------------------- live traffic VM
VM_NAME="ml-api-traffic"
VM_SA="ml-api-traffic"
VM_MACHINE="e2-small"
TRAFFIC_KEYS_SECRET="ml-api-traffic-keys"   # raw caller keys, readable only by the VM
FIREWALL_RULE="ml-api-allow-iap-ssh"
DEMO_MINUTES=10
DEMO_SPEED=1

# ---------------------------------------------------------------- monitoring
# Given at run time so no personal address is stored in the repository:
#   ALERT_EMAIL=you@example.com bash infra/monitoring/alerting.sh
ALERT_EMAIL="${ALERT_EMAIL:-FILL_ME_IN}"

# ---------------------------------------------------------------- shared helpers

sa_email() { echo "$1@$PROJECT_ID.iam.gserviceaccount.com"; }

require_project() {
  for tool in gcloud bq; do
    command -v "$tool" >/dev/null || {
      echo "'$tool' not found. Install the Google Cloud CLI: brew install --cask gcloud-cli" >&2; exit 1; }
  done
  if [[ -z "$(gcloud auth list --filter=status:ACTIVE --format='value(account)')" ]]; then
    echo "Not signed in. Run: gcloud auth login" >&2; exit 1
  fi
}

ensure_sa() {   # id, display name
  if gcloud iam service-accounts describe "$(sa_email "$1")" --project="$PROJECT_ID" >/dev/null 2>&1; then
    echo "  service account $1 exists"
  else
    echo "  creating service account $1"
    gcloud iam service-accounts create "$1" --display-name="$2" --project="$PROJECT_ID"
  fi
}

# Add a secret version from a local file, only if it differs from the latest one,
# so re-running does not pile up identical versions.
put_secret() {   # secret id, local file
  if ! gcloud secrets describe "$1" --project="$PROJECT_ID" >/dev/null 2>&1; then
    gcloud secrets create "$1" --replication-policy=user-managed --locations="$REGION" \
      --labels="$LABELS" --project="$PROJECT_ID"
  fi
  local latest
  latest="$(gcloud secrets versions access latest --secret="$1" --project="$PROJECT_ID" 2>/dev/null | shasum -a 256 | cut -d' ' -f1 || true)"
  if [[ "$latest" != "$(shasum -a 256 < "$2" | cut -d' ' -f1)" ]]; then
    gcloud secrets versions add "$1" --data-file="$2" --project="$PROJECT_ID" >/dev/null
    echo "  secret $1: new version added"
  else
    echo "  secret $1: unchanged"
  fi
}
