"""HTTP service: POST /predict, GET /healthz.

POST /predict
  Header  X-API-Key: <key>
  Body    one patient:  {"features": [30 numbers]}
          a batch:      {"instances": [[30 numbers], [30 numbers], ...]}   (1 to MAX_BATCH)
  Numbers are in the order of app.model.FEATURES (mean_radius first,
  worst_fractal_dimension last).
  Reply   one patient:  {"prediction": "benign", "confidence": 0.98}
          a batch:      {"predictions": [{"prediction": ..., "confidence": ...}, ...]}
  401 if the key is missing or unknown (checked before the body is read),
  422 if the body is not valid.

Every patient in a successful call produces one log row (see app/logs.py).

Run locally:
  API_KEY_HASHES_FILE=path/to/hashes.json uvicorn app.main:app --port 8080
"""

import math
import os
import time
from datetime import datetime, timezone

import numpy as np
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from . import model as model_mod
from .auth import KeyStore
from .logs import make_writer, ops_log

MAX_BATCH = int(os.environ.get("MAX_BATCH", "100"))
# How many proxies in front of the app append to X-Forwarded-For. Cloud Run's
# front end appends the address it saw, so with nothing else in front the
# client is the LAST entry (hops = 1). Entries to the left of it were sent by
# the client and cannot be trusted.
TRUSTED_PROXY_HOPS = int(os.environ.get("TRUSTED_PROXY_HOPS", "1"))


def client_ip(request):
    xff = [e.strip() for e in request.headers.get("x-forwarded-for", "").split(",") if e.strip()]
    if len(xff) >= TRUSTED_PROXY_HOPS > 0:
        return xff[-TRUSTED_PROXY_HOPS]
    return request.client.host if request.client else ""


def _is_number(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def parse_patients(body):
    """The list of patients in a request body, or raise ValueError with the reason."""
    if not isinstance(body, dict):
        raise ValueError("body must be a JSON object")
    has_one, has_many = "features" in body, "instances" in body
    if has_one == has_many:
        raise ValueError("send exactly one of 'features' (one patient) or 'instances' (a batch)")
    patients = [body["features"]] if has_one else body["instances"]
    if not isinstance(patients, list) or not 1 <= len(patients) <= MAX_BATCH:
        raise ValueError(f"'instances' must be a list of 1 to {MAX_BATCH} patients")
    for i, p in enumerate(patients):
        if not isinstance(p, list) or len(p) != len(model_mod.FEATURES):
            raise ValueError(f"patient {i}: expected a list of {len(model_mod.FEATURES)} numbers")
        if not all(_is_number(v) for v in p):
            raise ValueError(f"patient {i}: every value must be a finite number")
    return [[float(v) for v in p] for p in patients], has_one


def create_app(keys=None, writer=None, model=None):
    keys = keys if keys is not None else KeyStore.from_env()
    writer = writer if writer is not None else make_writer()
    model = model if model is not None else model_mod.load()
    app = FastAPI(title="Breast cancer prediction API", docs_url=None, redoc_url=None)

    @app.get("/healthz")
    def healthz():
        return {"status": "ok"}

    @app.post("/predict")
    async def predict(request: Request):
        received = time.perf_counter()
        request_time = datetime.now(timezone.utc)
        source_ip = client_ip(request)

        # Authenticate first, before reading the body. caller_id comes from the key only.
        raw_key = request.headers.get("x-api-key")
        caller_id = keys.caller_for(raw_key)
        if caller_id is None:
            ops_log("WARNING", "auth_failed", source_ip=source_ip,
                    reason="missing key" if not raw_key else "unknown key")
            return JSONResponse({"error": "invalid or missing API key"}, status_code=401)

        try:
            patients, single = parse_patients(await request.json())
        except ValueError as e:  # includes malformed JSON
            return JSONResponse({"error": str(e)}, status_code=422)

        X = np.array(patients)
        proba = model.predict_proba(X)
        labels = proba.argmax(axis=1)
        results = [{"prediction": model_mod.CLASS_NAMES[c], "confidence": float(proba[i, c])}
                   for i, c in enumerate(labels)]

        # One row per patient. latency_ms is the time for the whole request up to
        # this point, so every patient in a batch shares it.
        latency_ms = (time.perf_counter() - received) * 1000.0
        rows = []
        for p, r in zip(patients, results):
            row = {"caller_id": caller_id,
                   "request_time": request_time.isoformat(timespec="microseconds"),
                   "source_ip": source_ip}
            row.update(zip(model_mod.FEATURES, p))
            row.update(prediction=r["prediction"], confidence=r["confidence"],
                       latency_ms=float(latency_ms))
            rows.append(row)
        try:
            writer.write(rows, request_time)
        except Exception as e:  # keep serving; the failure itself is logged and alertable
            ops_log("ERROR", "log_write_failed", error=type(e).__name__, rows=len(rows))

        return results[0] if single else {"predictions": results}

    return app


app = create_app() if os.environ.get("API_NO_AUTOSTART") != "1" else None
