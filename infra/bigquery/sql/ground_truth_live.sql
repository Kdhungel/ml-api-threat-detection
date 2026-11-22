-- Ground truth for a live traffic run (traffic/live/callers.py): which caller_id
-- ran which caller type. Loaded by infra/traffic/vm.sh after each run.
-- Used only by the scoring query, never by the detection queries.
-- CREATE TABLE IF NOT EXISTS here so setup.sh can create it empty; vm.sh replaces
-- its contents with each run's file.

CREATE TABLE IF NOT EXISTS ml_api_detection.ground_truth_live (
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
  description = "Ground truth for the latest live traffic run. Test data."
);
