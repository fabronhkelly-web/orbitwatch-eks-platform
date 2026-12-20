"""Satellite catalog: loads two-line element sets (TLEs) and computes positions.

TLEs come from a file (TLE_FILE), a ConfigMap that one CronJob keeps up to date
(refresh.py). The API itself never contacts CelesTrak. If the file is missing or
broken, the catalog keeps the last good copy, or falls back to the bundled sample,
so a CelesTrak outage only makes the data older.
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

import numpy as np
from skyfield.api import EarthSatellite, load, wgs84

from . import tle

LOG = logging.getLogger("orbitwatch.catalog")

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
    def __init__(self, path: str | None = None, reload_seconds: int | None = None):
        self.path = path if path is not None else os.environ.get("TLE_FILE", "")
        self.reload_seconds = reload_seconds or int(os.environ.get("TLE_RELOAD_SECONDS", "30"))
        self.ts = load.timescale(builtin=True)
        self._lock = threading.Lock()
        self._sats: dict[int, EarthSatellite] = {}
        self._text = ""  # what is loaded now, to notice a change
        self.source = "none"
        self.refreshed_at: float | None = None  # when CelesTrak last confirmed this data

    # --- loading -------------------------------------------------------------
    def load_sample(self) -> None:
        self._swap(parse_tle_text(SAMPLE_FILE.read_text(), self.ts), "sample", None)

    def reload(self) -> bool:
        """Read the cache file again. Returns True if it holds valid data. Never raises."""
        try:
            if not self.path:
                raise FileNotFoundError("TLE_FILE is not set")
            text = Path(self.path).read_text()
            if text != self._text:
                tle.validate(text)
                self._swap(parse_tle_text(text, self.ts), "celestrak-cache", tle.refreshed_at(text))
                self._text = text
            return True
        except Exception as err:  # noqa: BLE001 - degrade, don't crash
            if not self._sats:
                self.load_sample()
                LOG.warning("no usable TLE cache (%s); serving the bundled sample", err)
            elif not isinstance(err, FileNotFoundError):
                LOG.warning("TLE cache not usable (%s); keeping %s data", err, self.source)
            return False

    def start_background_reload(self) -> None:
        def loop():
            while True:
                time.sleep(self.reload_seconds)
                self.reload()

        threading.Thread(target=loop, daemon=True, name="tle-reload").start()

    @property
    def age_seconds(self) -> float | None:
        """Seconds since CelesTrak last confirmed the data. None for the sample."""
        return None if self.refreshed_at is None else max(0.0, time.time() - self.refreshed_at)

    def _swap(self, sats: dict[int, EarthSatellite], source: str, refreshed_at: float | None) -> None:
        with self._lock:
            self._sats = sats
            self.source = source
            self.refreshed_at = refreshed_at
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
