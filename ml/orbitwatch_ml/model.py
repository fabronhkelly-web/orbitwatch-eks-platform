"""The model: an IsolationForest and the threshold that turns its score into a flag.

Saved with skops, not pickle. Loading a pickle runs whatever code the file names, so a
tampered model file is remote code execution in the scorer. skops only rebuilds the types it
is told to trust; TRUSTED_TYPES is the complete list this model needs, and anything else in
the file is refused before a single object is created. That is the second line of defence:
the first is that the scorer verifies the signed manifest before it opens the file at all
(artifact.py).
"""

from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
import skops.io as sio
from sklearn.ensemble import IsolationForest

from . import psi

N_ESTIMATORS = 300
# The paper's default is 256. Here the normal shape is thin (most launch siblings within a
# fraction of a degree), and a 256-object sample leaves too few points near it: recall on the
# 2026-12-20 catalog was 44% +- 10 points over three seeds at 256, 85.5% +- 0.9 at 4096
MAX_SAMPLES = 4096
SEED = 42
FLAG_SHARE = 0.01  # the threshold flags this share of the training sample

MODEL_FILE = "model.skops"
REFERENCE_FILE = "reference.json"
# skops.io.get_untrusted_types() of a saved IsolationForest (scikit-learn 1.10, skops 0.16):
# everything else in it is a type skops trusts by default (numpy arrays, built-in types)
TRUSTED_TYPES = ["sklearn.tree._tree.Tree"]


class UntrustedModel(Exception):
    """The model file asks for types outside TRUSTED_TYPES."""


@dataclass
class AnomalyModel:
    forest: IsolationForest
    features: list[str]
    threshold: float
    reference: dict = field(default_factory=dict)  # psi.reference(), plus training facts

    def scores(self, X: np.ndarray) -> np.ndarray:
        """0 to 1, higher is more unusual (the paper's s(x, n); scikit-learn returns -s)."""
        return -self.forest.score_samples(X)

    def flags(self, X: np.ndarray) -> np.ndarray:
        return self.scores(X) >= self.threshold


def train(X: np.ndarray, features: list[str], seed: int = SEED, flag_share: float = FLAG_SHARE,
          monitored: tuple[np.ndarray, list[str]] | None = None) -> AnomalyModel:
    """X holds the model features. monitored = (matrix, names) of every feature the scorer
    reports drift for; its training distribution is saved for the PSI comparison."""
    forest = IsolationForest(n_estimators=N_ESTIMATORS, max_samples=min(MAX_SAMPLES, len(X)), random_state=seed)
    forest.fit(X)
    train_scores = -forest.score_samples(X)
    threshold = float(np.quantile(train_scores, 1 - flag_share))
    ref_X, ref_names = monitored if monitored is not None else (X, list(features))
    return AnomalyModel(forest, list(features), threshold, {
        "psi": psi.reference(ref_X, ref_names), "flag_share": flag_share,
        "score_quantiles": {q: float(np.quantile(train_scores, float(q))) for q in ("0.5", "0.9", "0.99")}})


def save(model: AnomalyModel, directory: Path, extra: dict | None = None) -> list[Path]:
    directory.mkdir(parents=True, exist_ok=True)
    sio.dump(model.forest, directory / MODEL_FILE)
    ref = {"features": model.features, "threshold": model.threshold, **model.reference, **(extra or {})}
    (directory / REFERENCE_FILE).write_text(json.dumps(ref, indent=1, sort_keys=True) + "\n", newline="\n")
    return [directory / MODEL_FILE, directory / REFERENCE_FILE]


def load(directory: Path) -> AnomalyModel:
    """Only call this on a directory whose manifest has been verified (artifact.verify)."""
    path = directory / MODEL_FILE
    untrusted = set(sio.get_untrusted_types(file=path)) - set(TRUSTED_TYPES)
    if untrusted:
        raise UntrustedModel(f"model file asks for untrusted types: {sorted(untrusted)[:5]}")
    forest = sio.load(path, trusted=TRUSTED_TYPES)
    if not isinstance(forest, IsolationForest):
        raise UntrustedModel(f"model file holds a {type(forest).__name__}, not an IsolationForest")
    ref = json.loads((directory / REFERENCE_FILE).read_text())
    return AnomalyModel(forest, ref["features"], float(ref["threshold"]), ref)
