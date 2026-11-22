"""Synthetic request log generator.

Produces log rows in the same schema the live API will write, so the
detection queries can be built and tested before the API exists.

Outputs (in traffic/output/ by default):
  request_logs.csv   one row per request
  ground_truth.csv   one row per API key: which profile it ran and when
  feature_scale.csv  one row: each feature's spread (population standard
                     deviation) in the model's training data, used by the
                     near-duplicate signal to put features on one scale

Usage:
  python traffic/generate.py [--seed 42] [--out traffic/output]
"""

import argparse
import csv
from datetime import datetime, timedelta, timezone
from pathlib import Path

import numpy as np
from sklearn.datasets import load_breast_cancer
from sklearn.linear_model import LogisticRegression
from sklearn.model_selection import train_test_split
from sklearn.pipeline import make_pipeline
from sklearn.preprocessing import StandardScaler

START = datetime(2026, 10, 5, tzinfo=timezone.utc)  # a Monday, 00:00 UTC
DAYS = 7
END = START + timedelta(days=DAYS)

# Canadian UTC offsets in October (daylight time where it applies).
PT, MT, SK, CT, ET, AT, NT = -7, -6, -6, -5, -4, -3, -2.5

# The innocent callers. rate = requests per minute during working hours (local time).
# off = share of that rate kept outside working hours (night shifts, emergencies).
# weekend = share of that rate kept during Saturday and Sunday working hours.
# start_day = first day as a customer. batches = (local day, local hour, n, mean gap s).
# corrections = share of requests later resent with a typo fixed (see add_corrections).
#   The 5% rate is an assumption, not a measured figure.
HOSPITALS = [
    dict(name="toronto_teaching",   rate=5.0,  tz=ET, hours=(7, 19), weekend=0.3, corrections=0.05),
    dict(name="toronto_community",  rate=2.0,  tz=ET, hours=(8, 18)),
    dict(name="ottawa",             rate=1.5,  tz=ET, hours=(8, 17), corrections=0.05),
    dict(name="montreal",           rate=3.0,  tz=ET, hours=(7, 17)),
    dict(name="quebec_city",        rate=0.8,  tz=ET, hours=(8, 16)),
    dict(name="halifax",            rate=1.0,  tz=AT, hours=(8, 17)),
    dict(name="st_johns",           rate=0.4,  tz=NT, hours=(8, 16), corrections=0.05),
    dict(name="winnipeg",           rate=1.2,  tz=CT, hours=(8, 18)),
    dict(name="regina",             rate=0.5,  tz=SK, hours=(8, 17)),
    dict(name="calgary",            rate=2.5,  tz=MT, hours=(7, 18)),
    dict(name="edmonton",           rate=2.0,  tz=MT, hours=(8, 18)),
    dict(name="vancouver_general",  rate=4.0,  tz=PT, hours=(7, 19), weekend=0.3),
    dict(name="victoria",           rate=0.7,  tz=PT, hours=(8, 17)),
    # Small clinics: a handful of requests a day, nothing outside opening hours.
    dict(name="clinic_sudbury",     rate=0.01, tz=ET, hours=(9, 16), off=0.0),
    dict(name="clinic_kamloops",    rate=0.02, tz=PT, hours=(9, 17), off=0.0),
    # 24-hour lab: the same steady rate day and night, every day of the week.
    dict(name="lab_24h_hamilton",   rate=0.3,  tz=ET, hours=(0, 24), weekend=1.0, off=0.0),
    # Catch-up upload of 2,500 records on Wednesday afternoon, about 40 a minute.
    dict(name="busy_london_on",     rate=2.0,  tz=ET, hours=(8, 18), batches=[(2, 14, 2500, 1.5)]),
    # Weekend research batches: re-running an archive of past cases.
    dict(name="research_kingston",  rate=1.0,  tz=ET, hours=(9, 17), batches=[(5, 10, 3000, 2.0)]),
    dict(name="research_ubc",       rate=0.6,  tz=PT, hours=(8, 17), batches=[(6, 9, 1500, 4.0)]),
    # New customer: signs up and starts sending on Thursday.
    dict(name="new_saskatoon",      rate=1.5,  tz=SK, hours=(8, 18), start_day=3),
    # New customer: signs up Friday and uploads its backlog of 1,500 records that
    # afternoon, about 25 a minute. Same timing shape as the bulk attacker.
    dict(name="new_mississauga",    rate=1.0,  tz=ET, hours=(8, 18), start_day=4,
         batches=[(4, 13, 1500, 2.4)]),
]


# ---------------------------------------------------------------- model

def load_data():
    data = load_breast_cancer()
    # "mean radius" -> "mean_radius": BigQuery column names cannot contain spaces
    names = [n.replace(" ", "_") for n in data.feature_names]
    return data.data, data.target, names, list(data.target_names)


def train_model(X, y, seed):
    # Held-out accuracy is reported only so we know the labels are sensible.
    X_tr, X_te, y_tr, y_te = train_test_split(X, y, test_size=0.25, random_state=seed, stratify=y)
    model = make_pipeline(StandardScaler(), LogisticRegression(max_iter=5000))
    model.fit(X_tr, y_tr)
    print(f"held-out accuracy: {model.score(X_te, y_te):.3f}")
    # Refit on everything: this is the model the "API" serves.
    model.fit(X, y)
    return model


# ---------------------------------------------------------------- inputs

class InputSampler:
    """Three ways of making up the 30 feature values for a request."""

    def __init__(self, X, rng):
        self.X = X
        self.rng = rng
        self.lo = X.min(axis=0)
        self.hi = X.max(axis=0)
        # Fit a multivariate normal on log(x + offset). The covariance matrix keeps
        # the links between features (radius, perimeter and area rise together).
        # Log because the features are positive and right-skewed. The offset (5% of
        # each feature's median) handles features that are exactly 0; a fixed +1
        # did nothing for features that live between 0 and 0.4 and over-rejected
        # low-concavity (mostly benign) patients.
        self.offset = 0.05 * np.median(X, axis=0)
        logX = np.log(X + self.offset)
        self.mu = logX.mean(axis=0)
        self.cov = np.cov(logX, rowvar=False)

    def realistic(self, n):
        """New, never-seen patients that look like the real ones, correlations intact.

        A patient with any value outside the real range is thrown away and redrawn
        whole. Clipping would pile values exactly on the min or max, a mark only
        these callers would carry. Redrawing one value alone would break that
        patient's feature links. About 16% of draws are rejected.
        """
        kept = []
        while sum(len(k) for k in kept) < n:
            z = np.exp(self.rng.multivariate_normal(self.mu, self.cov, size=2 * n)) - self.offset
            inside = ((z >= self.lo) & (z <= self.hi)).all(axis=1)
            kept.append(z[inside])
        return np.concatenate(kept)[:n]

    def independent(self, n):
        """Each feature drawn on its own from its real values. Every number is
        individually plausible, but the links between features are broken."""
        cols = [self.rng.choice(self.X[:, j], size=n) for j in range(self.X.shape[1])]
        return np.column_stack(cols)

    def uniform(self, n):
        """Anywhere between each feature's min and max, no realism at all."""
        return self.rng.uniform(self.lo, self.hi, size=(n, self.X.shape[1]))


# ---------------------------------------------------------------- timing

def poisson_times(t0, t1, per_minute, rng):
    """Random arrival times between t0 and t1 at an average rate.
    Gaps between requests are exponential, which is how independent arrivals behave."""
    if per_minute <= 0:
        return []
    span = (t1 - t0).total_seconds()
    mean_gap = 60.0 / per_minute
    # Draw more gaps than needed in one go, then keep those that fit.
    n_guess = int(span / mean_gap * 1.3) + 10
    offsets = np.cumsum(rng.exponential(mean_gap, size=n_guess))
    while offsets[-1] < span:
        more = offsets[-1] + np.cumsum(rng.exponential(mean_gap, size=n_guess))
        offsets = np.concatenate([offsets, more])
    return [t0 + timedelta(seconds=float(s)) for s in offsets[offsets < span]]


def window_times(t0, t1, per_minute, rng):
    """poisson_times, cut to the simulated week."""
    t0, t1 = max(t0, START), min(t1, END)
    return poisson_times(t0, t1, per_minute, rng) if t0 < t1 else []


def site_times(rate, tz, hours, rng, weekend=0.0, off=0.02, start_day=0):
    """Arrival times for a site working `hours` in its own local time.

    Full rate on weekday working hours, `weekend` x rate on weekend working hours,
    and `off` x rate as a trickle across the whole week.
    """
    times = []
    # Local days -1 .. DAYS, because a local day can straddle the UTC week's edges.
    for d in range(-1, DAYS + 1):
        local_midnight = START + timedelta(days=d, hours=-tz)
        share = 1.0 if d % 7 < 5 else weekend  # START is a Monday, so d % 7 >= 5 is the weekend
        times += window_times(local_midnight + timedelta(hours=hours[0]),
                              local_midnight + timedelta(hours=hours[1]), rate * share, rng)
    times += window_times(START, END, rate * off, rng)
    first = START + timedelta(days=start_day, hours=-tz)  # local midnight of the first day
    return [t for t in times if t >= first]


def sequential_times(t0, n, mean_gap_s, rng):
    """n requests one after another, each waiting a random gap after the last."""
    offsets = np.cumsum(rng.exponential(mean_gap_s, size=n))
    return [t0 + timedelta(seconds=float(s)) for s in offsets]


# ---------------------------------------------------------------- edge finder

def edge_search(base, model, lo, hi, rng, jitter_features=0, jitter_sd=0.0, step_frac=0.05):
    """Change one feature at a time in small steps, walking up then down from the
    base record, and stop that direction as soon as the prediction flips.

    jitter_features > 0 makes it harder to spot: each request also nudges a few
    other features by a small random amount, so no two requests share 29 values.
    """
    base_pred = model.predict(base[None, :])[0]
    rows = []
    for j in range(len(base)):
        step = (hi[j] - lo[j]) * step_frac
        for direction in (+1, -1):
            value = base[j]
            while True:
                value += direction * step
                if value > hi[j] or value < lo[j]:
                    break
                x = base.copy()
                x[j] = value
                if jitter_features:
                    others = rng.choice([k for k in range(len(base)) if k != j],
                                        size=jitter_features, replace=False)
                    x[others] *= 1 + rng.normal(0, jitter_sd, size=jitter_features)
                    x[others] = np.clip(x[others], lo[others], hi[others])
                rows.append(x)
                if model.predict(x[None, :])[0] != base_pred:
                    break  # found the edge in this direction
    return np.array(rows)


# ---------------------------------------------------------------- corrections

def add_corrections(times, inputs, rate, lo, hi, rng, mean_delay_s=120.0):
    """Honest near-duplicates: a share of requests contained a typo in one feature
    (5% to 30% off) and were resent with the correct value shortly afterwards.

    Returns the original requests (typos included) plus the correction rows.
    """
    inputs = inputs.copy()
    n_fix = int(round(rate * len(times)))
    new_times, new_rows = [], []
    for i in rng.choice(len(times), size=n_fix, replace=False):
        true = inputs[i].copy()
        while True:  # pick a typo that stays inside the real range
            j = rng.integers(inputs.shape[1])
            typo = true[j] * (1 + rng.choice([-1, 1]) * rng.uniform(0.05, 0.30))
            if lo[j] <= typo <= hi[j]:
                break
        inputs[i, j] = typo
        fixed_at = times[i] + timedelta(seconds=float(rng.exponential(mean_delay_s)))
        if fixed_at < END:
            new_times.append(fixed_at)
            new_rows.append(true)
    if new_rows:
        return list(times) + new_times, np.vstack([inputs, np.array(new_rows)])
    return list(times), inputs


# ---------------------------------------------------------------- profiles

def make_key(rng):
    # Opaque key ids. If the id said "attacker", the detector could cheat by reading it.
    return "key_" + "".join(rng.choice(list("0123456789abcdef"), size=12))


def build_callers(X, model, sampler, rng, rng2):
    """Return a list of callers. Each caller: key, profile metadata, times, inputs.

    rng2 drives only the later additions (corrections, jitter-all edge finder), so
    adding them left every earlier caller's requests exactly as they were.
    """
    callers = []
    lo, hi = X.min(axis=0), X.max(axis=0)

    def add(profile, variant, actor, is_attacker, ip, times, inputs, key_rng=rng):
        assert len(times) == len(inputs)
        callers.append(dict(caller_id=make_key(key_rng), profile=profile, variant=variant,
                            actor=actor, is_attacker=is_attacker, source_ip=ip,
                            times=list(times), inputs=np.asarray(inputs)))

    # Hospitals and clinics, see HOSPITALS at the top.
    for i, h in enumerate(HOSPITALS):
        times = site_times(h["rate"], h["tz"], h["hours"], rng, weekend=h.get("weekend", 0.0),
                           off=h.get("off", 0.02), start_day=h.get("start_day", 0))
        for day, hour, n, gap in h.get("batches", []):
            times += sequential_times(START + timedelta(days=day, hours=hour - h["tz"]), n, gap, rng)
        inputs = sampler.realistic(len(times))
        if h.get("corrections"):
            times, inputs = add_corrections(times, inputs, h["corrections"], lo, hi, rng2)
        add("hospital", h["name"], h["name"], False, f"10.{20 + i}.4.{7 + i}", times, inputs)

    # Bulk attacker: 5,000 random requests on Tuesday night, about 100 a minute.
    times = sequential_times(START + timedelta(days=1, hours=2, minutes=13), 5000, 0.6, rng)
    add("bulk_attacker", "normal", "bulk", True, "10.99.0.5", times, sampler.uniform(len(times)))

    # Edge finders: one easy version, one harder version, each from a different real record.
    base_easy, base_hard = X[rng.choice(len(X), size=2, replace=False)]

    rows = edge_search(base_easy, model, lo, hi, rng)
    times = sequential_times(START + timedelta(days=3, hours=15), len(rows), 2.0, rng)
    add("edge_finder", "naive", "edge_naive", True, "10.98.1.9", times, rows)

    # Harder: 3 other features nudged by about 2% on every request, and slower
    # (one every 20 s on average) so a speed signal does not catch it for free.
    rows = edge_search(base_hard, model, lo, hi, rng, jitter_features=3, jitter_sd=0.02)
    times = sequential_times(START + timedelta(days=4, hours=9), len(rows), 20.0, rng)
    add("edge_finder", "jittered", "edge_jittered", True, "10.97.3.14", times, rows)

    # Slow attacker, version with weak spots: 3 keys in one IP block, running day
    # and night all week, each feature drawn independently (correlations broken).
    # 0.4 a minute keeps each key's weekly total (about 4,000) inside the hospital
    # range, so volume is not an accidental fourth weak spot.
    for k in range(3):
        times = poisson_times(START, END, 0.4, rng)
        add("slow_attacker", "weak_spots", "slow_weak", True, f"10.66.12.{21 + k}",
            times, sampler.independent(len(times)))

    # Slow attacker, stealth version: 3 keys in unrelated IP blocks, Toronto weekday
    # working hours only, inputs as realistic as a hospital's. Built to be missed.
    for ip in ["10.41.7.30", "10.73.2.118", "10.55.9.61"]:
        times = site_times(1.5, ET, (8, 18), rng, off=0.0)
        add("slow_attacker", "stealth", "slow_stealth", True, ip,
            times, sampler.realistic(len(times)))

    # Slow attacker, correlation-only version: identical to stealth except each
    # feature is drawn independently. Comparing it with stealth isolates the
    # correlation signal: the two differ in exactly one thing.
    for ip in ["10.38.5.77", "10.81.6.12", "10.62.1.240"]:
        times = site_times(1.5, ET, (8, 18), rng, off=0.0)
        add("slow_attacker", "correlation_only", "slow_corr_only", True, ip,
            times, sampler.independent(len(times)))

    # Edge finder, jitter-all version: every one of the other 29 features nudged by
    # about 2% on every request, so no value repeats exactly from one request to
    # the next. Same slow pace as the jittered version.
    base_all = X[rng2.integers(len(X))]
    rows = edge_search(base_all, model, lo, hi, rng2, jitter_features=29, jitter_sd=0.02)
    times = sequential_times(START + timedelta(days=2, hours=14), len(rows), 20.0, rng2)
    add("edge_finder", "jitter_all", "edge_jitter_all", True, "10.96.8.3", times, rows, key_rng=rng2)

    return callers


# ---------------------------------------------------------------- output

def write_outputs(callers, model, names, class_names, out_dir, rng):
    out_dir.mkdir(parents=True, exist_ok=True)

    # Label every request with the real model.
    rows = []
    for c in callers:
        proba = model.predict_proba(c["inputs"])
        preds = proba.argmax(axis=1)
        latency = rng.lognormal(np.log(28), 0.35, size=len(preds))
        for t, x, p, pr, lat in zip(c["times"], c["inputs"], preds, proba, latency):
            rows.append((t, c["caller_id"], c["source_ip"], x, class_names[p], pr[p], lat))
    rows.sort(key=lambda r: r[0])

    log_path = out_dir / "request_logs.csv"
    with log_path.open("w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")  # plain \n, the safest line ending for BigQuery loads
        w.writerow(["caller_id", "request_time", "source_ip", *names,
                    "prediction", "confidence", "latency_ms"])
        for t, key, ip, x, pred, conf, lat in rows:
            w.writerow([key, t.strftime("%Y-%m-%d %H:%M:%S.%f"), ip,
                        *(f"{v:.6g}" for v in x), pred, f"{conf:.4f}", f"{lat:.1f}"])

    truth_path = out_dir / "ground_truth.csv"
    with truth_path.open("w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["caller_id", "profile", "variant", "actor", "is_attacker",
                    "source_ip", "first_request", "last_request", "n_requests"])
        for c in callers:
            ts = sorted(c["times"])
            w.writerow([c["caller_id"], c["profile"], c["variant"], c["actor"],
                        str(c["is_attacker"]).lower(), c["source_ip"],
                        ts[0].strftime("%Y-%m-%d %H:%M:%S"),
                        ts[-1].strftime("%Y-%m-%d %H:%M:%S"), len(ts)])

    print(f"wrote {len(rows):,} requests to {log_path}")
    print(f"wrote {len(callers)} callers to {truth_path}")
    for c in callers:
        print(f"  {c['caller_id']}  {c['profile']:<14} {c['variant']:<18} {len(c['times']):>6,}")


def write_feature_scale(X, names, out_dir):
    # repr() keeps every digit, so BigQuery gets exactly the value NumPy uses.
    with (out_dir / "feature_scale.csv").open("w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(names)
        w.writerow([repr(float(v)) for v in X.std(axis=0)])


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--out", type=Path, default=Path(__file__).parent / "output")
    args = parser.parse_args()

    # One seeded generator drives every random choice, so the same seed always
    # gives byte-identical output.
    rng = np.random.default_rng(args.seed)
    rng2 = np.random.default_rng([args.seed, 2])  # separate stream for later additions
    X, y, names, class_names = load_data()
    model = train_model(X, y, args.seed)
    sampler = InputSampler(X, rng)
    callers = build_callers(X, model, sampler, rng, rng2)
    write_outputs(callers, model, names, class_names, args.out, rng)
    write_feature_scale(X, names, args.out)


if __name__ == "__main__":
    main()
