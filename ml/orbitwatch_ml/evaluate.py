"""Evaluation on synthetic manoeuvres. There are no labelled real manoeuvres in public data, so
known ones are made: held-out objects get their mean motion or inclination shifted, and the
model has to flag them.

  recall     share of the shifted copies that are flagged
  fpr        share of the untouched held-out objects that are flagged. Some of them are
             genuinely odd (decaying objects, bad element sets), so this is an upper bound
  precision  at an assumed 5% of objects being anomalous: p*R / (p*R + (1-p)*FPR). Measured
             on a real mix it would depend on how many copies we chose to inject

The split is by catalog number (every fifth object is held out), so it is the same objects
from one snapshot to the next, and a challenger and the champion are judged on the same ones.
"""

from __future__ import annotations

import numpy as np

from . import features as F
from .elements import ElementSet

HOLDOUT_EVERY = 5
PREVALENCE = 0.05
SEED = 7
# What counts as a manoeuvre worth flagging: a change that moves the orbit out of its regime.
# Station-keeping burns are far smaller than this and are out of scope (docs/model-card.md).
MEAN_MOTION_SHIFT = (0.03, 0.10)  # relative: 3% to 10% (LEO: about 60 to 200 km of altitude)
INCLINATION_SHIFT = (3.0, 15.0)  # degrees


def is_held_out(norad_id: int) -> bool:
    return norad_id % HOLDOUT_EVERY == 0


def split(rows: list[ElementSet]) -> tuple[list[ElementSet], list[ElementSet]]:
    train = [r for r in rows if not is_held_out(r.norad_id)]
    held = [r for r in rows if is_held_out(r.norad_id)]
    return train, held


def inject(rows: list[ElementSet], seed: int = SEED) -> tuple[list[ElementSet], list[str], np.ndarray]:
    """One shifted copy of every row: half in mean motion, half in inclination, either sign.
    Returns the copies, the kind of each shift and its size (relative or degrees)."""
    rng = np.random.default_rng(seed)
    out, kinds, sizes = [], [], []
    for i, es in enumerate(rows):
        sign = 1.0 if rng.random() < 0.5 else -1.0
        if i % 2 == 0:
            size = rng.uniform(*MEAN_MOTION_SHIFT)
            out.append(es.shifted(mean_motion=es.mean_motion * (1 + sign * size)))
            kinds.append("mean_motion")
        else:
            size = rng.uniform(*INCLINATION_SHIFT)
            inc = es.inclination + sign * size
            if not 0 <= inc <= 180:  # reflect instead of leaving the valid range
                inc = es.inclination - sign * size
            out.append(es.shifted(inclination=inc))
            kinds.append("inclination")
        sizes.append(size)
    return out, kinds, np.array(sizes)


def evaluate(model, held: list[ElementSet], now: float, launches: F.Launches,
             previous: dict[int, ElementSet] | None = None, seed: int = SEED,
             everything: list[ElementSet] | None = None) -> dict[str, float]:
    """launches comes from the clean catalog: a shifted copy is compared with the siblings it
    left, as the scorer compares a request with its catalog."""
    previous = previous or {}
    clean = F.matrix(held, now, model.features, launches, previous)
    shifted_rows, kinds, sizes = inject(held, seed)
    shifted = F.matrix(shifted_rows, now, model.features, launches, previous)
    clean_flags, shifted_flags = model.flags(clean), model.flags(shifted)
    kinds = np.array(kinds)

    def share(mask: np.ndarray) -> float:
        return float(shifted_flags[mask].mean()) if mask.any() else 0.0

    recall = float(shifted_flags.mean()) if len(held) else 0.0
    fpr = float(clean_flags.mean()) if len(held) else 0.0
    denom = PREVALENCE * recall + (1 - PREVALENCE) * fpr
    metrics = {
        "recall": recall,
        "fpr": fpr,
        "precision_at_5pct": PREVALENCE * recall / denom if denom else 0.0,
        "recall_mean_motion": share(kinds == "mean_motion"),
        "recall_inclination": share(kinds == "inclination"),
        "held_out_objects": float(len(held)),
        "injected_manoeuvres": float(len(shifted_rows)),
    }
    # Recall by size: the honest picture of what the model can and can't see
    for kind, (lo, hi) in (("mean_motion", MEAN_MOTION_SHIFT), ("inclination", INCLINATION_SHIFT)):
        mid = (lo + hi) / 2
        sel = kinds == kind
        small, large = sel & (sizes < mid), sel & (sizes >= mid)
        metrics[f"recall_{kind}_small"] = share(small)
        metrics[f"recall_{kind}_large"] = share(large)
    if everything is not None:  # what the scorer will see: the whole current catalog
        whole = F.matrix(everything, now, model.features, launches, previous)
        metrics["flagged_share"] = float(model.flags(whole).mean())
    return metrics
