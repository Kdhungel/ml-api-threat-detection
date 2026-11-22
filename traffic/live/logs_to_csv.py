"""Turn a local API's JSON log lines into the request_logs.csv format, so the
Python detector (detection/prototype/evaluate.py) can score a local live run.

  python traffic/live/logs_to_csv.py api_stdout.log --out traffic/live/out/local_run

Keeps only request rows (lines that carry every feature); operational lines such
as auth_failed are skipped. Copies ground_truth_live.csv next to it as
ground_truth.csv. On GCP this step is not needed: the logs go to BigQuery.
"""

import argparse
import csv
import json
import shutil
import sys
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "detection" / "prototype"))
from signals import FEATURES  # noqa: E402

HERE = Path(__file__).resolve().parent


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("log_file")
    p.add_argument("--out", default=str(HERE / "out" / "local_run"))
    p.add_argument("--truth", default=str(HERE / "out" / "ground_truth_live.csv"))
    args = p.parse_args()

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    kept = skipped = 0
    with open(args.log_file) as src, (out / "request_logs.csv").open("w", newline="") as dst:
        w = csv.writer(dst, lineterminator="\n")
        w.writerow(["caller_id", "request_time", "source_ip", *FEATURES, "prediction", "confidence", "latency_ms"])
        for line in src:
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                skipped += 1
                continue
            if not all(f in row for f in FEATURES):
                skipped += 1
                continue
            t = datetime.fromisoformat(row["request_time"]).strftime("%Y-%m-%d %H:%M:%S.%f")
            w.writerow([row["caller_id"], t, row["source_ip"], *(row[f] for f in FEATURES),
                        row["prediction"], row["confidence"], row["latency_ms"]])
            kept += 1
    shutil.copy(args.truth, out / "ground_truth.csv")
    print(f"{kept} request rows written to {out / 'request_logs.csv'}, {skipped} other lines skipped")


if __name__ == "__main__":
    main()
