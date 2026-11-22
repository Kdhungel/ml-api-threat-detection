# Dashboard (Looker Studio)

Looker Studio reports cannot be created from the command line, so this page gives the data sources (already created by `infra/bigquery/setup.sh`) and the clicks to build the report by hand.

**Status: not built yet.** It needs the BigQuery setup to have run.

## Data sources

Both are views in the `ml_api_detection` dataset, project `cloud-computing-project-510701`.

| View | One row per | Columns |
|---|---|---|
| `dashboard_traffic` | caller and day, last 90 days | `day`, `caller_id`, `requests`, `malignant_predictions`, `mean_confidence` |
| `dashboard_alerts` | alert | `window_start`, `window_end`, `window_end_day`, `created_at`, `caller_id`, `rule`, `score`, `true_profile`, `true_variant`, `truly_attacker` |

The request tables refuse queries without a date filter, so `dashboard_traffic` carries its own 90-day filter. The `true_*` columns come from the active ground truth and are filled only for generated or live test runs.

## Build the report

1. Open https://lookerstudio.google.com and sign in with the account that has access to the project.
2. **Create > Report**. When asked to add data, choose **BigQuery**.
3. Choose **My projects > cloud-computing-project-510701 > ml_api_detection > dashboard_traffic**, then **Add**, then **Add to report**.
4. **Resource > Manage added data sources > Add a data source > BigQuery**, and add **dashboard_alerts** the same way.
5. Rename the report (top left) to `ml-api threat detection`.

### Page 1: Traffic

6. **Insert > Time series chart.** Data source `dashboard_traffic`. Dimension `day`, breakdown dimension `caller_id`, metric `requests` (Sum).
7. **Insert > Table.** Data source `dashboard_traffic`. Dimension `caller_id`. Metrics `requests` (Sum), `malignant_predictions` (Sum), `mean_confidence` (Average). Sort by `requests`, descending.
8. **Insert > Date range control** at the top, so the page can be narrowed (it filters on `day`).

### Page 2: Alerts

9. **Page > New page**, name it `Alerts`.
10. **Insert > Scorecard.** Data source `dashboard_alerts`. Metric: `caller_id` with aggregation **Count Distinct**, labelled `Callers flagged`.
11. **Insert > Bar chart.** Dimension `rule`, metric Record Count. This shows which signals fire most.
12. **Insert > Table.** Dimensions `window_end_day`, `caller_id`, `rule`, `true_profile`, `true_variant`. Metric `score` (Max). Sort by `window_end_day`, descending.
13. **Insert > Drop-down list control**, field `rule`.

### Share and capture

14. **Share** (top right): keep it restricted to your project members. Patient-derived data stays behind Google sign-in.
15. Take the dashboard screenshots listed in `docs/evidence.md`.

## Notes

- **Data credentials:** by default Looker Studio queries with the report owner's credentials. Viewers then see data the owner can see. Leave it that way, or switch to **Viewer's credentials** (Resource > Manage added data sources > Edit) if each viewer must have their own BigQuery access.
- **Cost:** every chart refresh is a BigQuery query against these views, capped by the 90-day filter. Looker Studio caches results for about 12 hours by default.
- **Generated data:** it is dated 5 to 11 October 2026, so it falls out of `dashboard_traffic`'s 90-day window in early January 2027.
