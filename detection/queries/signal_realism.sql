-- Signal: realism. Do radius, perimeter and area move together the way they
-- must in a real lump? One row per caller: the median of 6 rank (Spearman)
-- correlations, for the geometric pairs in the "mean" and "worst" groups.
-- Honest callers score about 0.99; made-up patients about 0.
--
-- BigQuery has no Spearman function, so: rank each value within the caller,
-- then apply CORR (ordinary correlation) to the ranks.
--
-- Ties: Python's rankdata gives tied values the AVERAGE of the ranks they span.
-- BigQuery's RANK() gives them the LOWEST. The average is computed as
--   (lowest rank counting up + highest rank counting up) / 2
--   = (RANK() ascending + n + 1 - RANK() descending) / 2
-- which avoids partitioning by a FLOAT64 value. Edge finders send mostly tied
-- values, so getting this wrong would change their scores.
--
-- A pair with no variation at all (every value identical) has no correlation:
-- CORR gives NaN or NULL. Both become NULL and are left out of the median,
-- matching NumPy's nanmedian. If all 6 are missing, realism is NULL (no score).
--
-- The minimum of 30 requests and the 0.92 threshold are applied in
-- detect_alerts.sql, not here. Created as a table function by
-- infra/bigquery/setup.sh. NOT RUN YET.
-- Python reference: detection/prototype/signals.py realism_batch().

CREATE OR REPLACE TABLE FUNCTION ml_api_detection.signal_realism(
  window_start TIMESTAMP, window_end TIMESTAMP)
AS (
  WITH reqs AS (
    SELECT caller_id, mean_radius, mean_perimeter, mean_area,
           worst_radius, worst_perimeter, worst_area
    FROM ml_api_detection.requests
    WHERE request_time >= window_start AND request_time < window_end  -- partition filter
  ),
  ranked AS (
    SELECT
      caller_id,
      (RANK() OVER (PARTITION BY caller_id ORDER BY mean_radius)
        + COUNT(*) OVER (PARTITION BY caller_id) + 1
        - RANK() OVER (PARTITION BY caller_id ORDER BY mean_radius DESC)) / 2 AS r_mean_radius,
      (RANK() OVER (PARTITION BY caller_id ORDER BY mean_perimeter)
        + COUNT(*) OVER (PARTITION BY caller_id) + 1
        - RANK() OVER (PARTITION BY caller_id ORDER BY mean_perimeter DESC)) / 2 AS r_mean_perimeter,
      (RANK() OVER (PARTITION BY caller_id ORDER BY mean_area)
        + COUNT(*) OVER (PARTITION BY caller_id) + 1
        - RANK() OVER (PARTITION BY caller_id ORDER BY mean_area DESC)) / 2 AS r_mean_area,
      (RANK() OVER (PARTITION BY caller_id ORDER BY worst_radius)
        + COUNT(*) OVER (PARTITION BY caller_id) + 1
        - RANK() OVER (PARTITION BY caller_id ORDER BY worst_radius DESC)) / 2 AS r_worst_radius,
      (RANK() OVER (PARTITION BY caller_id ORDER BY worst_perimeter)
        + COUNT(*) OVER (PARTITION BY caller_id) + 1
        - RANK() OVER (PARTITION BY caller_id ORDER BY worst_perimeter DESC)) / 2 AS r_worst_perimeter,
      (RANK() OVER (PARTITION BY caller_id ORDER BY worst_area)
        + COUNT(*) OVER (PARTITION BY caller_id) + 1
        - RANK() OVER (PARTITION BY caller_id ORDER BY worst_area DESC)) / 2 AS r_worst_area
    FROM reqs
  ),
  pairs AS (
    SELECT
      caller_id,
      COUNT(*) AS n_requests,
      [CORR(r_mean_radius, r_mean_perimeter),
       CORR(r_mean_radius, r_mean_area),
       CORR(r_mean_perimeter, r_mean_area),
       CORR(r_worst_radius, r_worst_perimeter),
       CORR(r_worst_radius, r_worst_area),
       CORR(r_worst_perimeter, r_worst_area)] AS correlations
    FROM ranked
    GROUP BY caller_id
  ),
  one_per_pair AS (
    SELECT caller_id, n_requests, IF(IS_NAN(c), NULL, c) AS c
    FROM pairs, UNNEST(correlations) AS c
  )
  SELECT DISTINCT
    caller_id,
    n_requests,
    PERCENTILE_CONT(c, 0.5) OVER (PARTITION BY caller_id) AS realism  -- exact median, NULLs ignored
  FROM one_per_pair
);
