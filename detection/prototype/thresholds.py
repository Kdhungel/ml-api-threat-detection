"""Threshold study: choose every threshold from simulated honest callers.

Rule (see notes, 02-decisions): a threshold sits where at most 1 honest caller
in 1,000 would cross it, measured at the signal's minimum request count (the
noisiest case). Attackers are simulated only to check the result afterwards.

Usage:  .venv/bin/python detection/prototype/thresholds.py
Takes a few minutes. Seeded, so the printed numbers are reproducible.
"""

import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "traffic"))
sys.path.insert(0, str(Path(__file__).parent))

import generate as gen  # noqa: E402
import signals as sig  # noqa: E402

BUDGET = 0.001          # 1 honest caller in 1,000 per window, per signal
MARGIN = 0.25           # "clearly separated": honest and attacker tails at least this far apart
CORRECTION_RATE = 0.05  # GUESS: share of honest requests resent once with a typo fixed
DOUBLE_RATE = 0.01      # GUESS: share of honest requests corrected twice (3 near requests in a row)
STRESS_RATE = 0.20      # stress test for the single-correction guess
STRESS_DOUBLE = 0.05    # stress test for the double-correction guess
REALISM_MIN_N = 30      # already decided, see notes
AREA = sig.FEATURES.index("mean_area")


class FastModel:
    """The served logistic regression as one dot product, so simulating
    thousands of edge-finder runs is quick. Gives identical predictions."""

    def __init__(self, pipe):
        scaler, lr = pipe[0], pipe[-1]
        self.w = lr.coef_[0] / scaler.scale_
        self.b = lr.intercept_[0] - (scaler.mean_ / scaler.scale_) @ lr.coef_[0]

    def predict(self, X):
        return (X @ self.w + self.b > 0).astype(int)


# ---------------------------------------------------------------- simulated callers

def honest_batch(sampler, X, R, n, rng, correction_rate=CORRECTION_RATE,
                 double_rate=DOUBLE_RATE, typo=True):
    """R honest callers with n requests each.

    correction_rate: share of requests that repeat the previous one with one
    feature 5% to 30% different (a resent typo fix). Placed right after the
    original, the worst case for a lookback signal.
    double_rate: share of requests that start a double correction (fixed, then
    fixed again): three near requests in a row.
    typo: one request per caller has its area replaced by another patient's area.
    """
    F = sampler.realistic(R * n).reshape(R, n, 30)
    if correction_rate:
        is_fix = rng.random((R, n)) < correction_rate / (1 + correction_rate)
        is_fix[:, 0] = False
        r, i = np.nonzero(is_fix)
        F[r, i] = F[r, i - 1]
        j = rng.integers(30, size=len(r))
        F[r, i, j] *= 1 + rng.choice([-1, 1], size=len(r)) * rng.uniform(0.05, 0.30, size=len(r))
    if double_rate:
        r, i = np.nonzero(rng.random((R, n)) < double_rate)
        keep = (i >= 1) & (i < n - 1)
        r, i = r[keep], i[keep]
        for to, frm in ((i, i - 1), (i + 1, i)):
            F[r, to] = F[r, frm]
            j = rng.integers(30, size=len(r))
            F[r, to, j] *= 1 + rng.choice([-1, 1], size=len(r)) * rng.uniform(0.05, 0.30, size=len(r))
    if typo:
        F[np.arange(R), rng.integers(n, size=R), AREA] = rng.choice(X[:, AREA], size=R)
    return F


def edge_runs(X, model, sampler, R, rng, jitter_features, fillers=0):
    """R complete edge-finder runs, each from a random real patient.
    fillers: realistic requests mixed in after every probe, to hide the pattern."""
    lo, hi = X.min(axis=0), X.max(axis=0)
    runs = []
    for _ in range(R):
        probes = gen.edge_search(X[rng.integers(len(X))], model, lo, hi, rng,
                                 jitter_features=jitter_features, jitter_sd=0.02)
        if fillers:
            fill = sampler.realistic(len(probes) * fillers).reshape(len(probes), fillers, 30)
            probes = np.concatenate([probes[:, None], fill], axis=1).reshape(-1, 30)
        runs.append(probes)
    return runs


def truncate(runs, n):
    """First n requests of every run long enough to have them."""
    return np.stack([r[:n] for r in runs if len(r) >= n])


EDGE_VARIANTS = {"naive": 0, "jittered": 3, "jitter_all": 29}


def q(v, p):
    return float(np.percentile(v, p))


def main():
    rng = np.random.default_rng(2026)
    X, y, _, _ = gen.load_data()
    pipe = gen.train_model(X, y, 42)
    model = FastModel(pipe)
    assert (model.predict(X) == pipe.predict(X)).all()
    sampler = gen.InputSampler(X, rng)
    scale = sig.feature_scale(X)
    guess = dict(correction_rate=CORRECTION_RATE, double_rate=DOUBLE_RATE)
    stress = dict(correction_rate=STRESS_RATE, double_rate=STRESS_DOUBLE)

    # ------------------------------------------------ 1. distance cutoff
    print("\n1. Distance cutoff (how close counts as 'near')")
    honest = honest_batch(sampler, X, 2000, 200, rng, correction_rate=0, double_rate=0, typo=False)
    d_honest = sig.recent_distance_batch(honest / scale).ravel()
    cutoff = np.floor(q(d_honest, 100 * BUDGET) * 100) / 100
    print(f"   honest, different patients: closest 1 in 1,000 distances = {q(d_honest, 0.1):.2f}, median {q(d_honest, 50):.2f}")
    print(f"   -> cutoff = {cutoff:.2f} (rounded down)")
    runs = {v: edge_runs(X, model, sampler, 1000, rng, jf) for v, jf in EDGE_VARIANTS.items()}
    print("   edge finders, distance to closest of previous 5 (median / share below cutoff):")
    for v, rs in runs.items():
        d = np.concatenate([sig.recent_distance_batch(r[None] / scale).ravel() for r in rs])
        print(f"     {v:<11} {q(d, 50):.2f} / {np.mean(d < cutoff):.1%}   (run length {min(map(len, rs))} to {max(map(len, rs))})")

    # ------------------------------------------------ 2. rejected: share design
    print("\n2. REJECTED share design (kept to reproduce the notes): honest 99.9% share, single corrections only")
    for n in (5, 30, 100):
        h = sig.near_dup_share_batch(honest_batch(sampler, X, 20000, n, rng, double_rate=0) / scale, cutoff)
        print(f"   n={n:>4}: {q(h, 99.9):.3f}")
    rs = edge_runs(X, model, sampler, 200, rng, 0, fillers=2)
    sh = np.array([sig.near_dup_share_batch(r[None] / scale, cutoff)[0] for r in rs])
    print(f"   edge finder with 2 fillers: median share {np.median(sh):.3f}, caught at 0.500: {np.mean(sh > 0.5):.0%}")

    # ------------------------------------------------ 3. chain depth
    grid = (5, 10, 20, 30, 50, 100, 200, 1000, 5000)
    reps = {5: 20000, 10: 20000, 20: 20000, 30: 20000, 50: 20000, 100: 20000, 200: 5000, 1000: 1000, 5000: 150}
    print(f"\n3. Chain depth. Honest callers with at least 2 links. "
          f"Guess = {CORRECTION_RATE:.0%} single + {DOUBLE_RATE:.0%} double corrections; "
          f"stress = {STRESS_RATE:.0%} + {STRESS_DOUBLE:.0%}.")
    print(f"   {'n':>5} | {'depth 2 guess':>13} {'depth 2 stress':>14} | {'depth 3 guess':>13} {'depth 3 stress':>14}")
    honest_links = {}
    for n in grid:
        G = honest_batch(sampler, X, reps[n], n, rng, **guess) / scale
        S = honest_batch(sampler, X, reps[n], n, rng, **stress) / scale
        row = []
        for depth in (2, 3):
            lg, comp = sig.chain_links_batch(G, cutoff, depth)
            ls, _ = sig.chain_links_batch(S, cutoff, depth)
            honest_links[(depth, n)] = (lg, ls, comp[0])
            row.append(f"{np.mean(lg >= 2):>13.2%} {np.mean(ls >= 2):>14.2%}")
        print(f"   {n:>5} | " + " | ".join(row))
    depth = sig.CHAIN_DEPTH
    print(f"   -> depth {depth}: a double correction (3 in a row) no longer counts as a link")

    # ------------------------------------------------ 4. whole-number rule
    # Flag if links >= LINKS_MIN and links / comparable > SHARE_ABOVE.
    # LINKS_MIN: one more than the honest 99.9% link count among small callers (n <= 100), guessed rates.
    # SHARE_ABOVE: honest 99.9% share among large callers (n >= 100) under the STRESS rates, rounded up.
    links_min = 1 + max(int(q(honest_links[(depth, n)][0], 99.9)) for n in grid if n <= 100)
    share_above = np.ceil(max(q(honest_links[(depth, n)][1] / honest_links[(depth, n)][2], 99.9)
                              for n in grid if n >= 100) * 100) / 100
    print(f"\n4. Rule: flag if at least {links_min} links AND links are more than {share_above:.2f} of requests")
    print(f"   {'n':>5} | {'honest flagged (guess)':>22} | {'honest flagged (stress)':>23} | {'edge finders flagged, first n requests':>38}")

    def flagged(links, comp):
        return (links >= links_min) & (links / comp > share_above)

    min_n = None
    for n in grid:
        lg, ls, comp = honest_links[(depth, n)]
        if n <= 300:
            e = np.concatenate([flagged(*sig.chain_links_batch(truncate(rs, n) / scale, cutoff, depth)) for rs in runs.values()])
            e_txt = f"{e.mean():.2%} of {len(e)}"
            if min_n is None and e.all():
                min_n = n
        else:
            e_txt = "-"
        print(f"   {n:>5} | {flagged(lg, comp).mean():>22.2%} | {flagged(ls, comp).mean():>23.2%} | {e_txt:>38}")
    H = honest_batch(sampler, X, 20, 22000, rng, **guess) / scale
    print(f"   22000 | {flagged(*sig.chain_links_batch(H, cutoff, depth)).mean():>22.2%} | (20 callers)")
    print(f"   -> minimum count = {min_n} (smallest count where every simulated edge-finder run is flagged)")

    # ------------------------------------------------ 5. fillers
    print("\n5. Edge finders hiding probes among realistic filler requests (lookback 5)")
    print(f"   {'fillers':>7} | {'variant':<11} | {'links median':>12} | {'chain flagged':>13} | {'realism flagged':>15} | queries per probe")
    for k in (0, 2, 4, 6, 10):
        for v in ("naive", "jitter_all"):
            rs = edge_runs(X, model, sampler, 200, rng, EDGE_VARIANTS[v], fillers=k)
            lk = [sig.chain_links(r / scale, cutoff, depth) for r in rs]
            fl = np.array([flagged(np.array(a), np.array(b)) for a, b in lk])
            real = np.array([sig.realism(r) for r in rs])
            print(f"   {k:>7} | {v:<11} | {np.median([a for a, _ in lk]):>12.0f} | {fl.mean():>13.1%} | "
                  f"{np.mean(real < REALISM_T):>15.1%} | {k + 1}")
    return cutoff, links_min, share_above, min_n


def realism_study():
    rng = np.random.default_rng(2027)
    X, *_ = gen.load_data()
    sampler = gen.InputSampler(X, rng)
    print(f"\n0. Realism threshold: median of 6 geometric rank correlations. Honest callers with "
          f"{CORRECTION_RATE:.0%} single and {DOUBLE_RATE:.0%} double corrections and one typo")
    out = {}
    for label, kw in (("guess", {}), ("stress", dict(correction_rate=STRESS_RATE, double_rate=STRESS_DOUBLE))):
        for n in (REALISM_MIN_N, 100, 1000):
            R = 20000 if n <= 100 else 2000
            s = sig.realism_batch(honest_batch(sampler, X, R, n, rng, **kw))
            out[(label, n)] = s
            print(f"   {label:<6} n={n:>4}: honest 0.1% = {q(s, 0.1):.3f}, median {q(s, 50):.3f}")
    t = np.floor(q(out[("guess", REALISM_MIN_N)], 0.1) * 100) / 100
    att = sig.realism_batch(sampler.independent(20000 * REALISM_MIN_N).reshape(20000, REALISM_MIN_N, 30))
    print(f"   -> realism threshold = {t:.2f} (flag if score < threshold). "
          f"Independent-feature attackers at n={REALISM_MIN_N}: 99.9% = {q(att, 99.9):.3f}")
    for n in (REALISM_MIN_N, 100):
        print(f"   stress, n={n}: honest flagged {np.mean(out[('stress', n)] < t):.2%}")
    return t


if __name__ == "__main__":
    REALISM_T = realism_study()
    main()
