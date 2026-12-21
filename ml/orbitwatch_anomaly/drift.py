"""Input drift: the scorer's recent inputs compared with the training sample, per feature (PSI).

The window holds the last 15 minutes of distinct objects: an object asked about a hundred
times (the API asks about the ISS on every position request) counts once, with its latest
values. Requests without a catalog number count one each.
"""

from __future__ import annotations

import threading
import time
from collections import OrderedDict

import numpy as np

from orbitwatch_ml import psi

HORIZON_SECONDS = 900
MAX_OBJECTS = 5000


class Window:
    def __init__(self, names: list[str], reference: dict, horizon: float = HORIZON_SECONDS, cap: int = MAX_OBJECTS):
        self.names, self.reference, self.horizon, self.cap = names, reference, horizon, cap
        self._rows: OrderedDict[str, tuple[float, list[float]]] = OrderedDict()
        self._lock = threading.Lock()
        self._anonymous = 0

    def add(self, key: str | None, values: list[float], now: float | None = None) -> None:
        now = time.time() if now is None else now
        with self._lock:
            if key is None:
                self._anonymous += 1
                key = f"_{self._anonymous}"
            self._rows.pop(key, None)
            self._rows[key] = (now, values)
            while len(self._rows) > self.cap:
                self._rows.popitem(last=False)

    def _prune(self, now: float) -> None:
        while self._rows and next(iter(self._rows.values()))[0] < now - self.horizon:
            self._rows.popitem(last=False)

    def size(self, now: float | None = None) -> int:
        with self._lock:
            self._prune(time.time() if now is None else now)
            return len(self._rows)

    def psi(self, now: float | None = None) -> dict[str, float]:
        with self._lock:
            self._prune(time.time() if now is None else now)
            if not self._rows:
                return {}
            X = np.array([v for _, v in self._rows.values()], dtype=float)
        return psi.by_feature(self.reference, X, self.names)
