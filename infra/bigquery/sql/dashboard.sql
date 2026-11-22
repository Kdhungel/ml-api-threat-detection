-- Views for the Looker Studio dashboard (docs/dashboard.md). NOT RUN YET.
--
-- Looker Studio sends plain queries without a date filter, and the request
-- tables refuse queries without one. So these views carry their own fixed
-- filter: the last 90 days, the same as the raw log retention.
-- (The generated week, 5 to 11 October 2026, stays inside that window until
-- early January 2027.)
-- The labels placeholder is replaced by setup.sh with the labels from infra/config.sh.

-- Requests per caller per day, with the share of malignant predictions.
CREATE OR REPLACE VIEW ml_api_detection.dashboard_traffic
OPTIONS (labels = __LABELS__, description = "Daily requests per caller, last 90 days. For Looker Studio.")
AS
SELECT
  DATE(request_time) AS day,
  caller_id,
  COUNT(*) AS requests,
  COUNTIF(prediction = 'malignant') AS malignant_predictions,
  AVG(confidence) AS mean_confidence
FROM ml_api_detection.requests
WHERE request_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 90 DAY)  -- partition filter
GROUP BY day, caller_id;

-- Every alert, with the caller's true identity where ground truth exists (test
-- runs only; NULL for real customers).
CREATE OR REPLACE VIEW ml_api_detection.dashboard_alerts
OPTIONS (labels = __LABELS__, description = "Detector alerts with ground-truth labels when known. For Looker Studio.")
AS
SELECT
  a.window_start,
  a.window_end,
  DATE(a.window_end) AS window_end_day,
  a.created_at,
  a.caller_id,
  a.rule,
  a.score,
  g.profile AS true_profile,
  g.variant AS true_variant,
  g.is_attacker AS truly_attacker
FROM ml_api_detection.alerts AS a
LEFT JOIN ml_api_detection.ground_truth_active AS g USING (caller_id);
