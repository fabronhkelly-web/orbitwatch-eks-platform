"""OrbitWatch API: satellite positions and close-approach (conjunction) checks.

Endpoints
  GET /healthz                      liveness: the process is up (never touches the network)
  GET /readyz                       readiness: the satellite catalog is loaded
  GET /metrics                      Prometheus metrics
  GET /satellites                   catalog list
  GET /satellites/{id}/position     where a satellite is now (or at ?at=ISO-8601)
  GET /conjunctions                 pairs that come within ?threshold_km in the next ?hours
  POST /admin/refresh               reload the catalog now (needs the X-API-Key header)

Fault injection (off by default) for the canary and game-day phases:
  FAULT_ERROR_RATE=0.3   return HTTP 500 for ~30% of API requests
  FAULT_LATENCY_MS=800   add 800 ms to every API request
"""

from __future__ import annotations

import asyncio
import hmac
import logging
import os
import random
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from pathlib import Path

from fastapi import Depends, FastAPI, Header, HTTPException, Query, Request
from fastapi.responses import JSONResponse, PlainTextResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest

from . import RELEASE
from .catalog import Catalog

logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO"),
                    format='{"time":"%(asctime)s","level":"%(levelname)s","logger":"%(name)s","msg":"%(message)s"}')

VERSION = os.environ.get("APP_VERSION", "dev")
DEFAULT_ADMIN_KEY_FILE = "/var/run/secrets/orbitwatch/admin-key"
ADMIN_REFRESH_MIN_SECONDS = 60  # CelesTrak blocks clients that download too often

REQUESTS = Counter("orbitwatch_http_requests_total", "HTTP requests", ["method", "route", "status"])
LATENCY = Histogram("orbitwatch_http_request_duration_seconds", "Request latency", ["route"],
                    buckets=(0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5))
CATALOG_SIZE = Gauge("orbitwatch_catalog_satellites", "Satellites in the catalog")
CATALOG_AGE = Gauge("orbitwatch_catalog_last_refresh_timestamp_seconds", "Unix time of the last catalog load")
CONJUNCTIONS = Counter("orbitwatch_conjunctions_found_total", "Close approaches reported")
BUILD = Gauge("orbitwatch_build_info", "Build information", ["version"])

catalog = Catalog()


@asynccontextmanager
async def lifespan(_app: FastAPI):
    catalog.refresh()  # falls back to the sample file if the download fails
    if catalog.url:
        catalog.start_background_refresh()
    BUILD.labels(VERSION).set(1)
    yield


app = FastAPI(title="OrbitWatch", version=VERSION, lifespan=lifespan)

PROBE_PATHS = {"/healthz", "/readyz", "/metrics"}


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    path = request.url.path
    if path not in PROBE_PATHS:
        delay_ms = int(os.environ.get("FAULT_LATENCY_MS", "0"))
        if delay_ms:
            await asyncio.sleep(delay_ms / 1000)
        if random.random() < float(os.environ.get("FAULT_ERROR_RATE", "0")):
            response = JSONResponse({"detail": "injected fault"}, status_code=500)
            _record(request, response.status_code, start)
            return response
    response = await call_next(request)
    _record(request, response.status_code, start)
    return response


def _record(request: Request, status: int, start: float) -> None:
    route = request.scope.get("route")
    template = getattr(route, "path", None) or ("unmatched" if status == 404 else request.url.path)
    if template in PROBE_PATHS:
        return
    REQUESTS.labels(request.method, template, str(status)).inc()
    LATENCY.labels(template).observe(time.perf_counter() - start)


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/readyz")
def readyz():
    if catalog.size == 0:
        raise HTTPException(503, "catalog not loaded")
    return {"status": "ready", "satellites": catalog.size, "source": catalog.source}


@app.get("/metrics")
def metrics():
    CATALOG_SIZE.set(catalog.size)
    CATALOG_AGE.set(catalog.last_refresh)
    return PlainTextResponse(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/")
def root():
    return {"service": "orbitwatch", "release": RELEASE, "version": VERSION,
            "satellites": catalog.size, "source": catalog.source}


@app.get("/satellites")
def satellites():
    return catalog.list()


@app.get("/satellites/{norad_id}/position")
def position(norad_id: int, at: datetime | None = None):
    when = at.astimezone(timezone.utc) if at and at.tzinfo else (at.replace(tzinfo=timezone.utc) if at else None)
    pos = catalog.position(norad_id, when)
    if pos is None:
        raise HTTPException(404, f"satellite {norad_id} not in catalog")
    return pos.__dict__


@app.get("/conjunctions")
def conjunctions(threshold_km: float = Query(50.0, gt=0, le=1000),
                 hours: float = Query(1.0, gt=0, le=24),
                 step_seconds: int = Query(60, ge=10, le=3600)):
    found = catalog.conjunctions(threshold_km, hours, step_seconds)
    CONJUNCTIONS.inc(len(found))
    return {"threshold_km": threshold_km, "hours": hours, "count": len(found), "conjunctions": found}


def require_admin_key(x_api_key: str | None = Header(default=None)) -> None:
    """Compare X-API-Key with the mounted secret. The file is read on every request, so a
    rotated key works without a restart. The key itself is never logged."""
    try:
        expected = Path(os.environ.get("ADMIN_KEY_FILE", DEFAULT_ADMIN_KEY_FILE)).read_bytes().strip()
    except OSError:
        expected = b""
    if not expected:  # missing or empty: refuse everyone
        raise HTTPException(503, "admin key not available")
    if not hmac.compare_digest((x_api_key or "").encode(), expected):
        raise HTTPException(401, "missing or wrong X-API-Key")


@app.post("/admin/refresh", dependencies=[Depends(require_admin_key)])
def admin_refresh():
    recent = time.time() - catalog.last_attempt < ADMIN_REFRESH_MIN_SECONDS
    refreshed = False if recent else catalog.refresh()
    return {"refreshed": refreshed, "satellites": catalog.size, "source": catalog.source}
