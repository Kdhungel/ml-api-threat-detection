-- Signal: concentration (busiest-hour share). SUPPORTING ONLY: it only counts
-- when realism or near-duplicate has already flagged the same caller.
-- One row per caller: the share of all its requests in the window that fall in
-- its single busiest clock hour (UTC). Asks "did it all happen at once?".
--
-- Clock hours (TIMESTAMP_TRUNC, UTC), not a sliding 60 minutes, to match the
-- Python prototype. A burst that straddles an hour boundary is split in two.
--
-- Created as a table function by infra/bigquery/setup.sh. NOT RUN YET.
-- Python reference: detection/prototype/signals.py busiest_hour_share().

CREATE OR REPLACE TABLE FUNCTION ml_api_detection.signal_concentration(
  window_start TIMESTAMP, window_end TIMESTAMP)
AS (
  WITH per_hour AS (
    SELECT caller_id, TIMESTAMP_TRUNC(request_time, HOUR) AS hour, COUNT(*) AS n
    FROM ml_api_detection.requests
    WHERE request_time >= window_start AND request_time < window_end  -- partition filter
    GROUP BY caller_id, hour
  )
  SELECT caller_id, MAX(n) / SUM(n) AS busiest_hour_share
  FROM per_hour
  GROUP BY caller_id
);
