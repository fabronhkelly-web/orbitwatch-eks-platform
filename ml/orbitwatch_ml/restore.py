"""Rebuild the MLflow registry from S3: python -m orbitwatch_ml.restore

MLflow keeps runs and the registry in SQLite on an emptyDir (the lab has no database), so a
restarted MLflow pod starts empty. Every artifact is still in S3, and every version's
manifest.json holds what the registry held: version, run, metrics, parameters and the gate
decision. This reads them all, oldest version first, and registers them again with their
own artifacts. Then it sets the champion alias to the version Git pins.

MLflow only registers a version from the artifacts of the run it names, so each version's files
are copied, byte for byte, into a new run (restored-v<N>): same digests, same signed manifest.
What is lost: the original run IDs, and runs that crashed before writing a manifest. Serving
never depends on any of it: the scorer reads the artifact Git pins, at its original path in S3,
and verifies it itself.

Environment: MLFLOW_TRACKING_URI, ML_BUCKET, CHAMPION_VERSION (from Git, may be empty).
Runs as a Job with the MLflow server's ServiceAccount (it may list mlflow/ in the bucket).
"""

from __future__ import annotations

import json
import logging
import os
import sys
import tempfile
from pathlib import Path

from . import EXPERIMENT, MODEL_NAME, logs

LOG = logging.getLogger("orbitwatch_ml.restore")
PREFIX = "mlflow/"


def manifests(s3, bucket: str) -> list[dict]:
    out, token = [], None
    while True:
        args = {"Bucket": bucket, "Prefix": PREFIX}
        if token:
            args["ContinuationToken"] = token
        page = s3.list_objects_v2(**args)
        for obj in page.get("Contents", []):
            if obj["Key"].endswith("/artifacts/serving/manifest.json"):
                doc = json.loads(s3.get_object(Bucket=bucket, Key=obj["Key"])["Body"].read())
                doc["_key"] = obj["Key"]
                out.append(doc)
        if not page.get("IsTruncated"):
            return sorted(out, key=lambda d: int(d["model_version"]))
        token = page["NextContinuationToken"]


def restore(client, docs: list[dict], champion: str | None, sha256, fetch) -> list[str]:
    """Register what is missing. sha256(doc): the digest of the manifest file as stored.
    fetch(doc, directory): copy that version's serving files into directory."""
    import mlflow

    try:
        client.get_registered_model(MODEL_NAME)
    except Exception:  # noqa: BLE001 - the empty registry after a restart
        client.create_registered_model(MODEL_NAME, description="Orbit-anomaly IsolationForest (docs/model-card.md)")
    existing = {str(mv.version) for mv in client.search_model_versions(f"name='{MODEL_NAME}'")}
    mlflow.set_experiment(EXPERIMENT)
    done, number = [], {v: v for v in existing}  # original version -> version in this registry
    for doc in docs:
        version = str(doc["model_version"])
        # Already there, or a second manifest of the same version: a restored run's copy
        if version in number:
            continue
        passed = doc["gate"]["passed"]
        with mlflow.start_run(run_name=f"restored-v{version}") as run:
            mlflow.log_params(doc["params"])
            mlflow.log_metrics(doc["metrics"])
            mlflow.set_tags({"gate": "passed" if passed else "refused", "restored_from_run": doc["run_id"]})
            mlflow.log_dict(doc["gate"], "gate.json")
            with tempfile.TemporaryDirectory() as tmp:
                fetch(doc, Path(tmp))
                mlflow.log_artifacts(tmp, "serving")
        mv = client.create_model_version(MODEL_NAME, f"{run.info.artifact_uri}/serving", run.info.run_id,
                                         tags={"gate": "passed" if passed else "refused"})
        new = str(mv.version)
        if new != version:
            LOG.warning("restored under another number", extra={"fields": {"was": version, "now": new}})
        # serving_path stays the original: it is what Git pins and what the scorer reads
        for key, value in {"manifest_sha256": sha256(doc), "serving_path": doc["serving_path"],
                           "recall": f"{doc['metrics']['recall']:.4f}", "fpr": f"{doc['metrics']['fpr']:.4f}",
                           "restored_from_run": doc["run_id"]}.items():
            client.set_model_version_tag(MODEL_NAME, new, key, value)
        done.append(new)
        number[version] = new
    if champion:
        # The model Git pins, under whatever number it has now: never another model by accident
        if str(champion) not in number:
            raise RuntimeError(f"Git pins version {champion}, which has no manifest in S3")
        client.set_registered_model_alias(MODEL_NAME, "champion", number[str(champion)])
    return done


def main() -> int:
    logs.setup()
    os.environ.setdefault("MLFLOW_DISABLE_AGENT_HINT", "1")
    import hashlib

    import boto3
    from mlflow import MlflowClient

    bucket, s3 = os.environ["ML_BUCKET"], boto3.client("s3")
    docs = manifests(s3, bucket)

    def sha256(doc):
        return hashlib.sha256(s3.get_object(Bucket=bucket, Key=doc["_key"])["Body"].read()).hexdigest()

    def fetch(doc, directory):
        base = doc["_key"].rsplit("/", 1)[0]
        for name in [*doc["files"], "manifest.json", "manifest.sigstore.json"]:
            try:
                body = s3.get_object(Bucket=bucket, Key=f"{base}/{name}")["Body"].read()
            except s3.exceptions.NoSuchKey:
                continue  # a version that was never released has no signature
            (directory / name).write_bytes(body)

    champion = os.environ.get("CHAMPION_VERSION") or None
    done = restore(MlflowClient(), docs, champion, sha256, fetch)
    LOG.info("registry restored", extra={"fields": {"manifests": len(docs), "registered": done, "champion": champion}})
    print(f"{len(docs)} manifests in S3, {len(done)} versions registered again, champion alias -> {champion or 'none'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
