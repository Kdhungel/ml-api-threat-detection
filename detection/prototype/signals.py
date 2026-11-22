"""Detection signals, prototyped in NumPy before porting to BigQuery SQL.

Each signal turns one caller's requests (sorted by time) into one number.
The SQL in detection/queries/ must reproduce these definitions exactly,
including how ties are ranked and which requests are compared.

The batch functions take arrays shaped (callers, requests, 30) so thousands of
simulated callers can be scored at once; the single-caller versions wrap them.
"""

import numpy as np
from scipy.stats import rankdata

FEATURES = [
    "mean_radius", "mean_texture", "mean_perimeter", "mean_area", "mean_smoothness",
    "mean_compactness", "mean_concavity", "mean_concave_points", "mean_symmetry",
    "mean_fractal_dimension", "radius_error", "texture_error", "perimeter_error",
    "area_error", "smoothness_error", "compactness_error", "concavity_error",
    "concave_points_error", "symmetry_error", "fractal_dimension_error", "worst_radius",
    "worst_texture", "worst_perimeter", "worst_area", "worst_smoothness",
    "worst_compactness", "worst_concavity", "worst_concave_points", "worst_symmetry",
    "worst_fractal_dimension",
]

# Radius, perimeter and area are tied together by geometry, so these are the only
# pairs the realism signal uses (see notes, 02-decisions).
GEOMETRIC_PAIRS = [
    (FEATURES.index(a), FEATURES.index(b)) for a, b in [
        ("mean_radius", "mean_perimeter"), ("mean_radius", "mean_area"),
        ("mean_perimeter", "mean_area"), ("worst_radius", "worst_perimeter"),
        ("worst_radius", "worst_area"), ("worst_perimeter", "worst_area"),
    ]
]

LOOKBACK = 5     # near-duplicate: compare each request with the caller's previous 5
CHAIN_DEPTH = 3  # near-duplicate: a link needs 4 near requests in a row


def feature_scale(X_train):
    """Spread of each feature in the model's training data (population standard
    deviation, STDDEV_POP in BigQuery). Dividing by it puts all 30 features on
    the same footing before measuring distances."""
    return X_train.std(axis=0)


# ---------------------------------------------------------------- realism

def _pearson_rows(a, b):
    a = a - a.mean(axis=1, keepdims=True)
    b = b - b.mean(axis=1, keepdims=True)
    denom = np.sqrt((a * a).sum(axis=1) * (b * b).sum(axis=1))
    with np.errstate(invalid="ignore", divide="ignore"):
        return np.where(denom > 0, (a * b).sum(axis=1) / denom, np.nan)


def realism_batch(F):
    """Median of the 6 geometric-pair rank (Spearman) correlations, per caller.

    Ties get the average of the ranks they span (rankdata's default). SQL's RANK()
    gives ties the lowest rank instead, so the SQL must average explicitly.
    A pair with no variation at all (every value identical) gives NaN and is
    left out of the median.
    """
    scores = []
    for i, j in GEOMETRIC_PAIRS:
        ra = rankdata(F[:, :, i], axis=1)
        rb = rankdata(F[:, :, j], axis=1)
        scores.append(_pearson_rows(ra, rb))
    return np.nanmedian(np.column_stack(scores), axis=1)


def realism(F):
    return float(realism_batch(F[None])[0])


# ---------------------------------------------------------------- near-duplicates

def _closest_recent(Z, lookback):
    """Distance to, and position of, the closest of each request's previous
    `lookback` requests. Exact repeats (distance 0) are ignored: a retry tells an
    attacker nothing new. On a tie the most recent request wins (smallest lag)."""
    R, n, _ = Z.shape
    best = np.full((R, n), np.inf)
    where = np.full((R, n), -1)
    for lag in range(1, min(lookback, n - 1) + 1):
        d = np.linalg.norm(Z[:, lag:] - Z[:, :-lag], axis=2)
        d = np.where(d == 0, np.inf, d)
        closer = d < best[:, lag:]
        best[:, lag:] = np.where(closer, d, best[:, lag:])
        where[:, lag:] = np.where(closer, np.arange(lag, n) - lag, where[:, lag:])
    return best, where


def recent_distance_batch(Z, lookback=LOOKBACK):
    """For each request after the first, the distance to the closest of the
    caller's previous `lookback` requests, in scaled units. Shape (callers, n - 1);
    inf where every earlier request in the lookback was an exact repeat."""
    return _closest_recent(Z, lookback)[0][:, 1:]


def near_dup_share_batch(Z, cutoff, lookback=LOOKBACK):
    """REJECTED DESIGN, not used by the detector. Share of a caller's requests
    that land within `cutoff` of a recent one. Kept only so thresholds.py can
    reproduce why it was rejected (see notes, 02-decisions)."""
    return (recent_distance_batch(Z, lookback) < cutoff).mean(axis=1)


def chain_links_batch(Z, cutoff, depth=CHAIN_DEPTH, lookback=LOOKBACK):
    """Count of a caller's requests that end a chain of `depth` near-hops.

    Each request points to its closest recent request (if that one is near).
    A request is a chain link if following those pointers `depth` times only
    ever passes near requests: with depth 3, four near requests in a row.
    A corrected typo makes 2 in a row, a double correction 3; neither counts.
    An edge finder's probes each sit next to the previous probe, so they chain.

    Returns (links, comparable) per caller; comparable = requests with at least
    one earlier request (n - 1), the denominator for the share.
    """
    best, where = _closest_recent(Z, lookback)
    near = best < cutoff
    ok = near.copy()
    hop = where.copy()
    for _ in range(depth - 1):
        h = np.clip(hop, 0, None)
        ok &= (hop >= 0) & np.take_along_axis(near, h, axis=1)
        hop = np.where(hop >= 0, np.take_along_axis(where, h, axis=1), -1)
    return ok[:, 1:].sum(axis=1), np.full(Z.shape[0], Z.shape[1] - 1)


def chain_links(Z, cutoff, depth=CHAIN_DEPTH, lookback=LOOKBACK):
    links, comparable = chain_links_batch(Z[None], cutoff, depth, lookback)
    return int(links[0]), int(comparable[0])


# ---------------------------------------------------------------- timing

def busiest_hour_share(times):
    """Share of all of a caller's requests that fall in its busiest clock hour (UTC).
    Clock hours, not a sliding 60 minutes, to match TIMESTAMP_TRUNC(..., HOUR)."""
    hours = np.asarray(times, dtype="datetime64[h]")
    _, counts = np.unique(hours, return_counts=True)
    return counts.max() / len(hours)


def peak_per_minute(times):
    minutes = np.asarray(times, dtype="datetime64[m]")
    _, counts = np.unique(minutes, return_counts=True)
    return int(counts.max())
