"""The served model: the same logistic regression pipeline as traffic/generate.py.

Trained on scikit-learn's built-in breast cancer dataset, so no data file is
needed. Training happens once at image build time (app/train.py writes
model/model.joblib); the running service only loads it.
"""

import os
from pathlib import Path

import joblib
from sklearn.datasets import load_breast_cancer
from sklearn.linear_model import LogisticRegression
from sklearn.model_selection import train_test_split
from sklearn.pipeline import make_pipeline
from sklearn.preprocessing import StandardScaler

SEED = 42
DEFAULT_MODEL_PATH = Path(__file__).resolve().parents[1] / "model" / "model.joblib"

_data = load_breast_cancer()
# "mean radius" -> "mean_radius": the same names the logs and BigQuery use.
FEATURES = [n.replace(" ", "_") for n in _data.feature_names]
CLASS_NAMES = list(_data.target_names)  # ["malignant", "benign"], index = model output


def train(seed=SEED):
    """Identical to traffic/generate.py train_model(): check accuracy on a held-out
    quarter, then refit on all 569 patients. Returns (pipeline, held-out accuracy)."""
    X, y = _data.data, _data.target
    X_tr, X_te, y_tr, y_te = train_test_split(X, y, test_size=0.25, random_state=seed, stratify=y)
    model = make_pipeline(StandardScaler(), LogisticRegression(max_iter=5000))
    model.fit(X_tr, y_tr)
    accuracy = model.score(X_te, y_te)
    model.fit(X, y)
    return model, accuracy


def load(path=None):
    """Load the model saved at build time. When running from source without a
    build (local development, tests), train it in memory instead."""
    path = Path(path or os.environ.get("MODEL_PATH", DEFAULT_MODEL_PATH))
    if path.exists():
        return joblib.load(path)
    model, _ = train()
    return model
