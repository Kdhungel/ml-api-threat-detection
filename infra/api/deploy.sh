#!/usr/bin/env bash
# Builds the model API image and deploys it to Cloud Run in Toronto.
#
# STATUS: not used. Only for LOG_PIPELINE="own"; the project uses the team's API.
#
# Creates or updates (safe to run more than once):
#   - Artifact Registry Docker repository   AR_REPO (labelled)
#   - Cloud Storage bucket for build sources <project>-ml-api-build-src (labelled,
#     objects deleted after 7 days)
#   - service account BUILD_SA: Cloud Build runs as it, not as a default account.
#       roles/logging.logWriter (project), roles/artifactregistry.writer (this repo),
#       roles/storage.objectViewer (the source bucket)
#   - service account API_SA: the API runs as it.
#       roles/logging.logWriter (project) and roles/secretmanager.secretAccessor on
#       KEY_HASHES_SECRET only. Nothing else.
#   - secret KEY_HASHES_SECRET from traffic/live/out/api_key_hashes.json: hashes of
#     the test keys mapped to caller ids. Raw keys never leave your machine here.
#   - the image, tagged with a hash of its contents (skipped if already built)
#   - Cloud Run service API_SERVICE: min API_MIN_INSTANCES, max API_MAX_INSTANCES,
#     labelled, secret mounted as API_KEY_HASHES, logs to LOG_NAME.
#
# Before running:  .venv/bin/python traffic/live/callers.py make-keys
# Needs: roles/owner, or the roles listed in infra/README.md.
# Run:  bash infra/api/deploy.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$REPO_ROOT/infra/config.sh"
require_project

if [[ "$LOG_PIPELINE" != "own" ]]; then
  echo "LOG_PIPELINE is \"$LOG_PIPELINE\" in infra/config.sh: detection reads the team's API logs," >&2
  echo "so this script is not needed and would duplicate the team's API. Nothing done." >&2
  exit 1
fi

HASHES_FILE="$REPO_ROOT/traffic/live/out/api_key_hashes.json"
[[ -f "$HASHES_FILE" ]] || {
  echo "Missing $HASHES_FILE. Run: .venv/bin/python traffic/live/callers.py make-keys" >&2; exit 1; }

BUILD_EMAIL="$(sa_email "$BUILD_SA")"
API_EMAIL="$(sa_email "$API_SA")"
BUCKET="gs://$PROJECT_ID-ml-api-build-src"
REPO_PATH="$REGION-docker.pkg.dev/$PROJECT_ID/$AR_REPO"

echo "Enabling APIs"
gcloud services enable artifactregistry.googleapis.com cloudbuild.googleapis.com run.googleapis.com \
  secretmanager.googleapis.com logging.googleapis.com iam.googleapis.com storage.googleapis.com \
  --project="$PROJECT_ID"

# ---------------------------------------------------------------- identities

echo "Service accounts"
ensure_sa "$BUILD_SA" "ml-api image builds"
ensure_sa "$API_SA" "ml-api model service"

# ---------------------------------------------------------------- repository and bucket

if ! gcloud artifacts repositories describe "$AR_REPO" --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Creating Artifact Registry repository $AR_REPO"
  gcloud artifacts repositories create "$AR_REPO" --repository-format=docker --location="$REGION" \
    --description="ml-api container images" --labels="$LABELS" --project="$PROJECT_ID"
fi

if ! gcloud storage buckets describe "$BUCKET" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Creating build source bucket $BUCKET"
  gcloud storage buckets create "$BUCKET" --location="$REGION" --uniform-bucket-level-access \
    --public-access-prevention --project="$PROJECT_ID"
fi
LIFECYCLE="$(mktemp)"
trap 'rm -f "$LIFECYCLE"' EXIT
echo '{"rule": [{"action": {"type": "Delete"}, "condition": {"age": 7}}]}' > "$LIFECYCLE"
gcloud storage buckets update "$BUCKET" --update-labels="$LABELS" --lifecycle-file="$LIFECYCLE" \
  --project="$PROJECT_ID" >/dev/null

# ---------------------------------------------------------------- permissions

echo "Granting least-privilege roles"
gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$BUILD_EMAIL" \
  --role="roles/logging.logWriter" --condition=None >/dev/null
gcloud artifacts repositories add-iam-policy-binding "$AR_REPO" --location="$REGION" \
  --member="serviceAccount:$BUILD_EMAIL" --role="roles/artifactregistry.writer" --project="$PROJECT_ID" >/dev/null
gcloud storage buckets add-iam-policy-binding "$BUCKET" --member="serviceAccount:$BUILD_EMAIL" \
  --role="roles/storage.objectViewer" --project="$PROJECT_ID" >/dev/null
gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$API_EMAIL" \
  --role="roles/logging.logWriter" --condition=None >/dev/null

echo "Secret $KEY_HASHES_SECRET (key hashes only)"
put_secret "$KEY_HASHES_SECRET" "$HASHES_FILE"
gcloud secrets add-iam-policy-binding "$KEY_HASHES_SECRET" --member="serviceAccount:$API_EMAIL" \
  --role="roles/secretmanager.secretAccessor" --project="$PROJECT_ID" >/dev/null

# ---------------------------------------------------------------- build

# Tag = hash of everything that goes into the image, so an unchanged API is not rebuilt.
TAG="$(cd "$REPO_ROOT/api" && cat Dockerfile requirements.txt app/*.py | shasum -a 256 | cut -c1-12)"
IMAGE="$REPO_PATH/$API_SERVICE:$TAG"
if gcloud artifacts docker images describe "$IMAGE" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Image $IMAGE already built"
else
  echo "Building $IMAGE with Cloud Build (as $BUILD_SA)"
  gcloud builds submit "$REPO_ROOT/api" --config="$REPO_ROOT/api/cloudbuild.yaml" \
    --substitutions="_IMAGE=$IMAGE" \
    --service-account="projects/$PROJECT_ID/serviceAccounts/$BUILD_EMAIL" \
    --gcs-source-staging-dir="$BUCKET/source" \
    --region="$REGION" --project="$PROJECT_ID"
fi

# ---------------------------------------------------------------- deploy

if [[ "$API_PUBLIC" == "true" ]]; then
  ACCESS="--allow-unauthenticated"      # reachable by anyone; the API's X-API-Key check decides
else
  ACCESS="--no-allow-unauthenticated"   # only identities with roles/run.invoker
fi

echo "Deploying Cloud Run service $API_SERVICE"
gcloud run deploy "$API_SERVICE" --image="$IMAGE" --region="$REGION" --project="$PROJECT_ID" \
  --service-account="$API_EMAIL" \
  --min-instances="$API_MIN_INSTANCES" --max-instances="$API_MAX_INSTANCES" \
  --cpu=1 --memory=512Mi --concurrency=40 --timeout=30 --port=8080 \
  --set-secrets="API_KEY_HASHES=$KEY_HASHES_SECRET:latest" \
  --set-env-vars="LOG_NAME=$LOG_NAME,LOG_TARGET=cloud,TRUSTED_PROXY_HOPS=1,MAX_BATCH=100" \
  --labels="$LABELS" "$ACCESS"

URL="$(gcloud run services describe "$API_SERVICE" --region="$REGION" --project="$PROJECT_ID" \
  --format='value(status.url)')"
echo "Health check:"
if [[ "$API_PUBLIC" == "true" ]]; then
  curl -fsS "$URL/healthz" && echo
else
  curl -fsS -H "Authorization: Bearer $(gcloud auth print-identity-token)" "$URL/healthz" && echo
fi
echo "Done. API: $URL"
