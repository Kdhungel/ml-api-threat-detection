-- One row: each feature's spread (population standard deviation) in the model's
-- training data. The near-duplicate signal divides every feature by it, so that
-- area (hundreds) and smoothness (around 0.1) count equally in a distance.
-- Loaded from traffic/output/feature_scale.csv. Comes from the training data,
-- not from traffic, so it is the same for generated and live logs.
-- CREATE OR REPLACE: reproducible from the training data.

CREATE OR REPLACE TABLE ml_api_detection.feature_scale (
  mean_radius FLOAT64, mean_texture FLOAT64, mean_perimeter FLOAT64, mean_area FLOAT64,
  mean_smoothness FLOAT64, mean_compactness FLOAT64, mean_concavity FLOAT64,
  mean_concave_points FLOAT64, mean_symmetry FLOAT64, mean_fractal_dimension FLOAT64,
  radius_error FLOAT64, texture_error FLOAT64, perimeter_error FLOAT64, area_error FLOAT64,
  smoothness_error FLOAT64, compactness_error FLOAT64, concavity_error FLOAT64,
  concave_points_error FLOAT64, symmetry_error FLOAT64, fractal_dimension_error FLOAT64,
  worst_radius FLOAT64, worst_texture FLOAT64, worst_perimeter FLOAT64, worst_area FLOAT64,
  worst_smoothness FLOAT64, worst_compactness FLOAT64, worst_concavity FLOAT64,
  worst_concave_points FLOAT64, worst_symmetry FLOAT64, worst_fractal_dimension FLOAT64
)
OPTIONS (labels = __LABELS__, description = "Training-data spread of each feature (STDDEV_POP), one row.");
