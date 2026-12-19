# OrbitWatch API image
# - small base, non-root user (OpenShift/Kyverno "restricted" friendly), read-only root FS ready
# - dependencies in their own layer so code changes rebuild in seconds
FROM python:3.12-slim AS base

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app
COPY requirements.txt .
RUN pip install -r requirements.txt

COPY orbitwatch/ orbitwatch/
COPY data/ data/

# Numeric UID so Kubernetes can verify runAsNonRoot
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin app
USER 10001

EXPOSE 8080
HEALTHCHECK NONE
CMD ["uvicorn", "orbitwatch.main:app", "--host", "0.0.0.0", "--port", "8080", "--no-access-log"]
