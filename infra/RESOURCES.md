# Resources and costs

Every resource below is created by a script in `infra/` and removed by `infra/teardown.sh`. All are in project `cloud-computing-project-510701`, region `northamerica-northeast2` (Toronto), and carry the labels `project=ml-api-threat` and `owner=kritish` where the resource type supports labels.

**Costs are approximate**, from Google's public list prices and free tiers as understood when this was written. **Not verified** for the Toronto region or against this billing account: check the Google Cloud pricing calculator and **Billing > Reports** (filter by label `project=ml-api-threat`).

| Script | Resource | Name | Labels | Cost while running | Cost while idle |
|---|---|---|---|---|---|
| `bigquery/setup.sh` | BigQuery dataset | `ml_api_detection` (tables, views, table functions) | yes | queries: about 60 MB per detection run; the first 1 TiB of queries a month is free, then about US$6.25 per TiB | storage about US$0.02 per GiB a month; this data is under 0.1 GiB |
| `bigquery/setup.sh` | BigQuery dataset | `ml_api_logs_raw` (90-day partition expiry) | yes | as above | as above; raw logs delete themselves after 90 days |
| `logging/sink.sh` | Log sink | `ml-api-logs-to-bq` | not supported | Cloud Logging ingestion: first 50 GiB a month free (a 10-minute demo writes a few MB) | none |
| `api/deploy.sh` | Artifact Registry repository | `ml-api-images` | yes | none | 0.5 GB free, then about US$0.10 per GB a month (one image is roughly 0.5 GB) |
| `api/deploy.sh` | Cloud Storage bucket | `<project>-ml-api-build-src` (objects deleted after 7 days) | yes | none | a few MB, effectively free |
| `api/deploy.sh` | Cloud Build | builds of the API image | n/a | build minutes beyond the free allowance are a few cents each | none |
| `api/deploy.sh` | Secret | `ml-api-key-hashes` | yes | about US$0.03 per 10,000 accesses | about US$0.06 per active version a month (a few versions are free) |
| `api/deploy.sh` | Cloud Run service | `ml-api-model` (min 0, max 3 instances) | yes | free tier covers about 2 million requests and 180,000 vCPU-seconds a month; a demo stays inside it | none: scales to zero |
| `api/deploy.sh` | Service accounts | `ml-api-model`, `ml-api-build` | not supported | free | free |
| `traffic/vm.sh` | Compute Engine VM | `ml-api-traffic` (e2-small) | yes | roughly US$0.02 to 0.03 an hour, plus a few tenths of a cent an hour for its external address | **stopped by the script**: only its 10 GB disk, roughly US$0.40 to 0.50 a month |
| `traffic/vm.sh` | Firewall rule | `ml-api-allow-iap-ssh` | not supported | free | free |
| `traffic/vm.sh` | Secret | `ml-api-traffic-keys` | yes | as above | as above |
| `traffic/vm.sh` | Service account | `ml-api-traffic` | not supported | free | free |
| `function/deploy.sh` | Cloud Function (2nd gen, runs on Cloud Run) | `ml-api-detector` (max 1 instance) | yes | one short run a day, inside the free tier | none: scales to zero |
| `function/deploy.sh` | Cloud Scheduler job | `ml-api-detector-daily` | not supported | 3 jobs per billing account are free, then about US$0.10 per job a month | same |
| `function/deploy.sh` | Service accounts | `ml-api-detector`, `ml-api-scheduler` | not supported | free | free |
| `monitoring/alerting.sh` | Log-based metrics | `ml-api-alerts-created`, `ml-api-detector-failures`, `ml-api-log-write-failures` | not supported | free at this volume | free |
| `monitoring/alerting.sh` | Alert policies | 3 policies, `ml-api: ...` | yes (user labels) | Cloud Monitoring may charge a small monthly amount per alert condition under current pricing; check | same |
| `monitoring/alerting.sh` | Notification channel | email, `ml-api alerts` | yes (user labels) | free | free |

**Expected total for a demo** (one deploy, one 10-minute VM run, a few days of daily detection): well under US$1 beyond free tiers. The largest standing costs are the stopped VM's disk and any alert-condition charge. `teardown.sh` removes both.

**Created by Google, not by the scripts** (left after teardown, small): the Cloud Functions build repository (`gcf-artifacts`) and source bucket, and the default Cloud Build logs. Delete them by hand if you want a completely clean project.
