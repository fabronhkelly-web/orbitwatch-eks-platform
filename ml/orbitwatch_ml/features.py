"""Orbital-element features. The training Job and the scorer both build their inputs here, so
what the model was trained on and what it is asked about can't drift apart in code.

Two kinds:
  inputs   the element set's own physical values (mean motion, eccentricity, inclination, B*,
           apogee and perigee altitude, epoch age). Monitored for drift (PSI), shown by the API.
  model    what the IsolationForest sees: how far the object is from the median of the objects
           it was launched with, and (when a previous element set exists) how much it changed.

Why the model doesn't use the inputs directly (measured on the 2026-12-20 `active` catalog,
16,949 objects, every fifth held out, 1% of the training sample flagged):
  - On the physical values alone, shifted copies were flagged no more often than untouched
    objects: recall 1.1% at a false-positive rate of 1.1%. A Starlink moved by 5 degrees of
    inclination is still a plausible orbit; other objects fly there.
  - With the launch-relative values added, recall was 5%: the physical values make it a
    detector of rare orbit types (Molniya, GTO), which use up the whole 1% on their own.
  - On the launch-relative values alone: recall 85.5% at 1.1% (max_samples 4096, model.py).
An object that leaves the inclination or altitude of its launch siblings is what a manoeuvre,
a decay or a bad element set looks like, and it is what "unusual for its regime" means here.

IsolationForest splits a feature at a random point between its minimum and maximum, so a
heavy-tailed feature would spend most splits on a few extreme objects. Those are compressed
with asinh(x / scale): linear near zero, logarithmic far from it, and the sign is kept.
"""

from __future__ import annotations

import math
from dataclasses import dataclass

import numpy as np

from .elements import ElementSet

MU_KM3_S2 = 398600.4418  # Earth's gravitational parameter
EARTH_RADIUS_KM = 6378.137
MIN_GAP_SECONDS = 3600  # a "previous" element set must be at least this much older
MIN_SIBLINGS = 2  # a launch of one object is its own reference: deviation 0


@dataclass(frozen=True)
class Feature:
    name: str
    unit: str
    scale: float | None  # None: used as is; otherwise asinh(value / scale)
    kind: str  # input, model or delta (model, needs a previous element set)
    description: str


FEATURES = [
    Feature("mean_motion", "rev/day", None, "input", "revolutions per day"),
    Feature("eccentricity", "", None, "input", "0 is circular"),
    Feature("inclination", "deg", None, "input", "angle to the equator"),
    Feature("bstar", "1/earth radii", 1e-5, "input", "drag term"),
    Feature("apogee_km", "km", 100.0, "input", "highest altitude"),
    Feature("perigee_km", "km", 100.0, "input", "lowest altitude"),
    Feature("epoch_age_days", "days", 1.0, "input", "age of the element set when it was fetched"),
    Feature("d_mean_motion_launch", "relative", 1e-2, "model", "mean motion vs. the median of its launch"),
    Feature("d_inclination_launch", "deg", 1.0, "model", "inclination vs. the median of its launch"),
    Feature("d_mean_motion", "rev/day", 1e-3, "delta", "change since the previous element set"),
    Feature("d_inclination", "deg", 1e-2, "delta", "change since the previous element set"),
    Feature("d_bstar", "1/earth radii", 1e-5, "delta", "change since the previous element set"),
]
BY_NAME = {f.name: f for f in FEATURES}
INPUTS = [f.name for f in FEATURES if f.kind == "input"]
MODEL = [f.name for f in FEATURES if f.kind == "model"]
DELTA = [f.name for f in FEATURES if f.kind == "delta"]


def altitudes_km(mean_motion: float, eccentricity: float) -> tuple[float, float]:
    """(apogee, perigee) altitude above the equatorial radius, from Kepler's third law."""
    n = mean_motion * 2 * math.pi / 86400  # rad/s
    a = (MU_KM3_S2 / n**2) ** (1 / 3)
    return a * (1 + eccentricity) - EARTH_RADIUS_KM, a * (1 - eccentricity) - EARTH_RADIUS_KM


class Launches:
    """Median mean motion and inclination per launch, from a population: the current catalog.
    A request is compared with the catalog, never with other requests."""

    def __init__(self, population: list[ElementSet]):
        groups: dict[str, list[ElementSet]] = {}
        for es in population:
            if es.launch:
                groups.setdefault(es.launch, []).append(es)
        self.stats = {k: (len(v), float(np.median([e.mean_motion for e in v])),
                          float(np.median([e.inclination for e in v]))) for k, v in groups.items()}

    def of(self, es: ElementSet) -> tuple[int, float, float]:
        """(objects in the launch, median mean motion, median inclination)."""
        count, med_n, med_i = self.stats.get(es.launch, (1, es.mean_motion, es.inclination))
        return (count, med_n, med_i) if count >= MIN_SIBLINGS else (count, es.mean_motion, es.inclination)


def raw_values(es: ElementSet, now: float, launches: Launches, previous: ElementSet | None = None) -> dict[str, float]:
    """Physical values, before any scaling."""
    apogee, perigee = altitudes_km(es.mean_motion, es.eccentricity)
    _, med_n, med_i = launches.of(es)
    values = {
        "mean_motion": es.mean_motion, "eccentricity": es.eccentricity, "inclination": es.inclination,
        "bstar": es.bstar, "apogee_km": apogee, "perigee_km": perigee,
        "epoch_age_days": max(0.0, (now - es.epoch) / 86400),
        "d_mean_motion_launch": (es.mean_motion - med_n) / med_n if med_n else 0.0,
        "d_inclination_launch": es.inclination - med_i,
        # Without a previous element set there is no observed change. A model only uses these
        # if most objects have one (choose_model_features)
        "d_mean_motion": 0.0, "d_inclination": 0.0, "d_bstar": 0.0,
    }
    if previous is not None:
        values |= {"d_mean_motion": es.mean_motion - previous.mean_motion,
                   "d_inclination": es.inclination - previous.inclination,
                   "d_bstar": es.bstar - previous.bstar}
    return values


def scale(name: str, value: float) -> float:
    s = BY_NAME[name].scale
    return value if s is None else math.asinh(value / s)


def matrix(rows: list[ElementSet], now: float, names: list[str], launches: Launches,
           previous: dict[int, ElementSet] | None = None) -> np.ndarray:
    previous = previous or {}
    out = np.empty((len(rows), len(names)), dtype=float)
    for i, es in enumerate(rows):
        raw = raw_values(es, now, launches, previous.get(es.norad_id))
        out[i] = [scale(n, raw[n]) for n in names]
    return out


def monitored(model_features: list[str]) -> list[str]:
    """Features whose drift the scorer reports: every input, and what the model sees."""
    return INPUTS + [n for n in model_features if n not in INPUTS]


def previous_sets(current: list[ElementSet], history: list[ElementSet]) -> dict[int, ElementSet]:
    """For each current object, its newest element set in the history that is at least
    MIN_GAP_SECONDS older. Objects without one are left out."""
    epoch_of = {es.norad_id: es.epoch for es in current}
    best: dict[int, ElementSet] = {}
    for es in history:
        cur = epoch_of.get(es.norad_id)
        if cur is None or es.epoch > cur - MIN_GAP_SECONDS:
            continue
        if es.norad_id not in best or es.epoch > best[es.norad_id].epoch:
            best[es.norad_id] = es
    return best


def latest(element_sets: list[ElementSet]) -> list[ElementSet]:
    """One element set per object: the newest epoch wins. Sorted by catalog number."""
    newest: dict[int, ElementSet] = {}
    for es in element_sets:
        if es.norad_id not in newest or es.epoch > newest[es.norad_id].epoch:
            newest[es.norad_id] = es
    return [newest[k] for k in sorted(newest)]


def choose_model_features(objects: int, with_history: int, min_share: float = 0.5) -> list[str]:
    """The change features only if most objects have a previous element set to learn what
    normal change looks like. With few, the trees would hardly split on them and a real change
    would look normal: worse than not claiming to use them. In the lab the bucket lives for one
    session, so only the 2-hourly `stations` copies give history, and they don't qualify."""
    return MODEL + DELTA if objects and with_history / objects >= min_share else list(MODEL)
