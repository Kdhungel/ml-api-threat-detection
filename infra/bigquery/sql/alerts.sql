-- Alerts written by the detector: one row per caller, per rule, per window.
--
-- CREATE TABLE IF NOT EXISTS, never OR REPLACE: this table is the record of who
-- was flagged and why, and a re-run of the setup must not wipe it.
-- No expiry: it holds no patient measurements, only caller ids and scores.
-- No require_partition_filter: it stays small, and the detector's MERGE and the
-- scoring query look rows up by window, not by partition.

CREATE TABLE IF NOT EXISTS ml_api_detection.alerts (
  caller_id     STRING    NOT NULL,
  rule          STRING    NOT NULL,   -- realism | near_duplicate | concentration | peak_rate
  score         FLOAT64,              -- the signal value that crossed the threshold
  window_start  TIMESTAMP NOT NULL,
  window_end    TIMESTAMP NOT NULL,
  created_at    TIMESTAMP NOT NULL    -- when the detector run that raised it started
)
PARTITION BY DATE(window_end)
CLUSTER BY caller_id, rule
OPTIONS (labels = __LABELS__, description = "Detector alerts. One row per caller, rule and window. Kept indefinitely.");
