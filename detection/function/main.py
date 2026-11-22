"""Cloud Function: runs the detector for one window and records alerts.

STATUS: NOT RUN YET. Written against the Cloud Functions (2nd gen) Python
runtime and the BigQuery client library; not deployed or tested on GCP.

Called over HTTPS by Cloud Scheduler (daily) with an OIDC token. The request
body is optional JSON:
  {}                                        last 7 complete UTC days
  {"window_end": "2026-10-12T00:00:00Z"}    7 days ending there (used for tests)
  {"window_end": "...", "window_days": 3}   any length

What it does:
  1. Runs sql/detect_alerts.sql (a copy of detection/queries/detect_alerts.sql,
     placed there by infra/function/deploy.sh) as one BigQuery MERGE. The MERGE
     inserts one alert per caller, rule and window, and never duplicates one,
     so a retried or repeated run is harmless.
  2. Reads back the alerts this run inserted and writes one structured log
     entry per alert. The log-based metric and alert policy in infra/monitoring
     count those entries.

Logging rules: logs are JSON lines on stdout (Cloud Run turns them into
structured entries with a severity). They never contain a raw caller id or any
patient data: callers appear only as a short one-way hash ("caller_ref").
Responders look up the full alert in BigQuery, which has its own access control.
"""

import hashlib
import json
import os
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

import functions_framework
from google.cloud import bigquery

PROJECT_ID = os.environ["PROJECT_ID"]
DATASET = os.environ.get("DATASET", "ml_api_detection")
LOCATION = os.environ.get("BQ_LOCATION", "northamerica-northeast2")
MAX_BYTES_BILLED = int(os.environ.get("MAX_BYTES_BILLED", "1000000000"))  # 1 GB per job

DETECT_SQL = (Path(__file__).parent / "sql" / "detect_alerts.sql").read_text()

client = bigquery.Client(project=PROJECT_ID, location=LOCATION)


def log(severity, event, message, **fields):
    """One structured log entry. Cloud Run reads `severity` and `message`."""
    print(json.dumps({"severity": severity, "event": event, "message": message, **fields}),
          file=sys.stdout, flush=True)


def caller_ref(caller_id):
    """Short one-way reference, so logs can be correlated without exposing the id."""
    return hashlib.sha256(caller_id.encode()).hexdigest()[:12]


def parse_window(body):
    days = int(body.get("window_days", 7))
    if not 1 <= days <= 31:
        raise ValueError("window_days must be between 1 and 31")
    if body.get("window_end"):
        end = datetime.fromisoformat(body["window_end"].replace("Z", "+00:00")).astimezone(timezone.utc)
    else:  # default: the last 7 complete UTC days, ending at today's midnight
        end = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    return end - timedelta(days=days), end


def job_config(params):
    # maximum_bytes_billed: BigQuery refuses (and does not bill) any job that
    # would read more than this, so a mistake cannot run up a large bill.
    return bigquery.QueryJobConfig(
        query_parameters=params,
        maximum_bytes_billed=MAX_BYTES_BILLED,
        labels={"component": "ml-api-detector", "project": "ml-api-threat", "owner": "kritish"},
    )


@functions_framework.http
def run_detection(request):
    started = time.monotonic()
    try:
        window_start, window_end = parse_window(request.get_json(silent=True) or {})
    except (ValueError, TypeError) as e:
        log("WARNING", "bad_request", f"Rejected request: {e}")
        return {"error": str(e)}, 400

    run_time = datetime.now(timezone.utc).replace(microsecond=0)
    window = {"window_start": window_start.isoformat(), "window_end": window_end.isoformat()}
    params = [
        bigquery.ScalarQueryParameter("window_start", "TIMESTAMP", window_start),
        bigquery.ScalarQueryParameter("window_end", "TIMESTAMP", window_end),
        bigquery.ScalarQueryParameter("run_time", "TIMESTAMP", run_time),
    ]

    try:
        merge = client.query(DETECT_SQL, job_config=job_config(params))
        merge.result()

        # The alerts this run inserted carry created_at = run_time.
        new = client.query(
            f"""SELECT caller_id, rule, score FROM `{PROJECT_ID}.{DATASET}.alerts`
                WHERE window_start = @window_start AND window_end = @window_end
                  AND created_at = @run_time""",
            job_config=job_config(params),
        ).result()
        new_alerts = list(new)
    except Exception as e:  # logged without request data, then reported as a failure
        log("ERROR", "detector_run_failed", f"Detection run failed: {type(e).__name__}", **window)
        return {"error": "detection run failed"}, 500

    for row in new_alerts:
        log("WARNING", "alert_created", f"Detector alert: {row.rule}",
            rule=row.rule, score=row.score, caller_ref=caller_ref(row.caller_id), **window)

    summary = {
        **window,
        "alerts_inserted": len(new_alerts),
        "bytes_processed": merge.total_bytes_processed,
        "bytes_billed": merge.total_bytes_billed,
        "seconds": round(time.monotonic() - started, 1),
    }
    log("INFO", "detector_run_completed", "Detection run completed", **summary)
    return summary, 200
