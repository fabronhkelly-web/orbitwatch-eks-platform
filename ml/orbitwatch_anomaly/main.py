"""orbitwatch-anomaly: scores element sets with the model version Git pins.

Endpoints
  GET  /healthz                      the process is up
  GET  /readyz                       a verified model and the catalog are loaded (else 503 and why)
  GET  /metrics                      Prometheus metrics, drift (PSI) included
  GET  /                             which model is serving
  GET  /satellites                   catalog numbers this scorer knows, one per line
  GET  /satellites/{id}/anomaly      score the object's current element set (the API calls this)
  POST /score                        score up to 500 element sets (CelesTrak OMM field names)

The model is never opened before its signed manifest and every digest are verified
(loader.py). If that fails, the pod stays up and not ready, says why on /readyz, in its log
and in orbitwatch_anomaly_model_refused{reason}, and tries again every RETRY_SECONDS: a
restored artifact heals it without a restart, and a tampered one never serves.
"""

from __future__ import annotations

import logging
import os
import threading
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from pathlib import Path

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse, PlainTextResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest
from pydantic import BaseModel, ConfigDict, Field
from starlette.routing import Match

from orbitwatch_ml import artifact, elements, logs
from orbitwatch_ml import data as D
from orbitwatch_ml import features as F

from . import drift, loader

logs.setup()
LOG = logging.getLogger("orbitwatch_anomaly")

RETRY_SECONDS = float(os.environ.get("RETRY_SECONDS", "30"))
CATALOG_SECONDS = float(os.environ.get("CATALOG_RELOAD_SECONDS", "600"))
MAX_BATCH = 500
REASONS = ("pin", "signature", "version", "digest", "manifest", "untrusted", "download")
PROBE_PATHS = {"/healthz", "/readyz", "/metrics"}

REQUESTS = Counter("orbitwatch_anomaly_requests_total", "HTTP requests", ["route", "status"])
LATENCY = Histogram("orbitwatch_anomaly_request_duration_seconds", "Request latency", ["route"],
                    # 0.2 is the scorer SLO's threshold: it must be a bucket of its own
                    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.2, 0.3, 0.5, 1, 2.5))
INFERENCE = Histogram("orbitwatch_anomaly_inference_seconds", "Time in the model per request", ["model_version"],
                      buckets=(0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.2, 0.5))
SCORED = Counter("orbitwatch_anomaly_scored_total", "Element sets scored", ["model_version"])
FLAGGED = Counter("orbitwatch_anomaly_flagged_total", "Element sets flagged as unusual", ["model_version"])
SCORE = Histogram("orbitwatch_anomaly_score", "Anomaly score (0 to 1, higher is more unusual)", ["model_version"],
                  buckets=(0.3, 0.35, 0.4, 0.45, 0.5, 0.55, 0.6, 0.65, 0.7, 0.75, 0.8))
PSI = Gauge("orbitwatch_anomaly_feature_psi", "Population stability index vs. the training sample",
            ["feature", "model_version"])
WINDOW = Gauge("orbitwatch_anomaly_drift_window_objects", "Distinct objects in the drift window (15 min)")
INFO = Gauge("orbitwatch_anomaly_model_info", "The model serving", ["model_version", "run_id"])
EXPECTED = Gauge("orbitwatch_anomaly_expected_flagged_share", "Share of the training sample the threshold flags",
                 ["model_version"])
LOADED = Gauge("orbitwatch_anomaly_model_loaded", "1 if a verified model is loaded")
REFUSED = Gauge("orbitwatch_anomaly_model_refused", "1 while the pinned artifact is refused, by reason", ["reason"])
CATALOG = Gauge("orbitwatch_anomaly_catalog_objects", "Objects in the scorer's catalog")
CATALOG_AGE = Gauge("orbitwatch_anomaly_catalog_age_seconds", "Time since the catalog snapshot was downloaded")
for _r in REASONS:
    REFUSED.labels(_r).set(0)


class Catalog:
    def __init__(self, ds: D.Dataset):
        self.ds = ds
        self.by_id = {es.norad_id: es for es in ds.current}
        self.launches = F.Launches(ds.current)
        self.loaded_at = time.time()


class Service:
    """Everything the endpoints need. Built from the environment, or by tests with fakes."""

    def __init__(self, pin: loader.Pin, s3, verifier, store: D.Store, workdir: Path):
        self.pin, self.s3, self.verifier, self.store, self.workdir = pin, s3, verifier, store, workdir
        self.loaded: loader.Loaded | None = None
        self.catalog: Catalog | None = None
        self.window: drift.Window | None = None
        self.refused: list[tuple[str, str]] = []
        self._stop = threading.Event()

    @classmethod
    def from_env(cls) -> Service:
        import boto3

        s3 = boto3.client("s3")
        pin = loader.Pin(os.environ["ML_BUCKET"], os.environ["MODEL_PATH"], os.environ["MODEL_VERSION"],
                         os.environ["MODEL_MANIFEST_SHA256"])
        verifier = artifact.SigstoreVerifier(os.environ["SIGNER_IDENTITY"],
                                             os.environ.get("SIGNER_ISSUER", artifact.ISSUER),
                                             offline=os.environ.get("SIGSTORE_OFFLINE", "") == "true")
        return cls(pin, s3, verifier, D.Store(pin.bucket, s3), Path(os.environ.get("MODEL_DIR", "/tmp/model")))

    # --- loading ---------------------------------------------------------------------
    def try_load_model(self) -> bool:
        try:
            loaded = loader.load(self.s3, self.pin, self.verifier, self.workdir)
        except artifact.Refused as err:
            self._refuse(err.reasons)
            return False
        except Exception as err:  # noqa: BLE001 - S3 or network: not an integrity problem
            self._refuse([("download", f"{type(err).__name__}: {err}"[:200])])
            return False
        m, v = loaded.model, loaded.pin.version
        self.loaded, self.refused = loaded, []
        self.window = drift.Window(F.monitored(m.features), m.reference.get("psi", {}))
        for r in REASONS:
            REFUSED.labels(r).set(0)
        LOADED.set(1)
        INFO.labels(v, loaded.manifest["run_id"]).set(1)
        EXPECTED.labels(v).set(float(m.reference.get("flag_share", 0.01)))
        SCORED.labels(v), FLAGGED.labels(v)  # start at 0, so rate() sees the first one
        LOG.info("model verified and loaded", extra={"fields": {
            "result": "loaded", "model_version": v, "run_id": loaded.manifest["run_id"],
            "manifest_sha256": self.pin.manifest_sha256, "features": m.features, "threshold": round(m.threshold, 4),
            "gate_passed": loaded.manifest["gate"]["passed"]}})
        return True

    def _refuse(self, reasons: list[tuple[str, str]]) -> None:
        self.refused = reasons
        LOADED.set(0)
        codes = {code for code, _ in reasons}
        for r in REASONS:
            REFUSED.labels(r).set(1 if r in codes else 0)
        LOG.error("model refused, not serving", extra={"fields": {
            "result": "refused", "model_version": self.pin.version, "reasons": sorted(codes),
            "detail": [f"{c}: {m}" for c, m in reasons]}})

    def try_load_catalog(self) -> bool:
        try:
            self.catalog = Catalog(D.load(self.store))
        except Exception as err:  # noqa: BLE001 - keep the old catalog, try again later
            LOG.warning("catalog not loaded", extra={"fields": {"error": f"{type(err).__name__}: {err}"[:300]}})
            return False
        CATALOG.set(len(self.catalog.by_id))
        return True

    def background(self) -> None:
        next_catalog = time.time() + CATALOG_SECONDS
        while not self._stop.wait(RETRY_SECONDS):
            if self.loaded is None:
                self.try_load_model()
            if self.catalog is None or time.time() >= next_catalog:
                self.try_load_catalog()
                next_catalog = time.time() + CATALOG_SECONDS

    def start(self) -> None:
        self.try_load_model()
        self.try_load_catalog()
        threading.Thread(target=self.background, daemon=True, name="loader").start()

    def stop(self) -> None:
        self._stop.set()

    # --- scoring ---------------------------------------------------------------------
    def score(self, rows: list[elements.ElementSet], now: float, keys: list[str | None]) -> list[dict]:
        if self.loaded is None or self.catalog is None:
            raise HTTPException(503, "no verified model loaded" if self.loaded is None else "no catalog loaded")
        m, v, cat = self.loaded.model, self.pin.version, self.catalog
        previous = {}
        for es in rows:
            p = cat.ds.previous.get(es.norad_id)
            c = cat.by_id.get(es.norad_id)
            if c is not None and c.epoch <= es.epoch - F.MIN_GAP_SECONDS:
                p = c  # a posted element set newer than the catalog's: the catalog's is its previous
            if p is not None:
                previous[es.norad_id] = p
        start = time.perf_counter()
        X = F.matrix(rows, now, m.features, cat.launches, previous)
        scores = m.scores(X)
        INFERENCE.labels(v).observe(time.perf_counter() - start)
        watched = self.window.names
        W = F.matrix(rows, now, watched, cat.launches, previous)
        out = []
        for es, key, s, w in zip(rows, keys, scores, W, strict=True):
            flagged = bool(s >= m.threshold)
            SCORED.labels(v).inc()
            if flagged:
                FLAGGED.labels(v).inc()
            SCORE.labels(v).observe(float(s))
            self.window.add(key, list(w))
            out.append({"norad_id": es.norad_id or None, "score": round(float(s), 4), "flagged": flagged})
        return out


service: Service | None = None


@asynccontextmanager
async def lifespan(_app: FastAPI):
    global service
    if service is None:
        service = Service.from_env()
    service.start()
    yield
    service.stop()


app = FastAPI(title="OrbitWatch anomaly scorer", lifespan=lifespan)


@app.middleware("http")
async def observe(request: Request, call_next):
    if request.url.path in PROBE_PATHS:
        return await call_next(request)
    start = time.perf_counter()
    try:
        response = await call_next(request)
    except Exception:  # a crash is a 500 for the caller, so it must count
        LOG.exception("unhandled error")
        response = JSONResponse({"detail": "internal error"}, status_code=500)
    route = request.scope.get("route") or next(
        (r for r in app.routes if r.matches(request.scope)[0] == Match.FULL), None)
    name = getattr(route, "path", None) or "unmatched"
    REQUESTS.labels(name, str(response.status_code)).inc()
    LATENCY.labels(name).observe(time.perf_counter() - start)
    return response


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/readyz")
def readyz():
    if service.loaded is None:
        status = "refused" if service.refused else "loading"
        return JSONResponse({"status": status, "model_version": service.pin.version,
                             "reasons": [f"{c}: {m}" for c, m in service.refused]}, status_code=503)
    if service.catalog is None:
        return JSONResponse({"status": "no catalog", "model_version": service.pin.version}, status_code=503)
    return {"status": "ready", "model_version": service.pin.version, "catalog_objects": len(service.catalog.by_id)}


@app.get("/metrics")
def metrics():
    if service.window is not None and service.loaded is not None:
        for name, value in service.window.psi().items():
            PSI.labels(name, service.pin.version).set(value)
        WINDOW.set(service.window.size())
    if service.catalog is not None:
        CATALOG_AGE.set(time.time() - service.catalog.ds.taken_at)
    return PlainTextResponse(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/")
def root():
    if service.loaded is None:
        return {"service": "orbitwatch-anomaly", "model_version": service.pin.version, "loaded": False}
    m, doc = service.loaded.model, service.loaded.manifest
    return {"service": "orbitwatch-anomaly", "model_version": service.pin.version, "loaded": True,
            "run_id": doc["run_id"], "features": m.features, "threshold": round(m.threshold, 4),
            "gate_passed": doc["gate"]["passed"], "manifest_sha256": service.pin.manifest_sha256}


@app.get("/satellites")
def satellites():
    if service.catalog is None:
        raise HTTPException(503, "no catalog loaded")
    return PlainTextResponse("\n".join(str(k) for k in sorted(service.catalog.by_id)) + "\n")


@app.get("/satellites/{norad_id}/anomaly")
def anomaly(norad_id: int):
    if service.catalog is None or service.loaded is None:
        raise HTTPException(503, "not ready")
    es = service.catalog.by_id.get(norad_id)
    if es is None:
        raise HTTPException(404, f"satellite {norad_id} not in the catalog")
    # Epoch age as the model learned it: when the catalog was downloaded, not now
    result = service.score([es], service.catalog.ds.taken_at, [str(norad_id)])[0]
    raw = F.raw_values(es, service.catalog.ds.taken_at, service.catalog.launches)
    siblings = service.catalog.launches.of(es)[0]
    return {**result, "name": es.name, "model_version": service.pin.version,
            "threshold": round(service.loaded.model.threshold, 4),
            "epoch": datetime.fromtimestamp(es.epoch, timezone.utc).isoformat(timespec="seconds"),
            "launch": es.launch or None, "launch_objects": siblings,
            "inclination_vs_launch_deg": round(raw["d_inclination_launch"], 4),
            "mean_motion_vs_launch": round(raw["d_mean_motion_launch"], 5)}


class OMM(BaseModel):
    """One element set, with CelesTrak's OMM field names."""
    model_config = ConfigDict(extra="ignore")
    NORAD_CAT_ID: int | None = None
    OBJECT_ID: str = ""
    OBJECT_NAME: str = ""
    EPOCH: datetime
    MEAN_MOTION: float = Field(gt=0, lt=20)
    ECCENTRICITY: float = Field(ge=0, lt=1)
    INCLINATION: float = Field(ge=0, le=180)
    BSTAR: float = 0.0


class ScoreRequest(BaseModel):
    elements: list[OMM] = Field(min_length=1, max_length=MAX_BATCH)


@app.post("/score")
def score(body: ScoreRequest):
    rows, keys = [], []
    for e in body.elements:
        epoch = e.EPOCH if e.EPOCH.tzinfo else e.EPOCH.replace(tzinfo=timezone.utc)
        rows.append(elements.ElementSet(e.NORAD_CAT_ID or 0, e.OBJECT_NAME, epoch.timestamp(), e.MEAN_MOTION,
                                        e.ECCENTRICITY, e.INCLINATION, e.BSTAR, elements.launch_of(e.OBJECT_ID)))
        keys.append(str(e.NORAD_CAT_ID) if e.NORAD_CAT_ID else None)
    results = service.score(rows, time.time(), keys)
    return {"model_version": service.pin.version, "threshold": round(service.loaded.model.threshold, 4),
            "results": results, "flagged": sum(r["flagged"] for r in results)}
