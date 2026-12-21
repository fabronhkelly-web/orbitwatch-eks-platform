"""Train, evaluate, gate and register a model version: python -m orbitwatch_ml.train

Runs as a Kubernetes Job on a Spot node (CronJob orbitwatch-ml-train). Every run becomes a
registered version in MLflow, passed or not, so a refusal is on record with its reasons. The
Job never promotes: the champion alias and the version that serves are set by the release
(scripts/p6.sh promote, then .github/workflows/model-release.yml), and Git is the record.

Environment
  MLFLOW_TRACKING_URI   http://mlflow:5000
  ML_BUCKET             the bucket with data/ (read only for this Job)
  TRAIN_CORRUPT         shuffle-columns: deliberately broken, for scripts/p6.sh bad-model
  IMAGE_TAG             the commit the image was built from, recorded with the run
"""

from __future__ import annotations

import json
import logging
import os
import sys
import tempfile
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

import numpy as np

from . import EXPERIMENT, MODEL_NAME, artifact, gate, logs, model_card
from . import data as D
from . import evaluate as E
from . import features as F
from . import model as M

LOG = logging.getLogger("orbitwatch_ml.train")
CHAMPION = "champion"
CORRUPTIONS = ("shuffle-columns",)


@dataclass
class Result:
    model: M.AnomalyModel
    metrics: dict[str, float]
    params: dict[str, str]
    held: list
    launches: F.Launches


def fit(ds: D.Dataset, corrupt: str | None = None, seed: int = M.SEED) -> Result:
    rows, now = ds.current, ds.taken_at
    launches = F.Launches(rows)
    train_rows, held = E.split(rows)
    names = F.choose_model_features(len(rows), len(ds.previous))
    X = F.matrix(train_rows, now, names, launches, ds.previous)
    if corrupt == "shuffle-columns":
        # The bug this stands for: a loader that returns the columns in another order than
        # the feature list says. Training sees column j+1 where the scorer will send column j
        X = np.roll(X, 1, axis=1)
    elif corrupt:
        raise ValueError(f"unknown corruption {corrupt!r}, expected one of {CORRUPTIONS}")
    watched = F.monitored(names)
    model = M.train(X, names, seed=seed, monitored=(F.matrix(train_rows, now, watched, launches, ds.previous), watched))
    metrics = E.evaluate(model, held, now, launches, ds.previous, everything=rows)
    params = {
        "features": ",".join(names), "n_estimators": str(M.N_ESTIMATORS), "max_samples": str(M.MAX_SAMPLES),
        "seed": str(seed), "flag_share": str(M.FLAG_SHARE), "holdout_every": str(E.HOLDOUT_EVERY),
        "injection_seed": str(E.SEED), "mean_motion_shift": "%g-%g" % E.MEAN_MOTION_SHIFT,
        "inclination_shift_deg": "%g-%g" % E.INCLINATION_SHIFT, "objects": str(len(rows)),
        "train_objects": str(len(train_rows)), "objects_with_history": str(len(ds.previous)),
        "data_taken_at": datetime.fromtimestamp(now, timezone.utc).isoformat(timespec="seconds"),
        "data_snapshots": ",".join(s.key for s in ds.snapshots), "corruption": corrupt or "none",
    }
    return Result(model, metrics, params, held, launches)


def evaluate_champion(client, ds: D.Dataset, result: Result) -> tuple[dict | None, str | None]:
    """(metrics on the same held-out objects and manoeuvres, its version), or (None, None) if
    there is no champion yet. Raises if there is one but it can't be evaluated: then the gate
    can't say "no worse than the champion", and must not pass."""
    try:
        mv = client.get_model_version_by_alias(MODEL_NAME, CHAMPION)
    except Exception as err:  # noqa: BLE001 - MLflow raises a generic error for a missing alias
        if "not found" in str(err).lower() or "RESOURCE_DOES_NOT_EXIST" in str(err):
            return None, None
        raise
    with tempfile.TemporaryDirectory() as tmp:
        local = Path(client.download_artifacts(mv.run_id, "serving", tmp))
        # Its digests, not its signature: this model is only evaluated here, never served
        doc = artifact.verify_manifest((local / artifact.MANIFEST).read_bytes(), None, mv.tags["manifest_sha256"],
                                       str(mv.version), None)
        artifact.verify_files(local, doc)
        champ = M.load(local)
    return E.evaluate(champ, result.held, ds.taken_at, result.launches, ds.previous), str(mv.version)


def serving_path(artifact_uri: str) -> str:
    """mlflow-artifacts:/1/<run>/artifacts -> 1/<run>/artifacts/serving, the key under mlflow/
    in the bucket (the server's --artifacts-destination)."""
    return artifact_uri.split("mlflow-artifacts:", 1)[-1].lstrip("/") + "/serving"


def main() -> int:
    logs.setup()
    os.environ.setdefault("MLFLOW_DISABLE_AGENT_HINT", "1")
    import mlflow
    from mlflow import MlflowClient

    corrupt = os.environ.get("TRAIN_CORRUPT") or None
    ds = D.load(D.Store(os.environ["ML_BUCKET"]))
    mlflow.set_experiment(EXPERIMENT)
    client = MlflowClient()
    try:
        client.get_registered_model(MODEL_NAME)
    except Exception:  # noqa: BLE001 - first run
        client.create_registered_model(MODEL_NAME, description="Orbit-anomaly IsolationForest (docs/model-card.md)")

    name = f"train-{datetime.now(timezone.utc):%Y%m%dT%H%M%SZ}" + (f"-{corrupt}" if corrupt else "")
    with mlflow.start_run(run_name=name) as run:
        result = fit(ds, corrupt)
        mlflow.log_params(result.params | {"image_tag": os.environ.get("IMAGE_TAG", "dev")})
        mlflow.log_metrics(result.metrics)
        champion = champion_version = champion_error = None
        try:
            champion, champion_version = evaluate_champion(client, ds, result)
        except Exception as err:  # noqa: BLE001 - refuse rather than compare with nothing
            champion_error = f"{type(err).__name__}: {err}"
            LOG.error("the champion could not be evaluated", extra={"fields": {"error": champion_error[:300]}})
        if champion:
            mlflow.log_metrics({f"champion_{k}": v for k, v in champion.items()})
        decision = gate.decide(result.metrics, champion, champion_error=champion_error)
        decision["champion_version"] = champion_version
        mlflow.set_tags({"gate": "passed" if decision["passed"] else "refused", "corruption": corrupt or "none"})
        mlflow.log_dict(decision, "gate.json")

        mv = client.create_model_version(MODEL_NAME, f"{run.info.artifact_uri}/serving", run.info.run_id,
                                         tags={"gate": "passed" if decision["passed"] else "refused"})
        version = str(mv.version)  # an int in MLflow 3; a string in Git and in the manifest
        path = serving_path(run.info.artifact_uri)
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            files = M.save(result.model, out, {"data_taken_at": result.params["data_taken_at"],
                                               "model_version": version})
            meta = {"model_version": version, "run_id": run.info.run_id, "serving_path": path,
                    "created_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                    "image_tag": os.environ.get("IMAGE_TAG", "dev"), "gate": decision,
                    "metrics": {k: round(v, 4) for k, v in result.metrics.items()}, "params": result.params}
            card = out / "model_card.md"
            card.write_text(model_card.render(meta, champion), newline="\n")
            manifest = artifact.write_manifest(out, [*files, card], meta)
            mlflow.log_artifacts(tmp, "serving")
            digest = artifact.sha256_file(manifest)
        for key, value in {"manifest_sha256": digest, "serving_path": path, "recall": f"{result.metrics['recall']:.4f}",
                           "fpr": f"{result.metrics['fpr']:.4f}"}.items():
            client.set_model_version_tag(MODEL_NAME, version, key, value)

    LOG.info("training finished", extra={"fields": {
        "result": "passed" if decision["passed"] else "refused", "model_version": version,
        "run_id": run.info.run_id, "manifest_sha256": digest, "serving_path": path,
        "reasons": decision["reasons"], **{k: round(v, 4) for k, v in result.metrics.items()}}})
    print("\n" + gate.summary(decision), flush=True)
    print(f"\nModel version {version}: manifest SHA-256 {digest}\n  serving path mlflow/{path}", flush=True)
    print(json.dumps({"model_version": version, "gate": decision["passed"], "manifest_sha256": digest,
                      "serving_path": path}), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
