# Detecting model theft through a prediction API

A cloud computing group project on Google Cloud. A breast cancer classifier is served as an API to hospitals. This repository logs every prediction request, stores the logs in BigQuery and detects callers whose behaviour looks like **model extraction** (copying the model by querying it) rather than normal clinical use.

**Status.** Everything that runs locally is built and tested. On Google Cloud, the BigQuery detector is set up and verified: it reproduces the Python prototype caller by caller on the generated week. It reads live logs from the team's prediction API. The detector Cloud Function is deployed and runs daily on Cloud Scheduler. Email alerting is set up. Live traffic has been run twice: on 29 November (four callers on a parallel test stack) and on 6 December (a Compute Engine VM sending 600 requests to `prediction-api`, flagged on three signals with no hospitals wrongly flagged). Detection now reads the live logs, and the dashboard views are in BigQuery; see [infra/README.md](infra/README.md).

## The case study

A Canadian health-tech company serves a breast cancer classifier to hospitals. A hospital sends 30 measurements of a lump and receives "malignant" or "benign" with a confidence. Anyone with an API key can also send thousands of made-up measurements, record the answers and train their own copy of the model. Each such request looks normal on its own. The theft only shows in the pattern of one caller's requests over time, so detection has to look at behaviour across many requests.

Patient-derived data stays in Canada: every resource is in `northamerica-northeast2` (Toronto).

## Architecture

```mermaid
flowchart LR
    H[Hospitals and test callers] -->|POST /predict, X-API-Key| API[Cloud Run: prediction-api]
    API -->|one structured entry per patient| CL[Cloud Logging]
    CL -->|log sink| RAW[(BigQuery: cloud_run_logs)]
    RAW -->|requests_live| V[requests view]
    GEN[Generated week of logs] --> V
    SCH[Cloud Scheduler, daily] -->|OIDC| FN[Cloud Function: ml-api-detector]
    V --> SIG[Signal table functions: realism, near-duplicate chains, concentration, rate]
    SIG --> FN
    FN -->|MERGE, no duplicates| AL[(BigQuery: alerts)]
    FN -->|alert_created, hashed caller| CL
    CL --> MON[Log-based metrics and alert policies] --> MAIL[Email]
    AL --> LS[Looker Studio dashboard]
```

- **API**: the team's FastAPI service `prediction-api` on Cloud Run checks the `X-API-Key` header, maps it to an opaque `caller_id` and writes one structured log entry per patient. This repository's `api/` is a compatible version with the same request and log format (SHA-256 key hashes from Secret Manager), used for local tests and deployable with `LOG_PIPELINE="own"` in `infra/config.sh`.
- **Logs to BigQuery**: the team's Cloud Logging sink writes those entries to `cloud_run_logs`. The view `requests_live` flattens them (only `prediction-api` rows) and the view `requests` gives the detection queries one stable name, pointing at the generated data or the live logs.
- **Detection** (`detection/`): four signals, each a BigQuery table function. A Cloud Function, run daily by Cloud Scheduler, computes them for the last 7 days and writes alerts with a single `MERGE`, so reruns never duplicate an alert.
- **Alerting** (`infra/monitoring/`): log-based metrics on the function's structured logs drive email alert policies for new alerts and failed runs (and lost API logs, with our own API).

## The signals

| Signal | Question it asks | Rule | Minimum requests |
|---|---|---|---|
| Realism | Do radius, perimeter and area move together, as they must in a real lump? Median of 6 rank correlations | flag below 0.92 | 30 |
| Near-duplicate chains | Does each request sit right next to one of the caller's last 5, in chains of 4 or more? This catches the edge finder | flag at 2 or more chain links that are more than 5% of requests | 10 |
| Concentration | Did all the traffic happen in one hour? | above 50%, only alongside a strong signal | none |
| Peak rate | More than 100 requests in one minute? | only alongside a strong signal | none |

Every threshold was chosen from simulated honest callers (20,000 per request count) so that at most 1 honest caller in 1,000 crosses it per window, per signal. Attackers were simulated only afterwards, to check.

## Results

### Generated week (21 hospitals, 13 attacker keys)

From `detection/prototype/evaluate.py` on the output of `traffic/generate.py`. The BigQuery version reproduces it exactly: `infra/bigquery/verify.sh` compared the two caller by caller with no differences, and a rerun of the same window added no duplicate alerts. One run reads 42 MB.

| Caller type | Keys | Caught |
|---|---|---|
| Bulk attacker (random values, fast) | 1 | 1 |
| Edge finder: naive, jittered, jitter-all | 3 | 3 |
| Slow attacker with weak spots (all hours, impossible patients) | 3 | 3 |
| Slow attacker, correlation only (hospital timing, impossible patients) | 3 | 3 |
| Slow attacker, stealth (hospital timing, realistic patients) | 3 | **0** |
| **Hospitals wrongly flagged** | 21 | **0** |
| Not enough data (neither caught nor cleared) | 1 | the smallest clinic, 22 requests |

The hard negatives are innocent callers built to look suspicious: a hospital that uploads its backlog on its first afternoon (concentration 68%), and a 24-hour lab. Both were cleared.

### Local live run (real HTTP calls to the API on localhost)

Four callers for 3 minutes at 3 times normal pace, 1,221 requests, all answered. The API's logs were scored with the same detector:

| Caller | Requests | Result |
|---|---|---|
| Hospital | 54 | cleared |
| Bulk attacker | 600 | caught (realism, concentration, peak rate) |
| Edge finder | 529 | caught (realism, near-duplicate, concentration, peak rate) |
| Slow mimic | 38 | caught (realism, concentration) |

## Run locally

Requires Python 3.12.

```bash
python3 -m venv .venv
.venv/bin/pip install -r traffic/requirements.txt -r api/requirements-dev.txt

# Generated data and the detector prototype
.venv/bin/python traffic/generate.py                    # traffic/output/: logs, ground truth, feature scale
.venv/bin/python detection/prototype/evaluate.py        # detector on the generated week, with the score
.venv/bin/python detection/prototype/thresholds.py      # the threshold study (about a minute)

# API tests (no cloud access needed)
.venv/bin/python -m pytest api/tests -q

# Live traffic against a local API
.venv/bin/python traffic/live/callers.py make-keys      # traffic/live/out/: keys and key hashes
cd api && API_KEY_HASHES_FILE=../traffic/live/out/api_key_hashes.json \
  ../.venv/bin/uvicorn app.main:app --port 8080 > ../traffic/live/out/api.log &
cd ..
.venv/bin/python traffic/live/callers.py run --url http://localhost:8080 --minutes 3 --speed 3
.venv/bin/python traffic/live/logs_to_csv.py traffic/live/out/api.log
.venv/bin/python detection/prototype/evaluate.py --data traffic/live/out/local_run
```

To build the container: `docker build -t ml-api-model api/`.

## Run on Google Cloud

Settings are in [infra/config.sh](infra/config.sh). Run these from the repository root, in this order. Each one is safe to run twice. Full details, the test call and the roles each script needs are in [infra/README.md](infra/README.md). What each script creates and what it costs is in [infra/RESOURCES.md](infra/RESOURCES.md).

1. `bash infra/bigquery/setup.sh`
2. `bash infra/bigquery/verify.sh`
3. to 5. Only with our own API (`LOG_PIPELINE="own"`): `bash infra/logging/sink.sh`, `bash infra/api/deploy.sh`, one test call, then `bash infra/bigquery/setup.sh` again. With the team's API (the default) skip them.
6. `bash infra/traffic/vm.sh`
7. Set `REQUESTS_SOURCE="live"`, run `bash infra/bigquery/setup.sh`, then `bash infra/bigquery/run_window.sh`
8. `bash infra/function/deploy.sh`
9. `ALERT_EMAIL=you@example.com bash infra/monitoring/alerting.sh` (the address is not stored in the repository)
10. Dashboard: [docs/dashboard.md](docs/dashboard.md)
11. `bash infra/teardown.sh` when finished

The screenshots to capture along the way are listed in [docs/evidence.md](docs/evidence.md).

## Limitations

- **The stealth attacker is not caught.** A thief who sends realistic patients at hospital pace, during working hours, from unrelated keys and addresses looks like a hospital to every signal. Evading the detector forces them to be slow, to hold several identities and to have realistic patient data. It does not stop them.
- **Tested only on attackers we built.** The detector separates the attacker types in this repository. Real attackers may behave differently. The 1-in-1,000 false alarm rate comes from simulated honest callers, which are only as realistic as the generator. Zero false alarms among 21 hospitals cannot by itself show a 1-in-1,000 rate.
- **Guessed correction rates.** Honest hospitals sometimes resend a corrected record. We assumed 5% single and 1% double corrections; nobody measured the real rates. Under a stress test (20% and 5%), small callers with 20 to 50 requests exceed the false alarm budget (up to 0.9% flagged).
- **caller_id comes from the key.** One key is one caller. An attacker with many keys splits their traffic and weakens every per-caller signal. Linking keys (shared addresses, sign-up details) is not implemented.
- **source_ip limits.** The API takes the last entry of `X-Forwarded-For`, which is what Cloud Run's front end appends. This can only be confirmed once deployed, is wrong if another proxy is put in front without changing `TRUSTED_PROXY_HOPS`, and addresses are easy to rotate. No signal relies on it.
- **The live demo is small and compressed.** It has one hospital, and its time is compressed into minutes, so every caller looks highly concentrated in time. Concentration therefore adds nothing in the demo; the generated week is the real test of the signals over time.
- **The team's API accepts one key.** The 6 December run on `prediction-api` is therefore one caller; the multi-caller live comparison comes from the 29 November test stack, which accepted several keys.

## Out of scope

- Automatic responses: blocking, rate limiting with Cloud Armor, reducing the detail of answers, revoking keys. These are described in the notes as next steps, not built.
- Key issuance, rotation and a customer portal.
- Linking keys that belong to the same party.
- Authorized views, VPC Service Controls and customer-managed encryption keys.
- CI/CD pipelines and automated deployment.
- Retraining or improving the model itself.
- Real patient data, and regulatory certification of any kind.
- Load and performance testing of the API.

## Repository layout

| Path | Contents |
|---|---|
| `api/` | Prediction API (FastAPI), Dockerfile, Cloud Build config, tests |
| `traffic/generate.py` | Generated week of log rows and ground truth |
| `traffic/live/` | Live HTTP traffic client and log converter |
| `detection/prototype/` | Python signals, threshold study, evaluation |
| `detection/queries/` | BigQuery signal table functions and the detection `MERGE` |
| `detection/scoring/` | Scoring against ground truth and the prototype comparison |
| `detection/function/` | Cloud Function that runs detection daily |
| `infra/` | gcloud and bq scripts, resource list, run order |
| `docs/` | Dashboard instructions and the evidence checklist |
