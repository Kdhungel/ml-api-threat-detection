"""Local tests for the API. No GCP needed: keys and the log writer are injected.

Run from the repository root:  .venv/bin/python -m pytest api/tests -q
"""

import io
import json
import os
import re
import secrets
import sys
from pathlib import Path

import numpy as np
import pytest

os.environ["API_NO_AUTOSTART"] = "1"  # do not build the module-level app from env vars
API_DIR = Path(__file__).resolve().parents[1]
ROOT = API_DIR.parent
sys.path.insert(0, str(API_DIR))
sys.path.insert(0, str(ROOT / "traffic"))

from fastapi.testclient import TestClient  # noqa: E402

from app import model as model_mod  # noqa: E402
from app.auth import KeyStore, hash_key  # noqa: E402
from app.logs import StdoutWriter, encode_row, format_float  # noqa: E402
from app.main import create_app  # noqa: E402

RAW_KEY = secrets.token_urlsafe(32)
CALLER = "caller_" + secrets.token_hex(6)
PATIENTS = model_mod._data.data[:5]                       # five real patients
EXPECTED_KEYS = (["caller_id", "request_time", "source_ip"] + model_mod.FEATURES
                 + ["prediction", "confidence", "latency_ms"])


@pytest.fixture(scope="module")
def model():
    return model_mod.load()


@pytest.fixture
def setup(model, capsys):
    stream = io.StringIO()
    app = create_app(keys=KeyStore({hash_key(RAW_KEY): CALLER}), writer=StdoutWriter(stream), model=model)
    client = TestClient(app)

    def log_rows():
        return [json.loads(line) for line in stream.getvalue().splitlines()]

    return client, stream, log_rows


def post(client, body, key=RAW_KEY, headers=None):
    h = {"X-API-Key": key} if key is not None else {}
    h.update(headers or {})
    return client.post("/predict", json=body, headers=h)


# ---------------------------------------------------------------- auth

def test_valid_key_single_patient(setup, model):
    client, _, log_rows = setup
    r = post(client, {"features": PATIENTS[0].tolist()})
    assert r.status_code == 200
    body = r.json()
    expected = model_mod.CLASS_NAMES[model.predict(PATIENTS[:1])[0]]
    assert body["prediction"] == expected
    assert 0.5 <= body["confidence"] <= 1.0
    assert len(log_rows()) == 1


@pytest.mark.parametrize("key", [None, "", "wrong-" + RAW_KEY, RAW_KEY.upper()])
def test_bad_or_missing_key_is_401_and_not_logged(setup, key):
    client, _, log_rows = setup
    r = post(client, {"features": PATIENTS[0].tolist()}, key=key)
    assert r.status_code == 401
    assert log_rows() == []          # refused requests never reach the request log


def test_auth_checked_before_body(setup):
    client, _, _ = setup
    r = client.post("/predict", content=b"not json", headers={"X-API-Key": "nope"})
    assert r.status_code == 401


def test_caller_id_comes_from_key_not_body(setup):
    client, _, log_rows = setup
    r = post(client, {"features": PATIENTS[0].tolist(), "caller_id": "someone_else"})
    assert r.status_code == 200
    assert log_rows()[0]["caller_id"] == CALLER


# ---------------------------------------------------------------- batches and log rows

def test_batch_one_log_row_per_patient(setup, model):
    client, _, log_rows = setup
    r = post(client, {"instances": PATIENTS.tolist()})
    assert r.status_code == 200
    preds = r.json()["predictions"]
    assert [p["prediction"] for p in preds] == [model_mod.CLASS_NAMES[c] for c in model.predict(PATIENTS)]
    rows = log_rows()
    assert len(rows) == len(PATIENTS)
    for row, patient, pred in zip(rows, PATIENTS, preds):
        assert list(row) == EXPECTED_KEYS                      # flat snake_case, fixed order
        assert [row[f] for f in model_mod.FEATURES] == patient.tolist()
        assert row["prediction"] == pred["prediction"]
        assert row["caller_id"] == CALLER
    assert len({row["request_time"] for row in rows}) == 1     # one request, one time


def test_batch_limits(setup):
    client, _, log_rows = setup
    assert post(client, {"instances": []}).status_code == 422
    assert post(client, {"instances": [PATIENTS[0].tolist()] * 101}).status_code == 422
    assert post(client, {"instances": [PATIENTS[0].tolist()] * 100}).status_code == 200
    assert len(log_rows()) == 100


@pytest.mark.parametrize("body", [
    {"features": [1.0] * 29},
    {"features": [1.0] * 31},
    {"features": [1.0] * 29 + ["x"]},
    {"features": [1.0] * 29 + [True]},
    {"features": [1.0] * 30, "instances": [[1.0] * 30]},
    {},
    [1.0] * 30,
])
def test_invalid_bodies_are_422_and_not_logged(setup, body):
    client, _, log_rows = setup
    assert post(client, body).status_code == 422
    assert log_rows() == []


def test_nan_and_infinity_rejected(setup):
    client, _, _ = setup
    for bad in ("NaN", "Infinity"):
        text = '{"features": [' + ", ".join(["1.0"] * 29 + [bad]) + "]}"
        r = client.post("/predict", content=text, headers={"X-API-Key": RAW_KEY,
                                                           "Content-Type": "application/json"})
        assert r.status_code == 422


# ---------------------------------------------------------------- decimals

NUMBER_FIELDS = model_mod.FEATURES + ["confidence", "latency_ms"]


def test_numbers_always_written_as_decimals(setup):
    client, stream, _ = setup
    integers = [0] * 15 + [1] * 15                       # a caller sending whole numbers
    assert post(client, {"features": integers}).status_code == 200
    line = stream.getvalue().splitlines()[0]
    for field in NUMBER_FIELDS:
        token = re.search(rf'"{field}": ([^,}}]+)', line).group(1)
        assert "." in token, f"{field} written as {token}"
    assert '"mean_radius": 0.0' in line


@pytest.mark.parametrize("v,text", [(0.0, "0.0"), (1.0, "1.0"), (1e-05, "1.0e-05"),
                                    (2.5e-07, "2.5e-07"), (14.127, "14.127"), (1e20, "1.0e+20")])
def test_format_float(v, text):
    assert format_float(v) == text
    assert json.loads(text) == v


def test_encode_row_is_valid_json():
    row = {"a": "x", "b": 0.0, "c": 3.0}
    assert json.loads(encode_row(row)) == row


# ---------------------------------------------------------------- the raw key never leaks

def test_raw_key_never_in_any_output(setup, capsys):
    client, stream, _ = setup
    responses = [post(client, {"features": PATIENTS[0].tolist()}),
                 post(client, {"instances": PATIENTS.tolist()}),
                 post(client, {"features": [1.0] * 3}),
                 post(client, {"features": PATIENTS[0].tolist()}, key=RAW_KEY + "x")]
    out = capsys.readouterr()
    everything = stream.getvalue() + out.out + out.err + "".join(r.text for r in responses)
    assert RAW_KEY not in everything
    assert hash_key(RAW_KEY) not in everything


# ---------------------------------------------------------------- source_ip

def test_source_ip_is_last_forwarded_entry(setup):
    client, _, log_rows = setup
    post(client, {"features": PATIENTS[0].tolist()},
         headers={"X-Forwarded-For": "6.6.6.6, 203.0.113.7"})   # first entry is client-supplied
    assert log_rows()[0]["source_ip"] == "203.0.113.7"


def test_source_ip_without_header(setup):
    client, _, log_rows = setup
    post(client, {"features": PATIENTS[0].tolist()})
    assert log_rows()[0]["source_ip"] == "testclient"


# ---------------------------------------------------------------- health and model

def test_healthz(setup):
    client, _, _ = setup
    r = client.get("/healthz")
    assert r.status_code == 200 and r.json() == {"status": "ok"}


def test_model_matches_generator(model):
    import generate as gen

    X, y, _, _ = gen.load_data()
    gen_model = gen.train_model(X, y, 42)
    assert (gen_model.predict(X) == model.predict(X)).all()
    assert np.allclose(gen_model.predict_proba(X), model.predict_proba(X))


def test_key_store_rejects_malformed_hashes():
    with pytest.raises(ValueError):
        KeyStore({"not-a-hash": "caller_x"})
    assert KeyStore({}).caller_for("anything") is None


# ---------------------------------------------------------------- Cloud Logging writer (faked)

def test_cloud_writer_uses_log_name_one_batch_and_request_time(monkeypatch, model):
    from datetime import datetime, timezone

    import google.cloud.logging as cloud_logging

    calls = {"entries": [], "commits": 0}

    class FakeBatch:
        def log_struct(self, info, severity=None, timestamp=None):
            calls["entries"].append((info, severity, timestamp))

        def commit(self):
            calls["commits"] += 1

    class FakeClient:
        def logger(self, name):
            calls["log_name"] = name
            return type("L", (), {"batch": lambda self: FakeBatch()})()

    monkeypatch.setattr(cloud_logging, "Client", FakeClient)
    monkeypatch.setenv("LOG_TARGET", "cloud")
    monkeypatch.setenv("LOG_NAME", "api_requests_test")
    from app.logs import make_writer

    app = create_app(keys=KeyStore({hash_key(RAW_KEY): CALLER}), writer=make_writer(), model=model)
    before = datetime.now(timezone.utc)
    r = post(TestClient(app), {"instances": PATIENTS[:3].tolist()})
    assert r.status_code == 200
    assert calls["log_name"] == "api_requests_test"
    assert calls["commits"] == 1 and len(calls["entries"]) == 3       # one batch, one entry per patient
    info, severity, ts = calls["entries"][0]
    assert severity == "INFO" and ts >= before
    assert info["request_time"] == ts.isoformat(timespec="microseconds")
    assert all(isinstance(info[f], float) for f in NUMBER_FIELDS)
    assert RAW_KEY not in json.dumps([e[0] for e in calls["entries"]])
