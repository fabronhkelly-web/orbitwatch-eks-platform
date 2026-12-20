"""Satellite catalog: loads two-line element sets (TLEs) and computes positions.

TLEs come from CelesTrak (public data, no API key). If the download fails, the
catalog keeps the last good copy, or falls back to the bundled sample file, so
a CelesTrak outage degrades the service instead of taking it down.
"""

from __future__ import annotations

import logging
import os
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from itertools import combinations
from pathlib import Path

import httpx
import numpy as np
from skyfield.api import EarthSatellite, load, wgs84

LOG = logging.getLogger("orbitwatch.catalog")

DEFAULT_TLE_URL = "https://celestrak.org/NORAD/elements/gp.php?GROUP=stations&FORMAT=tle"
SAMPLE_FILE = Path(__file__).resolve().parent.parent / "data" / "sample.tle"


def parse_tle_text(text: str, ts) -> dict[int, EarthSatellite]:
    """Parse 3-line TLE text (name, line 1, line 2) into satellites keyed by NORAD ID."""
    lines = [ln.rstrip() for ln in text.splitlines() if ln.strip() and not ln.startswith("#")]
    sats: dict[int, EarthSatellite] = {}
    i = 0
    while i + 2 < len(lines):
        name, l1, l2 = lines[i], lines[i + 1], lines[i + 2]
        if l1.startswith("1 ") and l2.startswith("2 "):
            sat = EarthSatellite(l1, l2, name.strip(), ts)
            sats[int(sat.model.satnum)] = sat
            i += 3
        else:
            i += 1  # skip a malformed line and resync
    return sats


@dataclass
class Position:
    norad_id: int
    name: str
    time_utc: str
    latitude_deg: float
    longitude_deg: float
    altitude_km: float


class Catalog:
    def __init__(self, url: str | None = None, refresh_seconds: int | None = None):
        self.url = url if url is not None else os.environ.get("TLE_URL", DEFAULT_TLE_URL)
        self.refresh_seconds = refresh_seconds or int(os.environ.get("TLE_REFRESH_SECONDS", "3600"))
        self.ts = load.timescale(builtin=True)
        self._lock = threading.Lock()
        self._sats: dict[int, EarthSatellite] = {}
        self.source = "none"
        self.last_refresh = 0.0
        self.last_attempt = 0.0  # also counts failed downloads

    # --- loading -------------------------------------------------------------
    def load_sample(self) -> None:
        self._swap(parse_tle_text(SAMPLE_FILE.read_text(), self.ts), "sample")

    def refresh(self) -> bool:
        """Download fresh TLEs. Returns True on success. Never raises."""
        if not self.url:
            if not self._sats:
                self.load_sample()
            return False
        self.last_attempt = time.time()
        try:
            resp = httpx.get(self.url, timeout=15.0, follow_redirects=True)
            resp.raise_for_status()
            sats = parse_tle_text(resp.text, self.ts)
            if not sats:
                raise ValueError("no TLEs in response")
            self._swap(sats, "celestrak")
            return True
        except Exception as err:  # noqa: BLE001 - degrade, don't crash
            LOG.warning("TLE refresh failed (%s); keeping %s data", err, self.source)
            if not self._sats:
                self.load_sample()
            return False

    def start_background_refresh(self) -> None:
        def loop():
            while True:
                time.sleep(self.refresh_seconds)
                self.refresh()

        threading.Thread(target=loop, daemon=True, name="tle-refresh").start()

    def _swap(self, sats: dict[int, EarthSatellite], source: str) -> None:
        with self._lock:
            self._sats = sats
            self.source = source
            self.last_refresh = time.time()
        LOG.info("catalog loaded: %d satellites from %s", len(sats), source)

    # --- queries -------------------------------------------------------------
    @property
    def size(self) -> int:
        return len(self._sats)

    def list(self) -> list[dict]:
        with self._lock:
            return [{"norad_id": k, "name": s.name} for k, s in sorted(self._sats.items())]

    def get(self, norad_id: int) -> EarthSatellite | None:
        with self._lock:
            return self._sats.get(norad_id)

    def position(self, norad_id: int, when: datetime | None = None) -> Position | None:
        sat = self.get(norad_id)
        if sat is None:
            return None
        when = when or datetime.now(timezone.utc)
        t = self.ts.from_datetime(when)
        geo = sat.at(t)
        point = wgs84.subpoint_of(geo)
        height = wgs84.height_of(geo)
        return Position(
            norad_id=norad_id,
            name=sat.name,
            time_utc=when.isoformat(),
            latitude_deg=round(point.latitude.degrees, 4),
            longitude_deg=round(point.longitude.degrees, 4),
            altitude_km=round(height.km, 2),
        )

    def conjunctions(self, threshold_km: float, hours: float, step_seconds: int,
                     start: datetime | None = None, max_satellites: int = 200) -> list[dict]:
        """Closest approach of every pair over a time window, keeping pairs under the threshold.

        Positions for all satellites are computed once per time step (vectorized),
        then compared pairwise. max_satellites caps the O(n^2) work.
        """
        start = start or datetime.now(timezone.utc)
        steps = max(1, int(hours * 3600 // step_seconds) + 1)
        times = [start + timedelta(seconds=i * step_seconds) for i in range(steps)]
        t = self.ts.from_datetimes(times)
        with self._lock:
            items = sorted(self._sats.items())[:max_satellites]
        pos = {nid: sat.at(t).position.km for nid, sat in items}  # shape (3, steps)
        names = dict((nid, sat.name) for nid, sat in items)
        found = []
        for a, b in combinations(pos, 2):
            dist = np.linalg.norm(pos[a] - pos[b], axis=0)
            idx = int(np.argmin(dist))
            if dist[idx] <= threshold_km:
                found.append({
                    "satellite_a": {"norad_id": a, "name": names[a]},
                    "satellite_b": {"norad_id": b, "name": names[b]},
                    "min_distance_km": round(float(dist[idx]), 2),
                    "time_of_closest_approach_utc": times[idx].isoformat(),
                })
        return sorted(found, key=lambda c: c["min_distance_km"])
