-- Generated request logs (traffic/generate.py), one row per request.
-- Same columns and types the live logs expose through requests_live, so
-- detection queries written against `requests` carry over unchanged.
--
-- CREATE OR REPLACE is deliberate: this data is fully reproducible from the
-- generator's seed, so a re-run rebuilds it from scratch instead of appending.
-- Never use CREATE OR REPLACE on tables holding live data.
--
-- No partition expiry: the generated rows are dated October 2026, and expiry
-- counts from the partition's date, not from the load date.
-- require_partition_filter: every query must say which days it wants, so a
-- forgotten WHERE clause cannot scan (and bill) the whole table.

CREATE OR REPLACE TABLE ml_api_detection.request_logs (
  caller_id                  STRING    NOT NULL,
  request_time               TIMESTAMP NOT NULL,
  source_ip                  STRING,
  mean_radius                FLOAT64,
  mean_texture               FLOAT64,
  mean_perimeter             FLOAT64,
  mean_area                  FLOAT64,
  mean_smoothness            FLOAT64,
  mean_compactness           FLOAT64,
  mean_concavity             FLOAT64,
  mean_concave_points        FLOAT64,
  mean_symmetry              FLOAT64,
  mean_fractal_dimension     FLOAT64,
  radius_error               FLOAT64,
  texture_error              FLOAT64,
  perimeter_error            FLOAT64,
  area_error                 FLOAT64,
  smoothness_error           FLOAT64,
  compactness_error          FLOAT64,
  concavity_error            FLOAT64,
  concave_points_error       FLOAT64,
  symmetry_error             FLOAT64,
  fractal_dimension_error    FLOAT64,
  worst_radius               FLOAT64,
  worst_texture              FLOAT64,
  worst_perimeter            FLOAT64,
  worst_area                 FLOAT64,
  worst_smoothness           FLOAT64,
  worst_compactness          FLOAT64,
  worst_concavity            FLOAT64,
  worst_concave_points       FLOAT64,
  worst_symmetry             FLOAT64,
  worst_fractal_dimension    FLOAT64,
  prediction                 STRING,
  confidence                 FLOAT64,
  latency_ms                 FLOAT64
)
PARTITION BY DATE(request_time)
CLUSTER BY caller_id
OPTIONS (
  labels = __LABELS__,
  require_partition_filter = TRUE,
  description = "Generated request logs from traffic/generate.py. Synthetic test data, not real traffic."
);
