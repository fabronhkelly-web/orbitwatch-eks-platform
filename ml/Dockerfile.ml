# orbitwatch-ml: the training Job, the data job, the registry restore and the MLflow server.
# One image for all four, so the MLflow server is an image this repository builds, scans and
# signs (Kyverno admits nothing else in the namespace), at a version pinned in the lock file.
# Base pinned by digest; every Python package pinned with hashes (requirements-ml.txt).
FROM python:3.12.16-slim@sha256:d348349087e79cfc52b4a3eda389c62ff9cee8f71f01cafb9e0f4e3e7eb70c14

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    MLFLOW_DISABLE_AGENT_HINT=1 \
    HOME=/tmp

WORKDIR /app
COPY requirements-ml.txt .
RUN pip install --require-hashes --no-deps -r requirements-ml.txt

COPY orbitwatch_ml/ orbitwatch_ml/

# Numeric UID so Kubernetes can verify runAsNonRoot; the root filesystem is read-only at run time
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin app
USER 10001

HEALTHCHECK NONE
CMD ["python", "-m", "orbitwatch_ml.train"]
