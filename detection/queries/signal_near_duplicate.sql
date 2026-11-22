-- Signal: near-duplicate chains (the edge finder). One row per caller: how many
-- of its requests end a chain of 4 near requests in a row.
--
-- Steps, per caller, in time order:
--   1. Scale: divide every feature by its spread in the training data
--      (ml_api_detection.feature_scale), so all 30 count equally.
--   2. For each request, find the closest of the previous 5 requests (Euclidean
--      distance over the 30 scaled features). Exact repeats (distance 0) are
--      ignored as retries. On a tie, the most recent request wins.
--   3. "Near" = that closest distance is below 1.69.
--   4. A request is a chain link if it is near, its closest earlier request is
--      near, and THAT one's closest earlier request is near too (depth 3).
--      A corrected typo makes 2 near requests in a row, a double correction 3:
--      neither counts. An edge finder's probes form chains hundreds long.
--
-- 1.69, lookback 5 and depth 3 come from detection/prototype/thresholds.py.
-- The flag rule (at least 2 links AND links / (n - 1) > 0.05, minimum 10
-- requests) is applied in detect_alerts.sql.
--
-- Order of requests: by request_time. Timestamps are recorded to the
-- microsecond; on an exact tie a fingerprint of the feature values decides, so
-- the result is always the same. (The generated data has no such ties.)
--
-- Created as a table function by infra/bigquery/setup.sh. NOT RUN YET.
-- Python reference: detection/prototype/signals.py chain_links_batch().

CREATE OR REPLACE TABLE FUNCTION ml_api_detection.signal_near_duplicate(
  window_start TIMESTAMP, window_end TIMESTAMP)
AS (
  WITH scaled AS (
    SELECT
      r.caller_id,
      r.request_time,
      [r.mean_radius / s.mean_radius, r.mean_texture / s.mean_texture,
       r.mean_perimeter / s.mean_perimeter, r.mean_area / s.mean_area,
       r.mean_smoothness / s.mean_smoothness, r.mean_compactness / s.mean_compactness,
       r.mean_concavity / s.mean_concavity, r.mean_concave_points / s.mean_concave_points,
       r.mean_symmetry / s.mean_symmetry, r.mean_fractal_dimension / s.mean_fractal_dimension,
       r.radius_error / s.radius_error, r.texture_error / s.texture_error,
       r.perimeter_error / s.perimeter_error, r.area_error / s.area_error,
       r.smoothness_error / s.smoothness_error, r.compactness_error / s.compactness_error,
       r.concavity_error / s.concavity_error, r.concave_points_error / s.concave_points_error,
       r.symmetry_error / s.symmetry_error, r.fractal_dimension_error / s.fractal_dimension_error,
       r.worst_radius / s.worst_radius, r.worst_texture / s.worst_texture,
       r.worst_perimeter / s.worst_perimeter, r.worst_area / s.worst_area,
       r.worst_smoothness / s.worst_smoothness, r.worst_compactness / s.worst_compactness,
       r.worst_concavity / s.worst_concavity, r.worst_concave_points / s.worst_concave_points,
       r.worst_symmetry / s.worst_symmetry, r.worst_fractal_dimension / s.worst_fractal_dimension
      ] AS z
    FROM ml_api_detection.requests AS r
    CROSS JOIN ml_api_detection.feature_scale AS s
    WHERE r.request_time >= window_start AND r.request_time < window_end  -- partition filter
  ),
  ordered AS (
    SELECT
      caller_id,
      z,
      ROW_NUMBER() OVER (
        PARTITION BY caller_id
        ORDER BY request_time, FARM_FINGERPRINT(TO_JSON_STRING(z))) AS pos
    FROM scaled
  ),
  with_previous AS (
    SELECT
      caller_id,
      pos,
      z,
      ARRAY_AGG(STRUCT(pos AS pos, z AS z)) OVER (
        PARTITION BY caller_id ORDER BY pos
        ROWS BETWEEN 5 PRECEDING AND 1 PRECEDING) AS previous
    FROM ordered
  ),
  closest AS (
    SELECT
      w.caller_id,
      w.pos,
      (SELECT AS STRUCT c.pos AS parent_pos, c.d
       FROM (
         SELECT
           p.pos,
           SQRT((SELECT SUM(POW(a - p.z[OFFSET(i)], 2))
                 FROM UNNEST(w.z) AS a WITH OFFSET AS i)) AS d
         FROM UNNEST(w.previous) AS p
       ) AS c
       WHERE c.d > 0                       -- exact repeats are retries, ignored
       ORDER BY c.d, c.pos DESC            -- closest; on a tie, the most recent
       LIMIT 1) AS best
    FROM with_previous AS w
  ),
  nearness AS (
    SELECT
      caller_id,
      pos,
      best.parent_pos AS parent_pos,
      IFNULL(best.d < 1.69, FALSE) AS near
    FROM closest
  ),
  links AS (
    SELECT
      a.caller_id,
      a.near AND IFNULL(b.near, FALSE) AND IFNULL(c.near, FALSE) AS is_link
    FROM nearness AS a
    LEFT JOIN nearness AS b ON b.caller_id = a.caller_id AND b.pos = a.parent_pos
    LEFT JOIN nearness AS c ON c.caller_id = b.caller_id AND c.pos = b.parent_pos
  )
  SELECT
    caller_id,
    COUNT(*) AS n_requests,
    COUNTIF(is_link) AS chain_links,
    COUNT(*) - 1 AS comparable          -- requests that have an earlier one to compare with
  FROM links
  GROUP BY caller_id
);
