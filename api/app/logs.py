"""Request log writers. One log entry per patient.

Two writers with the same interface, write(rows, timestamp):
  CloudLogWriter   Cloud Logging client, log name LOG_NAME (infra/config.sh).
                   Each row becomes a structured entry (jsonPayload). The entry's
                   timestamp is set to the request time, so the BigQuery sink's
                   partition column and request_time are the same moment.
                   All rows of one request are sent in one batch (one API call).
  StdoutWriter     one JSON line per row on stdout, for local runs and tests.

Only request rows go to LOG_NAME. Anything else (refused keys, write failures)
goes to stdout as operational logs, so the BigQuery table built from LOG_NAME
contains nothing but requests.

Every number in a row is a float, written with a decimal point (0.0, never 0):
the BigQuery sink guesses column types from the first entries it sees.
"""

import json
import os
import sys


def format_float(v):
    """JSON text for a float that always contains a decimal point."""
    s = repr(float(v))                 # shortest exact form: 0.0, 14.2, 1e-05
    mantissa, _, exponent = s.partition("e")
    if "." not in mantissa:
        mantissa += ".0"               # 1e-05 -> 1.0e-05
    return mantissa + ("e" + exponent if exponent else "")


def encode_row(row):
    """One flat row as a JSON object, with format_float for every float."""
    parts = []
    for k, v in row.items():
        if isinstance(v, float):
            val = format_float(v)
        else:
            val = json.dumps(v)
        parts.append(f"{json.dumps(k)}: {val}")
    return "{" + ", ".join(parts) + "}"


def ops_log(severity, event, **fields):
    """Operational log line (never a request row, never a raw key)."""
    print(json.dumps({"severity": severity, "event": event, **fields}), file=sys.stdout, flush=True)


class StdoutWriter:
    def __init__(self, stream=None):
        self.stream = stream or sys.stdout

    def write(self, rows, timestamp):
        for row in rows:
            self.stream.write(encode_row(row) + "\n")
        self.stream.flush()


class CloudLogWriter:
    def __init__(self, log_name):
        from google.cloud import logging as cloud_logging  # only needed on GCP

        self.logger = cloud_logging.Client().logger(log_name)

    def write(self, rows, timestamp):
        batch = self.logger.batch()
        for row in rows:
            batch.log_struct(row, severity="INFO", timestamp=timestamp)
        batch.commit()


def make_writer():
    """Cloud Logging on Cloud Run (K_SERVICE is set there), stdout elsewhere.
    LOG_TARGET=cloud or LOG_TARGET=stdout overrides."""
    target = os.environ.get("LOG_TARGET") or ("cloud" if os.environ.get("K_SERVICE") else "stdout")
    if target == "cloud":
        return CloudLogWriter(os.environ.get("LOG_NAME", "api_requests"))
    return StdoutWriter()
