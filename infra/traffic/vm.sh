#!/usr/bin/env bash
# Runs the live traffic client (traffic/live/callers.py) from a small Compute
# Engine VM against the deployed API, then STOPS the VM.
#
# STATUS: not used as is. The team's API accepts one key, so the 6 December
# VM run (one caller, 600 requests) followed the same steps by hand with
# gcloud compute ssh/scp and a VM without a service account.
#
# Creates or updates (safe to run more than once):
#   - service account VM_SA: may read the secret TRAFFIC_KEYS_SECRET, nothing else
#   - secret TRAFFIC_KEYS_SECRET from traffic/live/out/keys.local.json (the raw
#     caller keys; only the VM's account can read them)
#   - firewall rule FIREWALL_RULE: SSH (port 22) only from Google's IAP range,
#     only to this VM's network tag. No SSH from the open internet.
#   - VM VM_NAME (VM_MACHINE, Debian 12, labelled, Shielded VM, OS Login), started
#     if it is stopped
# Then: copies the client to the VM, runs it for DEMO_MINUTES at DEMO_SPEED,
# copies ground_truth_live.csv and run_summary.csv back to traffic/live/out/vm_run/,
# loads the ground truth into BigQuery (ground_truth_live), and stops the VM.
# The VM is stopped even if a step fails (trap on exit). A stopped VM costs only
# its disk.
#
# Before running:  traffic/live/out/keys.local.json must hold keys the API accepts.
#   LOG_PIPELINE="own":  .venv/bin/python traffic/live/callers.py make-keys, then
#                        bash infra/api/deploy.sh (the API gets the matching hashes).
#   LOG_PIPELINE="team": keys registered in the team's API by its owner.
# Needs: roles/compute.admin, roles/iam.serviceAccountUser on VM_SA,
#        roles/iap.tunnelResourceAccessor, roles/secretmanager.admin, roles/bigquery.admin.
# Run:  bash infra/traffic/vm.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$REPO_ROOT/infra/config.sh"
require_project

KEYS_FILE="$REPO_ROOT/traffic/live/out/keys.local.json"
[[ -f "$KEYS_FILE" ]] || { echo "Missing $KEYS_FILE. Run: .venv/bin/python traffic/live/callers.py make-keys" >&2; exit 1; }
VM_EMAIL="$(sa_email "$VM_SA")"
SSH=(gcloud compute ssh "$VM_NAME" --zone="$ZONE" --project="$PROJECT_ID" --tunnel-through-iap --quiet)
SCP=(gcloud compute scp --zone="$ZONE" --project="$PROJECT_ID" --tunnel-through-iap --quiet)

echo "Enabling APIs"
gcloud services enable compute.googleapis.com secretmanager.googleapis.com iap.googleapis.com \
  --project="$PROJECT_ID"

# LOGS_SERVICE is the API whose logs detection reads: the team's or ours (config.sh).
API_URL="$(gcloud run services describe "$LOGS_SERVICE" --region="$REGION" --project="$PROJECT_ID" \
  --format='value(status.url)')"
[[ -n "$API_URL" ]] || { echo "API $LOGS_SERVICE not found in $REGION." >&2; exit 1; }

# ---------------------------------------------------------------- identity and secret

echo "Service account and secret"
ensure_sa "$VM_SA" "ml-api traffic VM"
put_secret "$TRAFFIC_KEYS_SECRET" "$KEYS_FILE"
gcloud secrets add-iam-policy-binding "$TRAFFIC_KEYS_SECRET" --member="serviceAccount:$VM_EMAIL" \
  --role="roles/secretmanager.secretAccessor" --project="$PROJECT_ID" >/dev/null
if [[ "$API_PUBLIC" != "true" ]]; then   # private API: the VM's account must be allowed to call it
  gcloud run services add-iam-policy-binding "$LOGS_SERVICE" --region="$REGION" --project="$PROJECT_ID" \
    --member="serviceAccount:$VM_EMAIL" --role="roles/run.invoker" >/dev/null
  IDENTITY_FLAG="--gcp-identity"
else
  IDENTITY_FLAG=""
fi

# ---------------------------------------------------------------- network

if ! gcloud compute firewall-rules describe "$FIREWALL_RULE" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Creating firewall rule $FIREWALL_RULE (SSH from IAP only)"
  gcloud compute firewall-rules create "$FIREWALL_RULE" --project="$PROJECT_ID" --network=default \
    --direction=INGRESS --action=ALLOW --rules=tcp:22 --source-ranges=35.235.240.0/20 \
    --target-tags="$VM_NAME" --description="SSH to the ml-api traffic VM through IAP only"
fi

# ---------------------------------------------------------------- VM

status="$(gcloud compute instances describe "$VM_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
  --format='value(status)' 2>/dev/null || true)"
if [[ -z "$status" ]]; then
  echo "Creating VM $VM_NAME"
  gcloud compute instances create "$VM_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
    --machine-type="$VM_MACHINE" --image-family=debian-12 --image-project=debian-cloud \
    --boot-disk-size=10GB --boot-disk-type=pd-standard \
    --service-account="$VM_EMAIL" --scopes=cloud-platform \
    --tags="$VM_NAME" --labels="$LABELS" \
    --shielded-secure-boot --shielded-vtpm --shielded-integrity-monitoring \
    --metadata=enable-oslogin=TRUE
elif [[ "$status" != "RUNNING" ]]; then
  echo "Starting VM $VM_NAME (was $status)"
  gcloud compute instances start "$VM_NAME" --zone="$ZONE" --project="$PROJECT_ID"
fi

stop_vm() {
  echo "Stopping VM $VM_NAME"
  gcloud compute instances stop "$VM_NAME" --zone="$ZONE" --project="$PROJECT_ID" --quiet || true
}
trap stop_vm EXIT

echo "Waiting for SSH"
for i in $(seq 1 30); do
  "${SSH[@]}" --command=true >/dev/null 2>&1 && break
  [[ $i == 30 ]] && { echo "VM not reachable over IAP SSH." >&2; exit 1; }
  sleep 10
done

# ---------------------------------------------------------------- run

echo "Copying the client"
BUNDLE="$(mktemp -d)"
mkdir -p "$BUNDLE/traffic/live"
cp "$REPO_ROOT/traffic/generate.py" "$REPO_ROOT/traffic/requirements.txt" "$BUNDLE/traffic/"
cp "$REPO_ROOT/traffic/live/callers.py" "$BUNDLE/traffic/live/"
tar -czf "$BUNDLE.tgz" -C "$BUNDLE" traffic
"${SCP[@]}" "$BUNDLE.tgz" "$VM_NAME:~/client.tgz"
rm -rf "$BUNDLE" "$BUNDLE.tgz"

echo "Running the client for $DEMO_MINUTES minutes at speed $DEMO_SPEED against $API_URL"
"${SSH[@]}" --command="set -e
  rm -rf ~/client && mkdir ~/client && tar -xzf ~/client.tgz -C ~/client
  command -v python3 >/dev/null && python3 -c 'import venv' 2>/dev/null || { sudo apt-get update -qq; sudo apt-get install -y -qq python3-venv; }
  [ -d ~/venv ] || python3 -m venv ~/venv
  ~/venv/bin/pip install -q -r ~/client/traffic/requirements.txt
  mkdir -p ~/client/traffic/live/out
  gcloud secrets versions access latest --secret=$TRAFFIC_KEYS_SECRET --project=$PROJECT_ID > ~/client/traffic/live/out/keys.local.json
  chmod 600 ~/client/traffic/live/out/keys.local.json
  ~/venv/bin/python ~/client/traffic/live/callers.py run --url $API_URL --minutes $DEMO_MINUTES --speed $DEMO_SPEED $IDENTITY_FLAG
  rm -f ~/client/traffic/live/out/keys.local.json"

echo "Copying results back"
mkdir -p "$REPO_ROOT/traffic/live/out/vm_run"
"${SCP[@]}" "$VM_NAME:~/client/traffic/live/out/ground_truth_live.csv" \
  "$VM_NAME:~/client/traffic/live/out/run_summary.csv" "$REPO_ROOT/traffic/live/out/vm_run/"

# ---------------------------------------------------------------- ground truth

echo "Loading the live ground truth into $DATASET.ground_truth_live"
bq --project_id="$PROJECT_ID" --location="$REGION" load --replace --source_format=CSV \
  --skip_leading_rows=1 --max_bad_records=0 \
  "$PROJECT_ID:$DATASET.ground_truth_live" "$REPO_ROOT/traffic/live/out/vm_run/ground_truth_live.csv"

echo "Done. Run summary: traffic/live/out/vm_run/run_summary.csv"
echo "Next: wait a few minutes for the logs to reach BigQuery, set REQUESTS_SOURCE=\"live\" in"
echo "infra/config.sh, run infra/bigquery/setup.sh, then run the detector on today's window."
