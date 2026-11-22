-- Ground truth for the generated logs: who each API key really was.
-- Used only by the scoring query, never by the detection queries.
-- CREATE OR REPLACE for the same reason as request_logs.sql: fully reproducible.

CREATE OR REPLACE TABLE ml_api_detection.ground_truth (
  caller_id      STRING    NOT NULL,
  profile        STRING    NOT NULL,  -- hospital, bulk_attacker, edge_finder, slow_attacker
  variant        STRING,              -- hospital name, or attacker version (naive, stealth, ...)
  actor          STRING,              -- groups keys run by the same party (the slow attackers' 3 keys)
  is_attacker    BOOL      NOT NULL,
  source_ip      STRING,
  first_request  TIMESTAMP,
  last_request   TIMESTAMP,
  n_requests     INT64
)
OPTIONS (
  labels = __LABELS__,
  description = "Ground truth for the generated logs. Synthetic test data."
);
