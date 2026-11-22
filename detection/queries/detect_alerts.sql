-- Detection run: computes every signal for one window and records alerts.
--
-- Query parameters:
--   @window_start, @window_end  TIMESTAMP  the window, start included, end excluded
--   @run_time                   TIMESTAMP  this run's start, stored as created_at
--
-- One alert per caller, per rule, per window: the MERGE only inserts rows that
-- are not already there, so rerunning the same window (a retried schedule, a
-- manual rerun) never duplicates alerts.
--
-- Rules. Thresholds come from detection/prototype/thresholds.py and must match
-- detection/prototype/evaluate.py (see notes, 02-decisions):
--   realism          at least 30 requests and realism < 0.92
--   near_duplicate   at least 10 requests, at least 2 chain links, and
--                    links / (n - 1) > 0.05
--   concentration    busiest-hour share > 0.50, ONLY if a rule above fired
--   peak_rate        more than 100 requests in one minute, ONLY if a rule above fired
-- Volume and timing (hours active, weekends) have no rule: measured to separate nobody.
--
-- Run by the Cloud Function (detection/function/main.py). NOT RUN YET.

MERGE ml_api_detection.alerts AS t
USING (
  WITH
  callers AS (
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
  strong AS (
    SELECT caller_id, 'realism' AS rule, realism AS score
    FROM callers
    WHERE n_requests >= 30 AND realism < 0.92
    UNION ALL
    SELECT caller_id, 'near_duplicate', SAFE_DIVIDE(chain_links, comparable)
    FROM callers
    WHERE n_requests >= 10
      AND chain_links >= 2
      AND SAFE_DIVIDE(chain_links, comparable) > 0.05
  ),
  supporting AS (
    SELECT caller_id, 'concentration' AS rule, busiest_hour_share AS score
    FROM callers
    WHERE busiest_hour_share > 0.50
      AND caller_id IN (SELECT caller_id FROM strong)
    UNION ALL
    SELECT caller_id, 'peak_rate', CAST(peak_per_minute AS FLOAT64)
    FROM callers
    WHERE peak_per_minute > 100
      AND caller_id IN (SELECT caller_id FROM strong)
  )
  SELECT caller_id, rule, score FROM strong
  UNION ALL
  SELECT caller_id, rule, score FROM supporting
) AS s
ON  t.caller_id = s.caller_id
AND t.rule = s.rule
AND t.window_start = @window_start
AND t.window_end = @window_end
WHEN NOT MATCHED THEN
  INSERT (caller_id, rule, score, window_start, window_end, created_at)
  VALUES (s.caller_id, s.rule, s.score, @window_start, @window_end, @run_time);
