# Infrastructure

**Status (6 December 2026).** Steps 1 and 2 have run: `bigquery/setup.sh` and `verify.sh` pass (the BigQuery detector matches the Python prototype caller by caller, and reruns add no duplicate alerts). Step 8 has run: the detector function is deployed, only the scheduler account may call it (anonymous calls get 403), and the daily 06:00 UTC schedule ran it successfully. The two access grants Editor cannot make (scheduler may invoke the function; function may read the team log table) were run once by the project owner. Step 9 has run: log-based metrics, an email channel and two alert policies (new alerts, failed runs); a test run on a new window created 16 alerts and their log entries. Step 7 has run (6 December): `REQUESTS_SOURCE="live"`, `setup.sh` rerun, and the deployed function called on that day's window flagged the VM caller (realism 0.031, peak rate 182 per minute, concentration 99.8%) and sent the alert email. Step 6 was done by hand rather than with `vm.sh`, because the team's API accepts only one key: a VM without a service account sent 600 requests (all 200) and was then deleted. Step 10: the dashboard views exist; the Looker Studio report is built by hand following `docs/dashboard.md`.

**Which API and logs.** The team's API (Cloud Run service `prediction-api`) and its log sink (`api-logs-bigquery` into `cloud_run_logs`) were already running and write exactly the columns the detector expects. So `LOG_PIPELINE="team"` in `config.sh`: detection reads that table through the view `requests_live` (only `prediction-api` rows) and never changes, redeploys or deletes the team's API, sink or dataset. In this mode `api/deploy.sh` and `logging/sink.sh` refuse to run, and `teardown.sh` deletes only `ml_api_detection`. This repository's `api/` remains the local test version; `LOG_PIPELINE="own"` deploys it with its own sink instead.

All settings live in `config.sh` (project `cloud-computing-project-510701`, region `northamerica-northeast2`). Every script reads it, is safe to run more than once, and stops with a clear message if the Google Cloud CLI is missing or you are not signed in. `teardown.sh` removes everything. `RESOURCES.md` lists what each script creates and what it costs.

## Before you start

1. Install the Google Cloud CLI (`gcloud` and `bq`): `brew install --cask gcloud-cli`, then `gcloud auth login`.
2. Make sure billing is enabled on the project.
3. Locally, from the repository root:
   ```bash
   python3 -m venv .venv && .venv/bin/pip install -r traffic/requirements.txt -r api/requirements-dev.txt
   .venv/bin/python traffic/generate.py                 # generated logs and ground truth
   .venv/bin/python detection/prototype/evaluate.py     # expected results for the SQL check
   .venv/bin/python traffic/live/callers.py make-keys   # one key per live caller
   ```

## Run order

| Step | Command | What it does |
|---|---|---|
| 1 | `bash infra/bigquery/setup.sh` | Datasets in Toronto, generated data loaded, alerts table, `requests` view, signal functions, dashboard views |
| 2 | `bash infra/bigquery/verify.sh` | Runs the detector on the generated week, reruns it (no duplicates), compares with the Python prototype (pass = no rows), prints the score |
| 3 | `bash infra/logging/sink.sh` | Only with `LOG_PIPELINE="own"`: routes our API's log (`LOG_NAME`) into `ml_api_logs_raw` |
| 4 | `bash infra/api/deploy.sh` | Only with `LOG_PIPELINE="own"`: builds our API image with Cloud Build and deploys it to Cloud Run |
| 5 | one test call (see below), wait 2 to 5 minutes, then `bash infra/bigquery/setup.sh` again | Only with `LOG_PIPELINE="own"`: the first log entry makes the sink create its table; the rerun sets its 90-day expiry and creates `requests_live` |
| 6 | `bash infra/traffic/vm.sh` | Runs the live callers from a small VM for `DEMO_MINUTES` against `LOGS_SERVICE`, loads their ground truth, stops the VM. With the team's API, the keys in `traffic/live/out/keys.local.json` must be keys that API accepts |
| 7 | set `REQUESTS_SOURCE="live"` in `config.sh`, run `bash infra/bigquery/setup.sh`, then `bash infra/bigquery/run_window.sh` | Detection and score on today's live traffic |
| 8 | `bash infra/function/deploy.sh` | Detector function and daily schedule |
| 9 | `ALERT_EMAIL=you@example.com bash infra/monitoring/alerting.sh` (needs `gcloud components install alpha beta`) | Log-based metrics and email alert policies |
| 10 | follow `docs/dashboard.md` | Looker Studio report (manual) |
| 11 | `bash infra/teardown.sh` | Removes every resource above (asks for the project id first) |

Test call for step 5 (uses the first hospital key from `traffic/live/out/keys.local.json`; never paste the key anywhere else):

```bash
URL=$(gcloud run services describe ml-api-model --region=northamerica-northeast2 --format='value(status.url)')
KEY=$(python3 -c "import json; print(json.load(open('traffic/live/out/keys.local.json'))[0]['key'])")
curl -s -X POST "$URL/predict" -H "X-API-Key: $KEY" -H 'Content-Type: application/json' \
  -d '{"features": [17.99,10.38,122.8,1001,0.1184,0.2776,0.3001,0.1471,0.2419,0.07871,1.095,0.9053,8.589,153.4,0.006399,0.04904,0.05373,0.01587,0.03003,0.006193,25.38,17.33,184.6,2019,0.1622,0.6656,0.7119,0.2654,0.4601,0.1189]}'
```

## Roles the person running each script needs

Project **Owner** covers everything. With narrower roles:

| Script | Roles on the project |
|---|---|
| `bigquery/setup.sh`, `verify.sh`, `run_window.sh` | BigQuery Admin (Service Usage Admin only if the BigQuery API is not enabled yet) |
| `logging/sink.sh` | Logs Configuration Writer, BigQuery Admin |
| `api/deploy.sh` | Artifact Registry Admin, Cloud Build Editor, Cloud Run Admin, Secret Manager Admin, Storage Admin, Service Account Admin, Service Account User, Project IAM Admin, Service Usage Admin |
| `traffic/vm.sh` | Compute Admin, Compute OS Admin Login, IAP-secured Tunnel User, Service Account Admin, Service Account User, Secret Manager Admin, BigQuery Admin |
| `function/deploy.sh` | Cloud Functions Admin, Cloud Run Admin, Cloud Scheduler Admin, Service Account Admin, Service Account User, Project IAM Admin, BigQuery Admin |
| `monitoring/alerting.sh` | Logs Configuration Writer, Monitoring Editor |
| `teardown.sh` | Owner |

## Identities the scripts create (one per service, least privilege)

| Service account | Used by | Roles |
|---|---|---|
| `ml-api-model` | Cloud Run API | Logs Writer (project); Secret Accessor on `ml-api-key-hashes` only |
| `ml-api-build` | Cloud Build | Logs Writer; Artifact Registry Writer; Storage Object Viewer. On its own repository and bucket for the API; project-wide for function builds (see notes on why) |
| `ml-api-detector` | Cloud Function | BigQuery Job User (project); Data Viewer on both datasets; Data Editor on the `alerts` table only |
| `ml-api-scheduler` | Cloud Scheduler | Invoker on the detector function only |
| `ml-api-traffic` | traffic VM | Secret Accessor on `ml-api-traffic-keys` only (plus Cloud Run Invoker on the API if `API_PUBLIC=false`) |

No default service account runs anything. The log sink writes as its own Google-managed identity, which gets Data Editor on `ml_api_logs_raw` only.

## Requirements on the API's logs (already met by `api/`)

- Log name `LOG_NAME` (`api_requests`, placeholder until confirmed). Only request rows go to it.
- One entry per patient, flat snake_case fields: `caller_id`, `request_time`, `source_ip`, the 30 feature names, `prediction`, `confidence`, `latency_ms`.
- All features and `confidence` written as decimals (`0.0`, never `0`).
