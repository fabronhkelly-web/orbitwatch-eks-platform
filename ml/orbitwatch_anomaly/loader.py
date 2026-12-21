"""Get the pinned model from S3 and verify it before anything opens it (orbitwatch_ml.artifact).

  1. download manifest.json and manifest.sigstore.json only
  2. pin, signature and version checks on the manifest
  3. download the files the verified manifest lists, into an emptyDir
  4. digest of every file
  5. skops load with the trusted-type list (no pickle)
Any failure raises artifact.Refused with the reasons; nothing of the model is kept.
"""

from __future__ import annotations

import shutil
from dataclasses import dataclass
from pathlib import Path

from orbitwatch_ml import artifact
from orbitwatch_ml import features as F
from orbitwatch_ml import model as M

ARTIFACT_PREFIX = "mlflow"


@dataclass(frozen=True)
class Pin:
    """What Git says should serve (deploy/helm/orbitwatch-anomaly/values.yaml)."""
    bucket: str
    path: str  # <experiment>/<run>/artifacts/serving
    version: str
    manifest_sha256: str


@dataclass
class Loaded:
    model: M.AnomalyModel
    manifest: dict
    pin: Pin


def _get(s3, bucket: str, key: str) -> bytes | None:
    try:
        return s3.get_object(Bucket=bucket, Key=key)["Body"].read()
    except Exception as err:  # noqa: BLE001 - boto3 raises ClientError; the code says what it was
        code = getattr(err, "response", {}).get("Error", {}).get("Code", "")
        if code in ("NoSuchKey", "404"):
            return None
        raise


def load(s3, pin: Pin, verifier: artifact.SignatureVerifier, workdir: Path) -> Loaded:
    base = f"{ARTIFACT_PREFIX}/{pin.path.strip('/')}"
    try:
        manifest = _get(s3, pin.bucket, f"{base}/{artifact.MANIFEST}")
        bundle = _get(s3, pin.bucket, f"{base}/{artifact.BUNDLE}")
    except Exception as err:  # noqa: BLE001
        raise artifact.Refused([("download", f"{type(err).__name__}: {err}"[:200])]) from None
    if manifest is None:
        raise artifact.Refused([("download", f"s3://<bucket>/{base}/{artifact.MANIFEST} does not exist")])
    doc = artifact.verify_manifest(manifest, bundle, pin.manifest_sha256, pin.version, verifier)

    if workdir.exists():
        shutil.rmtree(workdir)
    workdir.mkdir(parents=True)
    try:
        for name in doc["files"]:  # names checked against artifact.SAFE_NAME: no paths
            data = _get(s3, pin.bucket, f"{base}/{name}")
            if data is not None:
                (workdir / name).write_bytes(data)
        artifact.verify_files(workdir, doc)
        try:
            model = M.load(workdir)
        except M.UntrustedModel as err:
            raise artifact.Refused([("untrusted", str(err)[:200])]) from None
        unknown = [n for n in model.features if n not in F.BY_NAME]
        if unknown:
            raise artifact.Refused([("manifest", f"model wants features this scorer can't build: {unknown}")])
        return Loaded(model, doc, pin)
    except BaseException:
        shutil.rmtree(workdir, ignore_errors=True)
        raise
