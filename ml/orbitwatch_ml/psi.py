"""Population Stability Index: how far a feature's distribution has moved from the training
sample. Bins are the training sample's deciles, so each holds about 10% of it.

  PSI < 0.1   no real change
  0.1 - 0.25  moderate change, worth a look
  > 0.25      significant: the model is being asked about data unlike what it learned
"""

from __future__ import annotations

import numpy as np

BINS = 10
EPSILON = 1e-4  # an empty bin would make the log infinite


def edges(values: np.ndarray, bins: int = BINS) -> list[float]:
    """Inner bin edges from the quantiles. Repeated values (eccentricity 0, B* 0) give
    repeated quantiles, which collapse into one edge."""
    qs = np.quantile(values, np.linspace(0, 1, bins + 1)[1:-1])
    return sorted({float(q) for q in qs})


def proportions(values: np.ndarray, inner_edges: list[float]) -> np.ndarray:
    counts = np.bincount(np.searchsorted(inner_edges, values, side="right"), minlength=len(inner_edges) + 1)
    return counts / max(1, len(values))


def psi(expected: np.ndarray, actual: np.ndarray) -> float:
    e = np.clip(np.asarray(expected, dtype=float), EPSILON, None)
    a = np.clip(np.asarray(actual, dtype=float), EPSILON, None)
    return float(np.sum((a - e) * np.log(a / e)))


def reference(X: np.ndarray, names: list[str]) -> dict[str, dict]:
    """What the scorer compares its inputs with: per feature, the edges and the training shares."""
    out = {}
    for j, name in enumerate(names):
        e = edges(X[:, j])
        out[name] = {"edges": e, "expected": [round(float(p), 6) for p in proportions(X[:, j], e)]}
    return out


def by_feature(ref: dict[str, dict], X: np.ndarray, names: list[str]) -> dict[str, float]:
    return {name: psi(ref[name]["expected"], proportions(X[:, j], ref[name]["edges"]))
            for j, name in enumerate(names) if name in ref}
