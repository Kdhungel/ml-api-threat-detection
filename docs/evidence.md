# Evidence checklist

Screenshots to take while running the scripts, in run order. Page names are the Google Cloud console's left-menu paths. Before saving any screenshot, **check that it shows no API key, no secret value and no personal email address**; crop or blur them if it does.

Suggested file names: `NN-short-name.png`, numbered as below.

## Step 1 and 2: BigQuery setup and verification

1. **BigQuery > Studio**, Explorer panel expanded: both datasets `ml_api_detection` and `ml_api_logs_raw` with their tables, views and routines visible.
2. **BigQuery > Studio > ml_api_detection > Details tab**: Data location `northamerica-northeast2`, and the labels `project: ml-api-threat`, `owner: kritish`.
3. **BigQuery > Studio > ml_api_logs_raw > Details tab**: Default partition expiration **90 days**.
4. **BigQuery > Studio > ml_api_detection > request_logs > Details tab**: partitioned by DAY on `request_time`, clustered by `caller_id`, "Require partition filter: true".
5. **Terminal** running `bash infra/bigquery/verify.sh`: the dry-run byte estimate, then "PASS: still N" (no duplicates after the rerun).
6. **Terminal**, same run: the prototype comparison returning **no rows**.
7. **Terminal**, same run: the score table (attackers caught per variant, 0 hospitals wrongly flagged, the clinic in "not enough data", both hard negatives cleared).
8. **BigQuery > Studio > Job history (Personal history)**, one detection job opened: bytes processed and bytes billed, under the 1 GB cap.

## Step 3 and 4: sink and API

9. **Logging > Log Router**: sink `ml-api-logs-to-bq`, destination `bigquery.googleapis.com/projects/.../datasets/ml_api_logs_raw`, filter on `logs/api_requests`.
10. **IAM & Admin > Service Accounts**: the `ml-api-*` service accounts (model, build at this point; all five by the end).
11. **Artifact Registry > Repositories > ml-api-images**: the `ml-api-model` image with its content-hash tag; repository location Toronto and labels.
12. **Cloud Build > History**: the build marked successful, with the build's service account `ml-api-build` visible in the build details.
13. **Security > Secret Manager > ml-api-key-hashes**: the Versions tab and labels. **Do not open "View secret value".**
14. **Cloud Run > ml-api-model > Revisions tab**: the service account `ml-api-model`, container image, "Maximum instances 3", "Minimum instances 0".
15. **Cloud Run > ml-api-model > Variables & Secrets** (in the revision details): `API_KEY_HASHES` referencing secret `ml-api-key-hashes:latest`, and `LOG_NAME=api_requests`.
16. **Cloud Run > ml-api-model > Security tab**: authentication setting (public, with the API's own key check), and labels on the service.

## Step 5: first logs

17. **Terminal**: the test `curl` returning a prediction, and a second call with a wrong key returning `{"error": "invalid or missing API key"}` (401). Blur the key.
18. **Logging > Logs Explorer**, query `logName="projects/cloud-computing-project-510701/logs/api_requests"`: one entry expanded, showing the flat `jsonPayload` fields (`caller_id`, the features with decimals, `prediction`, `confidence`, `latency_ms`). No key appears anywhere.
19. **BigQuery > Studio > ml_api_logs_raw > api_requests > Details tab**: partitioned by `timestamp`, partition expiration 90 days, require partition filter.
20. **BigQuery > Studio**, query `SELECT * FROM ml_api_detection.requests_live WHERE request_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 DAY) LIMIT 10`: the flattened columns.

## Step 6: live traffic

21. **Compute Engine > VM instances**: `ml-api-traffic` **Running**, with labels, during the run.
22. **Terminal** running `infra/traffic/vm.sh`: the client's summary of responses by status code per caller.
23. **Compute Engine > VM instances**: `ml-api-traffic` **Stopped** after the script ends.
24. **VPC network > Firewall**: rule `ml-api-allow-iap-ssh`, source `35.235.240.0/20`, port 22, target tag `ml-api-traffic`.
25. **Logging > Logs Explorer**, same query as 18, histogram showing the burst of live traffic during the run.

## Step 7: live detection

26. **Terminal** running `bash infra/bigquery/run_window.sh`: the live score (bulk attacker, edge finder and slow mimic caught; the hospital cleared).
27. **BigQuery > Studio**, query `SELECT * FROM ml_api_detection.alerts ORDER BY created_at DESC LIMIT 20`: the alert rows.

## Step 8: scheduled detector

28. **Cloud Run functions (Cloud Functions) > ml-api-detector > Details**: runtime service account `ml-api-detector`, "Require authentication", maximum instances 1, labels.
29. **Cloud Scheduler > ml-api-detector-daily**: schedule `0 6 * * *` (UTC), target the function URL, auth "OIDC token" with `ml-api-scheduler`.
30. **Cloud Scheduler > ml-api-detector-daily > Force run**, then the job's "Last run" status **Success**.
31. **Logging > Logs Explorer**, query `resource.labels.service_name="ml-api-detector" jsonPayload.event="alert_created"`: entries with `rule`, `score`, `caller_ref` (a hash), **no raw caller id**.
32. **Logging > Logs Explorer**, `jsonPayload.event="detector_run_completed"`: `bytes_processed`, `bytes_billed`, `alerts_inserted`.

## Step 9: alerting

33. **Logging > Logs-based Metrics**: `ml-api-alerts-created`, `ml-api-detector-failures`, `ml-api-log-write-failures`.
34. **Monitoring > Alerting**: the three `ml-api:` policies, with the email channel attached.
35. **Monitoring > Alerting > Incidents**: an incident opened by "ml-api: new detector alerts" after the forced run (if it fires).
36. Your mail client: the notification email (blur the address).

## Step 10: dashboard

37. **Looker Studio**, page "Traffic": requests per caller over time and the caller table.
38. **Looker Studio**, page "Alerts": callers flagged, alerts by rule, the alert table.

## Least privilege and cost

39. **IAM & Admin > IAM**, filtered to `ml-api`: each service account and its roles (no Owner or Editor on any of them).
40. **Billing > Reports**, filtered by label `project = ml-api-threat`: the cost of the run.

## Step 11: teardown

41. **Terminal** running `bash infra/teardown.sh`: each step reporting "deleted".
42. **Cloud Run**, **Compute Engine > VM instances** and **BigQuery > Studio**: no `ml-api` resources left.
