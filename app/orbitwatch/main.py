"""OrbitWatch API: satellite positions and close-approach (conjunction) checks.

Endpoints
  GET /healthz                      liveness: the process is up (never touches the network)
  GET /readyz                       readiness: the satellite catalog is loaded
  GET /metrics                      Prometheus metrics
  GET /satellites                   catalog list
  GET /satellites/{id}/position     where a satellite is now (or at ?at=ISO-8601), and its anomaly
                                    score from orbitwatch-anomaly (status "unavailable" if it can't say)
  GET /conjunctions                 pairs that come within ?threshold_km in the next ?hours
  POST /admin/refresh               re-read the cached catalog file now (needs the X-API-Key header)

Fault injection (off by default) for the canary and game-day phases:
  FAULT_ERROR_RATE=0.3   return HTTP 500 for ~30% of API requests
  FAULT_LATENCY_MS=800   add 800 ms to every API request
"""

from __future__ import annotations

import asyncio
import hmac
import logging
import math
import os
import random
import re
import time
import uuid
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from pathlib import Path

from fastapi import Depends, FastAPI, Header, HTTPException, Query, Request
from fastapi.responses import JSONResponse, PlainTextResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest
from starlette.routing import Match

from . import RELEASE, anomaly, logs
from .catalog import Catalog

logs.setup()
LOG = logging.getLogger("orbitwatch.api")

VERSION = os.environ.get("APP_VERSION", "dev")
DEFAULT_ADMIN_KEY_FILE = "/var/run/secrets/orbitwatch/admin-key"
REQUEST_ID = re.compile(r"[A-Za-z0-9._-]{1,64}")

REQUESTS = Counter("orbitwatch_http_requests_total", "HTTP requests", ["method", "route", "status"])
LATENCY = Histogram("orbitwatch_http_request_duration_seconds", "Request latency", ["route"],
                    # 0.3 is the latency SLO's threshold: it must be a bucket of its own
                    buckets=(0.01, 0.025, 0.05, 0.1, 0.25, 0.3, 0.5, 1, 2.5, 5))
CATALOG_SIZE = Gauge("orbitwatch_catalog_satellites", "Satellites in the catalog")
CATALOG_AGE = Gauge("orbitwatch_catalog_age_seconds", "Time since CelesTrak last confirmed the data (NaN: sample)")
CATALOG_SOURCE = Gauge("orbitwatch_catalog_source", "1 for the source in use", ["source"])
CONJUNCTIONS = Counter("orbitwatch_conjunctions_found_total", "Close approaches reported")
BUILD = Gauge("orbitwatch_build_info", "Build information", ["version"])

catalog = Catalog()
scorer = anomaly.Client()


@asynccontextmanager
async def lifespan(_app: FastAPI):
    catalog.reload()  # falls back to the sample file if there is no cache yet
    if catalog.path:
        catalog.start_background_reload()
    BUILD.labels(VERSION).set(1)
    yield


app = FastAPI(title="OrbitWatch", version=VERSION, lifespan=lifespan)

PROBE_PATHS = {"/healthz", "/readyz", "/metrics"}


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    path = request.url.path
    if path in PROBE_PATHS:
        return await call_next(request)
    given = request.headers.get("x-request-id", "")
    request_id = given if REQUEST_ID.fullmatch(given) else uuid.uuid4().hex
    delay_ms = int(os.environ.get("FAULT_LATENCY_MS", "0"))
    if delay_ms:
        await asyncio.sleep(delay_ms / 1000)
    if random.random() < float(os.environ.get("FAULT_ERROR_RATE", "0")):
        response = JSONResponse({"detail": "injected fault"}, status_code=500)
    else:
        try:
            response = await call_next(request)
        except Exception:  # a crash is a 500 for the user, so it must count against the SLO
            LOG.exception("unhandled error", extra={"fields": {"request_id": request_id}})
            response = JSONResponse({"detail": "internal error"}, status_code=500)
    _record(request, response.status_code, start, request_id)
    response.headers["X-Request-ID"] = request_id
    return response


def _route(request: Request) -> str:
    """The route template, never the raw path: that would make a new time series per URL."""
    route = request.scope.get("route")
    if route is None:  # an injected fault answers before routing
        route = next((r for r in app.routes if r.matches(request.scope)[0] == Match.FULL), None)
    return getattr(route, "path", None) or "unmatched"


def _record(request: Request, status: int, start: float, request_id: str) -> None:
    route, seconds = _route(request), time.perf_counter() - start
    REQUESTS.labels(request.method, route, str(status)).inc()
    LATENCY.labels(route).observe(seconds)
    LOG.log(logging.ERROR if status >= 500 else logging.INFO, "request", extra={"fields": {
        "request_id": request_id, "method": request.method, "route": route, "status": status,
        "duration_ms": round(seconds * 1000, 1)}})


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/readyz")
def readyz():
    if catalog.size == 0:
        raise HTTPException(503, "catalog not loaded")
    return {"status": "ready", "satellites": catalog.size, "source": catalog.source,
            "catalog_age_seconds": None if catalog.age_seconds is None else int(catalog.age_seconds)}


@app.get("/metrics")
def metrics():
    CATALOG_SIZE.set(catalog.size)
    CATALOG_AGE.set(math.nan if catalog.age_seconds is None else catalog.age_seconds)
    for source in ("celestrak-cache", "sample"):
        CATALOG_SOURCE.labels(source).set(source == catalog.source)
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
    return {**pos.__dict__, "anomaly": scorer.lookup(norad_id)}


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
    return {"refreshed": catalog.reload(), "satellites": catalog.size, "source": catalog.source}
