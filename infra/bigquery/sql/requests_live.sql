-- Flattened view of the live logs: one column per field, with exactly the same
-- names and types as ml_api_detection.request_logs.
--
-- The Cloud Logging sink writes each log entry's JSON fields under jsonPayload
-- and partitions its table by the entry's `timestamp`. request_time is taken from
-- that `timestamp` (the moment the log was written, milliseconds after the
-- request), not from jsonPayload.request_time: filters on the partition column
-- are what make require_partition_filter and partition pruning work through
-- this view.
--
-- Every number is CAST to FLOAT64 in case the sink inferred a whole-number type
-- for a field (see the "decimals, never 0" requirement in the notes).
--
-- __RAW_TABLE__ and __LOGS_SERVICE__ are replaced by setup.sh with RAW_TABLE and
-- LOGS_SERVICE from infra/config.sh (the sink table can hold other services' logs),
-- and the labels placeholder with the labels from infra/config.sh.

CREATE OR REPLACE VIEW ml_api_detection.requests_live
OPTIONS (labels = __LABELS__, description = "Live API logs, one column per field. Same columns as request_logs.")
AS
SELECT
  jsonPayload.caller_id                                  AS caller_id,
  timestamp                                              AS request_time,
  jsonPayload.source_ip                                  AS source_ip,
  CAST(jsonPayload.mean_radius AS FLOAT64)               AS mean_radius,
  CAST(jsonPayload.mean_texture AS FLOAT64)              AS mean_texture,
  CAST(jsonPayload.mean_perimeter AS FLOAT64)            AS mean_perimeter,
  CAST(jsonPayload.mean_area AS FLOAT64)                 AS mean_area,
  CAST(jsonPayload.mean_smoothness AS FLOAT64)           AS mean_smoothness,
  CAST(jsonPayload.mean_compactness AS FLOAT64)          AS mean_compactness,
  CAST(jsonPayload.mean_concavity AS FLOAT64)            AS mean_concavity,
  CAST(jsonPayload.mean_concave_points AS FLOAT64)       AS mean_concave_points,
  CAST(jsonPayload.mean_symmetry AS FLOAT64)             AS mean_symmetry,
  CAST(jsonPayload.mean_fractal_dimension AS FLOAT64)    AS mean_fractal_dimension,
  CAST(jsonPayload.radius_error AS FLOAT64)              AS radius_error,
  CAST(jsonPayload.texture_error AS FLOAT64)             AS texture_error,
  CAST(jsonPayload.perimeter_error AS FLOAT64)           AS perimeter_error,
  CAST(jsonPayload.area_error AS FLOAT64)                AS area_error,
  CAST(jsonPayload.smoothness_error AS FLOAT64)          AS smoothness_error,
  CAST(jsonPayload.compactness_error AS FLOAT64)         AS compactness_error,
  CAST(jsonPayload.concavity_error AS FLOAT64)           AS concavity_error,
  CAST(jsonPayload.concave_points_error AS FLOAT64)      AS concave_points_error,
  CAST(jsonPayload.symmetry_error AS FLOAT64)            AS symmetry_error,
  CAST(jsonPayload.fractal_dimension_error AS FLOAT64)   AS fractal_dimension_error,
  CAST(jsonPayload.worst_radius AS FLOAT64)              AS worst_radius,
  CAST(jsonPayload.worst_texture AS FLOAT64)             AS worst_texture,
  CAST(jsonPayload.worst_perimeter AS FLOAT64)           AS worst_perimeter,
  CAST(jsonPayload.worst_area AS FLOAT64)                AS worst_area,
  CAST(jsonPayload.worst_smoothness AS FLOAT64)          AS worst_smoothness,
  CAST(jsonPayload.worst_compactness AS FLOAT64)         AS worst_compactness,
  CAST(jsonPayload.worst_concavity AS FLOAT64)           AS worst_concavity,
  CAST(jsonPayload.worst_concave_points AS FLOAT64)      AS worst_concave_points,
  CAST(jsonPayload.worst_symmetry AS FLOAT64)            AS worst_symmetry,
  CAST(jsonPayload.worst_fractal_dimension AS FLOAT64)   AS worst_fractal_dimension,
  jsonPayload.prediction                                 AS prediction,
  CAST(jsonPayload.confidence AS FLOAT64)                AS confidence,
  CAST(jsonPayload.latency_ms AS FLOAT64)                AS latency_ms
FROM `__RAW_TABLE__`
WHERE resource.labels.service_name = '__LOGS_SERVICE__'
  AND jsonPayload.caller_id IS NOT NULL;
