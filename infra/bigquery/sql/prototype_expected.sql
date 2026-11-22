-- The Python prototype's per-caller results on the generated data
-- (detection/prototype/evaluate.py). detection/scoring/verify_prototype.sql
-- compares the SQL signals with these. Test data only.
-- CREATE OR REPLACE: reproducible by rerunning evaluate.py.

CREATE OR REPLACE TABLE ml_api_detection.prototype_expected (
  caller_id           STRING NOT NULL,
  n_requests          INT64,
  realism             FLOAT64,   -- NULL below 30 requests
  chain_links         INT64,     -- NULL below 10 requests
  comparable          INT64,     -- n_requests - 1
  busiest_hour_share  FLOAT64,
  peak_per_minute     INT64,
  outcome             STRING,    -- flagged | cleared | not enough data
  rules               STRING     -- rules fired, separated by ';'
)
OPTIONS (labels = __LABELS__, description = "Prototype results on the generated data, for checking the SQL. Test data only.");
