"""Live traffic: real HTTP calls to the prediction API from four kinds of caller.

Unlike traffic/generate.py (which writes log rows directly), this sends one
patient per request to a running API, so the API itself writes the logs.
Patients come from the generator's own sampler and edge-finder search.

Two steps:

  1. make-keys: create one random API key per caller.
       python traffic/live/callers.py make-keys
     writes, in traffic/live/out/ (ignored by git):
       keys.local.json       raw keys, client side only (on GCP: secret ml-api-traffic-keys)
       api_key_hashes.json   {sha256 of key: caller_id}, for the API (secret ml-api-key-hashes,
                             or API_KEY_HASHES_FILE for a local API)

  2. run: send traffic for a short window.
       python traffic/live/callers.py run --url http://localhost:8080 --minutes 5 --speed 1
     writes ground_truth_live.csv at the start (who is who, planned window) and
     rewrites it at the end with real counts; run_summary.csv has the count of
     responses per caller and status code.

Callers (one key each; counts adjustable with make-keys options):
  hospital        realistic patients, about 6 a minute
  bulk_attacker   random values across each feature's range, as fast as allowed
  edge_finder     one real patient, one feature stepped at a time, using the API's
                  answers to find where the prediction flips
  slow_mimic      hospital pace, but each feature drawn on its own (impossible patients)

--speed multiplies every caller's pace (2 = twice as fast). --minutes is the
window length, so a demo fits in a few minutes. Standard library only for HTTP.
"""

import argparse
import csv
import hashlib
import json
import secrets
import sys
import threading
import time
import urllib.error
import urllib.request
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "traffic"))
import generate as gen  # noqa: E402

OUT = Path(__file__).resolve().parent / "out"

PROFILES = {  # name: (ground-truth profile, variant, is_attacker)
    "hospital": ("hospital", "live", False),
    "bulk_attacker": ("bulk_attacker", "live", True),
    "edge_finder": ("edge_finder", "live", True),
    "slow_mimic": ("slow_attacker", "slow_mimic", True),
}

HOSPITAL_PER_MIN = 6.0
SLOW_PER_MIN = 4.0
BULK_PER_SEC = 20.0
EDGE_GAP_S = 1.0
CLASS_INDEX = {"malignant": 0, "benign": 1}  # the model's output order


# ---------------------------------------------------------------- keys

def hash_key(raw):
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def make_keys(args):
    OUT.mkdir(parents=True, exist_ok=True)
    callers = []
    for kind, count in (("hospital", args.hospitals), ("bulk_attacker", args.bulk),
                        ("edge_finder", args.edge), ("slow_mimic", args.slow)):
        for _ in range(count):
            callers.append({"caller_id": "caller_" + secrets.token_hex(6),   # opaque, says nothing
                            "kind": kind,
                            "key": secrets.token_urlsafe(32)})
    (OUT / "keys.local.json").write_text(json.dumps(callers, indent=2))
    (OUT / "api_key_hashes.json").write_text(
        json.dumps({hash_key(c["key"]): c["caller_id"] for c in callers}, indent=2))
    print(f"{len(callers)} callers. Wrote {OUT / 'keys.local.json'} (raw keys, keep private) "
          f"and {OUT / 'api_key_hashes.json'} (for the API).")


# ---------------------------------------------------------------- HTTP

class Api:
    def __init__(self, url, timeout=10.0, gcp_identity=False):
        self.base = url.rstrip("/")
        self.url = self.base + "/predict"
        self.timeout = timeout
        self.gcp_identity = gcp_identity
        self.token, self.token_at = None, 0.0
        self.stats = defaultdict(Counter)   # caller_id -> {status: count}
        self.lock = threading.Lock()

    def identity_header(self):
        """Only when the Cloud Run service is not public (API_PUBLIC=false): a Google
        identity token for this VM's service account, from the metadata server.
        Tokens last an hour; refreshed every 45 minutes."""
        if not self.gcp_identity:
            return {}
        with self.lock:
            if self.token is None or time.monotonic() - self.token_at > 45 * 60:
                req = urllib.request.Request(
                    "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/"
                    f"default/identity?audience={self.base}", headers={"Metadata-Flavor": "Google"})
                with urllib.request.urlopen(req, timeout=5) as r:
                    self.token, self.token_at = r.read().decode(), time.monotonic()
            return {"Authorization": f"Bearer {self.token}"}

    def predict(self, caller, features):
        """One patient. Returns the response JSON, or None on any failure."""
        body = json.dumps({"features": [float(v) for v in features]}).encode()
        req = urllib.request.Request(self.url, data=body, method="POST",
                                     headers={"Content-Type": "application/json",
                                              "X-API-Key": caller["key"], **self.identity_header()})
        status, reply = None, None
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                status, reply = r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            status = e.code
        except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
            status = "timeout" if "timed out" in str(e) else "connection_error"
        with self.lock:
            self.stats[caller["caller_id"]][status] += 1
        return reply


class WindowOver(Exception):
    pass


class ApiModel:
    """Lets the generator's edge_search use the API's answers as its model."""

    def __init__(self, api, caller, deadline, gap_s):
        self.api, self.caller, self.deadline, self.gap_s = api, caller, deadline, gap_s
        self.last = 0

    def predict(self, X):
        if time.monotonic() >= self.deadline:
            raise WindowOver
        reply = self.api.predict(self.caller, X[0])
        if reply is not None:
            self.last = CLASS_INDEX[reply["prediction"]]
        time.sleep(self.gap_s)
        return np.array([self.last])


# ---------------------------------------------------------------- callers

def paced(api, caller, deadline, per_minute, draw, rng):
    """Random (Poisson) gaps at an average rate, one patient per request."""
    while True:
        time.sleep(rng.exponential(60.0 / per_minute))
        if time.monotonic() >= deadline:
            return
        api.predict(caller, draw())


def run_caller(api, caller, deadline, speed, sampler, X, seed, bulk_requests):
    rng = np.random.default_rng(seed)
    kind = caller["kind"]
    if kind == "hospital":
        paced(api, caller, deadline, HOSPITAL_PER_MIN * speed, lambda: sampler.realistic(1)[0], rng)
    elif kind == "slow_mimic":
        paced(api, caller, deadline, SLOW_PER_MIN * speed, lambda: sampler.independent(1)[0], rng)
    elif kind == "bulk_attacker":
        for _ in range(bulk_requests):
            if time.monotonic() >= deadline:
                return
            api.predict(caller, sampler.uniform(1)[0])
            time.sleep(1.0 / (BULK_PER_SEC * speed))
    elif kind == "edge_finder":
        model = ApiModel(api, caller, deadline, EDGE_GAP_S / speed)
        try:
            gen.edge_search(X[rng.integers(len(X))], model, X.min(axis=0), X.max(axis=0), rng,
                            jitter_features=3, jitter_sd=0.02)
        except WindowOver:
            pass


def write_truth(callers, start, end, counts=None):
    with (OUT / "ground_truth_live.csv").open("w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["caller_id", "profile", "variant", "actor", "is_attacker", "source_ip",
                    "first_request", "last_request", "n_requests"])
        for c in callers:
            profile, variant, attacker = PROFILES[c["kind"]]
            n = "" if counts is None else sum(counts[c["caller_id"]].values())
            w.writerow([c["caller_id"], profile, variant, c["caller_id"], str(attacker).lower(), "",
                        start.strftime("%Y-%m-%d %H:%M:%S"), end.strftime("%Y-%m-%d %H:%M:%S"), n])


def run(args):
    callers = json.loads(Path(args.keys).read_text())
    OUT.mkdir(parents=True, exist_ok=True)
    X, *_ = gen.load_data()
    start = datetime.now(timezone.utc)
    end = start + timedelta(minutes=args.minutes)
    write_truth(callers, start, end)          # written first, so it exists even if the run dies
    print(f"{len(callers)} callers -> {args.url} for {args.minutes} min at speed {args.speed}")

    api = Api(args.url, gcp_identity=args.gcp_identity)
    deadline = time.monotonic() + args.minutes * 60
    threads = []
    for i, c in enumerate(callers):
        sampler = gen.InputSampler(X, np.random.default_rng(args.seed + i))
        t = threading.Thread(target=run_caller, daemon=True,
                             args=(api, c, deadline, args.speed, sampler, X, args.seed + 1000 + i,
                                   args.bulk_requests))
        t.start()
        threads.append(t)
    for t in threads:
        t.join(timeout=args.minutes * 60 + 30)

    actual_end = datetime.now(timezone.utc)
    write_truth(callers, start, actual_end, api.stats)
    with (OUT / "run_summary.csv").open("w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["caller_id", "kind", "status", "count"])
        for c in callers:
            for status, n in sorted(api.stats[c["caller_id"]].items(), key=lambda kv: str(kv[0])):
                w.writerow([c["caller_id"], c["kind"], status, n])

    print(f"{'caller':<20}{'kind':<15}responses by status")
    for c in callers:
        s = api.stats[c["caller_id"]]
        print(f"{c['caller_id']:<20}{c['kind']:<15}" + ", ".join(f"{k}: {v}" for k, v in sorted(s.items(), key=lambda kv: str(kv[0]))))
    failed = sum(n for s in api.stats.values() for k, n in s.items() if k != 200)
    print(f"total {sum(sum(s.values()) for s in api.stats.values())} requests, {failed} not 200")
    return 1 if failed and args.fail_on_errors else 0


def main():
    p = argparse.ArgumentParser(description="Live traffic for the prediction API")
    sub = p.add_subparsers(dest="cmd", required=True)
    k = sub.add_parser("make-keys", help="create one key per caller")
    k.add_argument("--hospitals", type=int, default=1)
    k.add_argument("--bulk", type=int, default=1)
    k.add_argument("--edge", type=int, default=1)
    k.add_argument("--slow", type=int, default=1)
    r = sub.add_parser("run", help="send traffic for a short window")
    r.add_argument("--url", required=True, help="API base URL, e.g. http://localhost:8080")
    r.add_argument("--keys", default=str(OUT / "keys.local.json"))
    r.add_argument("--minutes", type=float, default=10.0, help="length of the window")
    r.add_argument("--speed", type=float, default=1.0, help="pace multiplier for every caller")
    r.add_argument("--bulk-requests", type=int, default=600, help="bulk attacker's total requests")
    r.add_argument("--seed", type=int, default=7)
    r.add_argument("--fail-on-errors", action="store_true", help="exit 1 if any response was not 200")
    r.add_argument("--gcp-identity", action="store_true",
                   help="send a Google identity token (only if the Cloud Run service is not public)")
    args = p.parse_args()
    sys.exit(make_keys(args) if args.cmd == "make-keys" else run(args))


if __name__ == "__main__":
    main()
