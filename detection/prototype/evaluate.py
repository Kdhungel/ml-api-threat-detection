"""Apply the prototype detector to the generated CSV files and score it against
the ground truth. This is the reference result the BigQuery SQL must reproduce.

Also writes traffic/output/prototype_expected.csv (one row per caller), which the
setup script loads into BigQuery so detection/scoring/verify_prototype.sql can
compare the SQL results with these, caller by caller.

Usage:  .venv/bin/python detection/prototype/evaluate.py [--data DIR]
  --data  folder with request_logs.csv and ground_truth.csv (default traffic/output).
          traffic/live/logs_to_csv.py prepares such a folder from a local live run.
"""

import argparse

import csv
import sys
from collections import defaultdict
from datetime import datetime
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "traffic"))
sys.path.insert(0, str(Path(__file__).parent))

import generate as gen  # noqa: E402
import signals as sig  # noqa: E402

# From thresholds.py (simulated honest callers, 1 in 1,000 budget). See notes.
REALISM_MIN_N, REALISM_BELOW = 30, 0.92     # flag if score < 0.92
DISTANCE_CUTOFF = 1.69                      # "near" in scaled units
CHAIN_MIN_N = 10                            # near-duplicate needs at least 10 requests
CHAIN_LINKS_MIN, CHAIN_SHARE_ABOVE = 2, 0.05  # flag if >= 2 links AND links / (n - 1) > 0.05
# Supporting only: these never flag alone. Set from the 21 simulated hospitals,
# not from thousands of simulated callers, so they are weaker evidence.
CONCENTRATION_ABOVE = 0.50                  # more than half of all traffic in one clock hour
PEAK_PER_MINUTE_ABOVE = 100


def load(out_dir):
    reqs = defaultdict(list)
    with open(out_dir / "request_logs.csv") as f:
        r = csv.reader(f)
        next(r)
        for row in r:
            reqs[row[0]].append((datetime.fromisoformat(row[1]), [float(v) for v in row[3:33]]))
    truth = {row["caller_id"]: row for row in csv.DictReader(open(out_dir / "ground_truth.csv"))}
    return reqs, truth


def score_caller(rows, scale):
    rows.sort(key=lambda r: r[0])  # by request_time, like ORDER BY in the SQL
    times = [t for t, _ in rows]
    F = np.array([x for _, x in rows])
    n = len(rows)
    s = dict(n=n, realism=None, links=None,
             concentration=sig.busiest_hour_share(times), peak_per_minute=sig.peak_per_minute(times))
    if n >= REALISM_MIN_N:
        s["realism"] = sig.realism(F)
    if n >= CHAIN_MIN_N:
        s["links"], s["comparable"] = sig.chain_links(F / scale, DISTANCE_CUTOFF)
    rules = []
    if s["realism"] is not None and s["realism"] < REALISM_BELOW:
        rules.append("realism")
    if (s["links"] is not None and s["links"] >= CHAIN_LINKS_MIN
            and s["links"] / s["comparable"] > CHAIN_SHARE_ABOVE):
        rules.append("near_duplicate")
    if rules and s["concentration"] > CONCENTRATION_ABOVE:
        rules.append("concentration")
    if rules and s["peak_per_minute"] > PEAK_PER_MINUTE_ABOVE:
        rules.append("peak_rate")
    s["rules"] = rules
    # Cleared only if every strong signal could run; otherwise "not enough data".
    if rules:
        s["outcome"] = "flagged"
    elif n < REALISM_MIN_N or n < CHAIN_MIN_N:
        s["outcome"] = "not enough data"
    else:
        s["outcome"] = "cleared"
    return s


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--data", type=Path, default=ROOT / "traffic" / "output")
    data = parser.parse_args().data
    X, *_ = gen.load_data()
    scale = sig.feature_scale(X)
    reqs, truth = load(data)

    results, scored = [], {}
    for key, rows in reqs.items():
        g = truth[key]
        s = scored[key] = score_caller(rows, scale)
        attacker = g["is_attacker"] == "true"
        label = g["variant"] if not attacker else f"{g['profile']}:{g['variant']}"
        results.append((attacker, label, s))

    print(f"{'':2}{'caller':<32}{'n':>6}{'realism':>9}{'links':>7}{'conc':>6}{'pk/min':>7}  outcome / rules")
    for attacker, label, s in sorted(results, key=lambda r: (r[0], r[1])):
        fmt = lambda v, w, p: f"{v:>{w}.{p}f}" if v is not None else f"{'-':>{w}}"
        print(f"{'A ' if attacker else 'H '}{label:<32}{s['n']:>6}{fmt(s['realism'], 9, 3)}{fmt(s['links'], 7, 0)}"
              f"{s['concentration']:>6.2f}{s['peak_per_minute']:>7}  "
              f"{s['outcome']}{' ' + ','.join(s['rules']) if s['rules'] else ''}")

    out = data / "prototype_expected.csv"
    with out.open("w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["caller_id", "n_requests", "realism", "chain_links", "comparable",
                    "busiest_hour_share", "peak_per_minute", "outcome", "rules"])
        for key, s in scored.items():
            w.writerow([key, s["n"], "" if s["realism"] is None else repr(float(s["realism"])),
                        "" if s["links"] is None else s["links"], s["n"] - 1,
                        repr(float(s["concentration"])), s["peak_per_minute"], s["outcome"],
                        ";".join(s["rules"])])
    print(f"\nwrote {out}")

    print("\nScore")
    by_variant = defaultdict(lambda: [0, 0])
    for attacker, label, s in results:
        if attacker:
            by_variant[label][s["outcome"] == "flagged"] += 1
    for v, (missed, caught) in sorted(by_variant.items()):
        print(f"  {v:<34} caught {caught} of {caught + missed}")
    hosp = [(label, s) for attacker, label, s in results if not attacker]
    fp = [label for label, s in hosp if s["outcome"] == "flagged"]
    ned = [label for label, s in hosp if s["outcome"] == "not enough data"]
    print(f"  hospitals wrongly flagged: {len(fp)} of {len(hosp)} {fp}")
    print(f"  not enough data (neither caught nor cleared): {ned}")
    for name in ("new_mississauga", "lab_24h_hamilton"):
        if name not in dict(hosp):
            continue
        s = dict(hosp)[name]
        print(f"  hard negative {name}: {s['outcome']}, realism {s['realism']:.3f}, chain links {s['links']}, "
              f"concentration {s['concentration']:.2f}")


if __name__ == "__main__":
    main()
