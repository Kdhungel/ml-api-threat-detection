-- Signal: volume and rate. SUPPORTING ONLY: never flags a caller on its own.
-- One row per caller: total requests in the window, and the most requests it
-- sent in any single clock minute (UTC).
--
-- Created as a table function by infra/bigquery/setup.sh. NOT RUN YET.
-- Python reference: detection/prototype/signals.py peak_per_minute().

CREATE OR REPLACE TABLE FUNCTION ml_api_detection.signal_volume_rate(
  window_start TIMESTAMP, window_end TIMESTAMP)
AS (
  WITH per_minute AS (
    SELECT caller_id, TIMESTAMP_TRUNC(request_time, MINUTE) AS minute, COUNT(*) AS n
    FROM ml_api_detection.requests
    WHERE request_time >= window_start AND request_time < window_end  -- partition filter
    GROUP BY caller_id, minute
  )
  SELECT caller_id, SUM(n) AS n_requests, MAX(n) AS peak_per_minute
  FROM per_minute
  GROUP BY caller_id
);
