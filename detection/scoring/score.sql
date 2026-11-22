-- Scores the detector's alerts for one window against the ground truth.
-- Test data only: ground truth exists only for generated logs and live traffic runs.
-- Reads ground_truth_active, which setup.sh points at ground_truth (generated)
-- or ground_truth_live (live run), following REQUESTS_SOURCE.
--
-- Query parameters: @window_start, @window_end (TIMESTAMP), the same window the
-- detector ran on. For the generated week: 2026-10-05 00:00 to 2026-10-12 00:00 UTC.
--
-- Outcome per caller:
--   flagged          the caller has at least one alert in this window
--                    (supporting rules only exist alongside a strong one)
--   not enough data  no alert and under 30 requests: realism could not run,
--                    so the caller is neither caught nor cleared
--   cleared          no alert, and both strong signals could run
--
-- Output: one row per line of the report, in four sections.
-- NOT RUN YET.

WITH
volume AS (
  SELECT caller_id, n_requests
  FROM ml_api_detection.signal_volume_rate(@window_start, @window_end)
),
flags AS (
  SELECT caller_id, STRING_AGG(rule, ',' ORDER BY rule) AS rules
  FROM ml_api_detection.alerts
  WHERE window_start = @window_start AND window_end = @window_end
  GROUP BY caller_id
),
per_caller AS (
  SELECT
    g.caller_id,
    g.is_attacker,
    IF(g.is_attacker, CONCAT(g.profile, ':', g.variant), g.variant) AS label,
    IFNULL(v.n_requests, 0) AS n_requests,
    f.rules,
    CASE
      WHEN f.caller_id IS NOT NULL THEN 'flagged'
      WHEN IFNULL(v.n_requests, 0) < 30 THEN 'not enough data'
      ELSE 'cleared'
    END AS outcome
  FROM ml_api_detection.ground_truth_active AS g
  LEFT JOIN volume AS v USING (caller_id)
  LEFT JOIN flags AS f USING (caller_id)
)

-- 1. Attackers, per variant: caught and missed.
SELECT
  '1 attackers' AS section,
  label AS item,
  COUNTIF(outcome = 'flagged') AS caught,
  COUNTIF(outcome != 'flagged') AS missed,
  COUNT(*) AS total,
  STRING_AGG(DISTINCT rules, ' | ') AS detail
FROM per_caller
WHERE is_attacker
GROUP BY label

UNION ALL

-- 2. Hospitals wrongly flagged (false positives). The headline number.
SELECT
  '2 false positives',
  'hospitals wrongly flagged',
  COUNTIF(outcome = 'flagged'),
  NULL,
  COUNT(*),
  STRING_AGG(IF(outcome = 'flagged', CONCAT(label, ' (', rules, ')'), NULL), ', ')
FROM per_caller
WHERE NOT is_attacker

UNION ALL

-- 3. Not enough data: neither caught nor cleared.
SELECT
  '3 not enough data',
  IF(is_attacker, 'attacker', 'hospital'),
  NULL,
  NULL,
  COUNT(*),
  STRING_AGG(CONCAT(label, ' (', CAST(n_requests AS STRING), ' requests)'), ', ')
FROM per_caller
WHERE outcome = 'not enough data'
GROUP BY is_attacker

UNION ALL

-- 4. The hard negatives, reported by name.
SELECT
  '4 hard negatives',
  label,
  IF(outcome = 'flagged', 1, 0),
  NULL,
  1,
  CONCAT(outcome, IF(rules IS NULL, '', CONCAT(' (', rules, ')')))
FROM per_caller
WHERE label IN ('new_mississauga', 'lab_24h_hamilton')

ORDER BY section, item;
