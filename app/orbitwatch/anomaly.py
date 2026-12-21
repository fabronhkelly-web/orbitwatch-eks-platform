"""The anomaly field of a position: asks the scorer (orbitwatch-anomaly), never fails because of it.

  timeout   150 ms in total. The API's own latency SLO is 300 ms, and a position takes ~10 ms
  cache     60 s per satellite: an element set changes every few hours, the score with it
  breaker   after a failure, no call for 30 s, so a scorer that is down costs nothing per
            request instead of 150 ms each
Every outcome is counted in orbitwatch_anomaly_lookups_total{result}. Whatever happens, the
caller gets a dict: {"status": "ok", ...the score...} or {"status": "unavailable"} and the
position is served as before.
"""

from __future__ import annotations

import logging
import os
import threading
import time

import httpx
from prometheus_client import Counter

LOG = logging.getLogger("orbitwatch.anomaly")
LOOKUPS = Counter("orbitwatch_anomaly_lookups_total", "Anomaly lookups by the API", ["result"])
for _r in ("ok", "cached", "not-in-catalog", "error", "skipped", "disabled"):
    LOOKUPS.labels(_r)

TIMEOUT = httpx.Timeout(0.15)
CACHE_SECONDS = 60.0
BREAKER_SECONDS = 30.0
FIELDS = ("score", "flagged", "threshold", "model_version")


class Client:
    def __init__(self, base_url: str | None = None, transport: httpx.BaseTransport | None = None):
        self.base_url = (base_url if base_url is not None else os.environ.get("ANOMALY_URL", "")).rstrip("/")
        self._http = httpx.Client(timeout=TIMEOUT, transport=transport) if self.base_url else None
        self._cache: dict[int, tuple[float, dict]] = {}
        self._open_until = 0.0
        self._lock = threading.Lock()

    def lookup(self, norad_id: int) -> dict:
        if self._http is None:
            LOOKUPS.labels("disabled").inc()
            return {"status": "unavailable"}
        now = time.monotonic()
        with self._lock:
            hit = self._cache.get(norad_id)
            if hit and now - hit[0] < CACHE_SECONDS:
                LOOKUPS.labels("cached").inc()
                return hit[1]
            if now < self._open_until:
                LOOKUPS.labels("skipped").inc()
                return {"status": "unavailable"}
        try:
            resp = self._http.get(f"{self.base_url}/satellites/{norad_id}/anomaly")
            if resp.status_code == 404:
                result, label = {"status": "not-in-catalog"}, "not-in-catalog"
            else:
                resp.raise_for_status()
                body = resp.json()
                result, label = {"status": "ok", **{k: body[k] for k in FIELDS}}, "ok"
        except Exception as err:  # noqa: BLE001 - any failure: no anomaly field, never an error
            with self._lock:
                self._open_until = time.monotonic() + BREAKER_SECONDS
            LOOKUPS.labels("error").inc()
            LOG.warning("anomaly scorer unavailable", extra={"fields": {
                "error": f"{type(err).__name__}: {err}"[:200], "retry_in_seconds": BREAKER_SECONDS}})
            return {"status": "unavailable"}
        with self._lock:
            self._cache[norad_id] = (time.monotonic(), result)
        LOOKUPS.labels(label).inc()
        return result
