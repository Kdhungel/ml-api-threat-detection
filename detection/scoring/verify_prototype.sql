-- Checks that the BigQuery signals reproduce the Python prototype, caller by
-- caller, on the generated data. PASS = this query returns no rows.
--
-- Run it after detect_alerts.sql has run on the same window (it compares the
-- outcome and rules too). Query parameters: @window_start, @window_end; for the
-- generated week 2026-10-05 00:00 to 2026-10-12 00:00 UTC.
--
-- Tolerances: realism to 1e-9 (correlations are summed in a different order in
-- BigQuery and NumPy, so the last digits can differ); counts must match exactly.
--
-- Run by infra/bigquery/verify.sh; passes (no rows).

WITH
sql_side AS (
  SELECT
    v.caller_id,
    v.n_requests,
    v.peak_per_minute,
    c.busiest_hour_share,
    r.realism,
    d.chain_links,
    d.comparable
  FROM ml_api_detection.signal_volume_rate(@window_start, @window_end) AS v
  LEFT JOIN ml_api_detection.signal_concentration(@window_start, @window_end) AS c USING (caller_id)
  LEFT JOIN ml_api_detection.signal_realism(@window_start, @window_end) AS r USING (caller_id)
  LEFT JOIN ml_api_detection.signal_near_duplicate(@window_start, @window_end) AS d USING (caller_id)
),
sql_rules AS (
  SELECT caller_id, STRING_AGG(rule, ';' ORDER BY rule) AS rules
  FROM ml_api_detection.alerts
  WHERE window_start = @window_start AND window_end = @window_end
  GROUP BY caller_id
),
sql_outcome AS (
  SELECT
    s.*,
    IFNULL(a.rules, '') AS rules,
    CASE
      WHEN a.caller_id IS NOT NULL THEN 'flagged'
      WHEN s.n_requests < 30 THEN 'not enough data'
      ELSE 'cleared'
    END AS outcome
  FROM sql_side AS s
  LEFT JOIN sql_rules AS a USING (caller_id)
),
expected AS (
  SELECT
    e.* REPLACE (
      -- Python lists rules in firing order; sort them to compare as a set.
      IFNULL((SELECT STRING_AGG(x, ';' ORDER BY x) FROM UNNEST(SPLIT(e.rules, ';')) AS x WHERE x != ''), '')
        AS rules)
  FROM ml_api_detection.prototype_expected AS e
)
SELECT
  COALESCE(e.caller_id, s.caller_id) AS caller_id,
  ARRAY_TO_STRING(ARRAY(
    SELECT problem FROM UNNEST([
      IF(s.caller_id IS NULL, 'missing in SQL', NULL),
      IF(e.caller_id IS NULL, 'missing in prototype', NULL),
      IF(s.n_requests != e.n_requests, 'n_requests', NULL),
      IF(s.peak_per_minute != e.peak_per_minute, 'peak_per_minute', NULL),
      IF(ABS(s.busiest_hour_share - e.busiest_hour_share) > 1e-12, 'busiest_hour_share', NULL),
      IF(e.realism IS NOT NULL AND (s.realism IS NULL OR ABS(s.realism - e.realism) > 1e-9), 'realism', NULL),
      IF(e.chain_links IS NOT NULL AND s.chain_links != e.chain_links, 'chain_links', NULL),
      IF(s.outcome != e.outcome, CONCAT('outcome: sql ', s.outcome, ', prototype ', e.outcome), NULL),
      IF(s.rules != e.rules, CONCAT('rules: sql ', s.rules, ', prototype ', e.rules), NULL)
    ]) AS problem
    WHERE problem IS NOT NULL), '; ') AS mismatches,
  s.realism AS sql_realism,
  e.realism AS prototype_realism,
  s.chain_links AS sql_chain_links,
  e.chain_links AS prototype_chain_links
FROM expected AS e
FULL JOIN sql_outcome AS s USING (caller_id)
WHERE s.caller_id IS NULL
   OR e.caller_id IS NULL
   OR s.n_requests != e.n_requests
   OR s.peak_per_minute != e.peak_per_minute
   OR ABS(s.busiest_hour_share - e.busiest_hour_share) > 1e-12
   OR (e.realism IS NOT NULL AND (s.realism IS NULL OR ABS(s.realism - e.realism) > 1e-9))
   OR (e.chain_links IS NOT NULL AND s.chain_links != e.chain_links)
   OR s.outcome != e.outcome
   OR s.rules != e.rules
ORDER BY caller_id;
