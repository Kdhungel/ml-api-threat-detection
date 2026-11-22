# Breast cancer prediction API.
# Built by Cloud Build (infra/api/deploy.sh), run on Cloud Run.
# Locally:  docker build -t ml-api-model api/  &&  docker run -p 8080:8080 \
#             -e API_KEY_HASHES="$(cat path/to/hashes.json)" ml-api-model

# Exact tag, same Python version the dependencies were locked with.
FROM python:3.12.4-slim-bookworm

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

# Dependencies first, so code changes do not reinstall them.
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app/ app/

# Train at build time on scikit-learn's built-in dataset: no data file is copied
# in, and the container starts without training.
RUN python -m app.train

# Run as an unprivileged user that owns nothing in the image.
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin api
USER 10001

# Cloud Run sets PORT; 8080 is the default.
ENV PORT=8080
EXPOSE 8080
CMD ["sh", "-c", "exec uvicorn app.main:app --host 0.0.0.0 --port ${PORT} --workers 1"]
