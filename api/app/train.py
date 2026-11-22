"""Build-time training: python -m app.train  (run by the Dockerfile).

Writes model/model.joblib so the container starts without training.
"""

import joblib

from .model import DEFAULT_MODEL_PATH, train

if __name__ == "__main__":
    model, accuracy = train()
    DEFAULT_MODEL_PATH.parent.mkdir(parents=True, exist_ok=True)
    joblib.dump(model, DEFAULT_MODEL_PATH)
    print(f"trained: held-out accuracy {accuracy:.3f}, saved {DEFAULT_MODEL_PATH}")
