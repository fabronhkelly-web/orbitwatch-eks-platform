"""A model release, as .github/workflows/model-release.yml runs it.

A release is requested by committing deploy/model-release/request.json (scripts/p6.sh promote):
which version, where its files are, and the SHA-256 of its manifest. A commit, not
workflow_dispatch inputs, so who asked for which model, and whether the gate was overridden, is
in Git next to everything else that was released. The workflow then:

  fetch-check  downloads the manifest and its files from S3 and checks them: the manifest hash
               is the requested one, it names the requested version and path, every file has its
               listed digest, and the training run's gate passed (or the request overrides it,
               with a reason)
  (cosign)     signs the manifest keyless and verifies the signature
  selftest     verifies the bundle the way the scorer does, and checks that the scorer's
               verifier refuses a changed manifest and a signature from another workflow
  pin          writes the version, path and manifest hash into the scorer chart's values.yaml

The model files themselves are never signed one by one: the manifest lists their SHA-256, and
the manifest is what is signed. A changed file no longer matches its signed digest.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

from . import artifact

# As the manifest and the scorer chart write it: under mlflow/ in the bucket (MLflow's artifact root)
SERVING_PATH = re.compile(r"^[A-Za-z0-9_-]{1,64}/[0-9a-f]{32}/artifacts/serving$")
PREFIX = "mlflow"
SHA256 = re.compile(r"^[0-9a-f]{64}$")
VERSION = re.compile(r"^[1-9][0-9]{0,5}$")
VALUES_KEYS = {"version": "model_version", "path": "serving_path", "manifestSha256": "manifest_sha256"}


class BadRequest(ValueError):
    pass


def load_request(path: Path) -> dict:
    try:
        req = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as err:
        raise BadRequest(f"can't read {path}: {err}") from None
    problems = []
    if not isinstance(req, dict):
        raise BadRequest("the request must be a JSON object")
    if not VERSION.match(str(req.get("model_version", ""))):
        problems.append("model_version must be a registered version number")
    if not SERVING_PATH.match(str(req.get("serving_path", ""))):
        problems.append("serving_path must be <experiment>/<run id>/artifacts/serving")
    if not SHA256.match(str(req.get("manifest_sha256", ""))):
        problems.append("manifest_sha256 must be 64 lowercase hex digits")
    if not isinstance(req.get("override_gate", False), bool):
        problems.append("override_gate must be true or false")
    if req.get("override_gate") and len(str(req.get("reason", "")).strip()) < 10:
        problems.append("overriding the gate needs a reason")
    if problems:
        raise BadRequest("; ".join(problems))
    req["model_version"] = str(req["model_version"])
    req.setdefault("override_gate", False)
    return req


def check(directory: Path, req: dict) -> tuple[dict, list[str]]:
    """Every check but the signature. Returns the manifest and the warnings to show."""
    manifest = (directory / artifact.MANIFEST).read_bytes()
    doc = artifact.verify_manifest(manifest, None, req["manifest_sha256"], req["model_version"], None)
    reasons = []
    if doc.get("serving_path") != req["serving_path"]:
        reasons.append(("manifest", f"the manifest is for {doc.get('serving_path')}, not {req['serving_path']}"))
    try:
        artifact.verify_files(directory, doc)
    except artifact.Refused as err:
        reasons += err.reasons
    if reasons:
        raise artifact.Refused(reasons)
    warnings = []
    gate = doc.get("gate") or {}
    if not gate.get("passed"):
        if not req["override_gate"]:
            raise artifact.Refused([("gate", "the training run's quality gate refused this model: "
                                             + "; ".join(gate.get("reasons", [])[:5]))])
        warnings.append(f"GATE OVERRIDDEN for version {req['model_version']}: {req.get('reason', '').strip()}")
    return doc, warnings


def fetch(s3, bucket: str, req: dict, directory: Path) -> None:
    """The manifest first, then only the files it lists (their names are checked before use)."""
    directory.mkdir(parents=True, exist_ok=True)
    base = f"{PREFIX}/{req['serving_path']}"
    manifest = s3.get_object(Bucket=bucket, Key=f"{base}/{artifact.MANIFEST}")["Body"].read()
    (directory / artifact.MANIFEST).write_bytes(manifest)
    doc = artifact.verify_manifest(manifest, None, req["manifest_sha256"], req["model_version"], None)
    for name in sorted(doc["files"]):
        (directory / name).write_bytes(s3.get_object(Bucket=bucket, Key=f"{base}/{name}")["Body"].read())


def selftest(directory: Path, req: dict, verifier, impostor) -> list[str]:
    """The scorer's checks on the real bundle: it must pass, and the two forgeries must fail."""
    manifest = (directory / artifact.MANIFEST).read_bytes()
    bundle = (directory / artifact.BUNDLE).read_bytes()
    artifact.verify_manifest(manifest, bundle, req["manifest_sha256"], req["model_version"], verifier)
    lines = ["the signed manifest verifies with the scorer's verifier and identity"]
    changed = manifest.replace(b'"model_version"', b'"model_version" ', 1)
    try:
        artifact.verify_manifest(changed, bundle, req["manifest_sha256"], req["model_version"], verifier)
    except artifact.Refused as err:
        codes = sorted({c for c, _ in err.reasons})
        if "signature" not in codes or "pin" not in codes:
            raise AssertionError(f"a changed manifest was refused for {codes}, not for its signature and pin") from None
        lines.append(f"a manifest changed by one byte is refused ({', '.join(codes)})")
    else:
        raise AssertionError("a changed manifest was accepted")
    try:
        artifact.verify_manifest(manifest, bundle, req["manifest_sha256"], req["model_version"], impostor)
    except artifact.Refused as err:
        if [c for c, _ in err.reasons] != ["signature"]:
            raise AssertionError(f"another identity was refused for {err.reasons}") from None
        lines.append("the same signature is refused when the scorer expects another workflow")
    else:
        raise AssertionError("a signature from another workflow was accepted")
    return lines


def pin(values: Path, req: dict) -> bool:
    """Rewrite the three lines under `model:` in the scorer chart's values. True if changed."""
    text = values.read_text(encoding="utf-8")
    out, in_model, seen = [], False, set()
    for line in text.splitlines(keepends=True):
        if re.match(r"^model:\s*$", line):
            in_model = True
        elif in_model and not line.startswith("  ") and line.strip():
            in_model = False
        m = re.match(r"^  (version|path|manifestSha256):", line) if in_model else None
        if m:
            key = m.group(1)
            line = f'  {key}: "{req[VALUES_KEYS[key]]}"\n'
            seen.add(key)
        out.append(line)
    if seen != set(VALUES_KEYS):
        raise ValueError(f"{values}: no model.{', model.'.join(sorted(set(VALUES_KEYS) - seen))}")
    new = "".join(out)
    values.write_text(new, encoding="utf-8", newline="\n")
    return new != text


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="python -m orbitwatch_ml.release")
    sub = p.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("fetch-check")
    f.add_argument("--bucket", required=True)
    f.add_argument("--request", type=Path, required=True)
    f.add_argument("--dir", type=Path, required=True)
    s = sub.add_parser("selftest")
    s.add_argument("--request", type=Path, required=True)
    s.add_argument("--dir", type=Path, required=True)
    s.add_argument("--identity", required=True)
    s.add_argument("--impostor", required=True)
    s.add_argument("--issuer", default=artifact.ISSUER)
    n = sub.add_parser("pin")
    n.add_argument("--request", type=Path, required=True)
    n.add_argument("--values", type=Path, required=True)
    a = p.parse_args(argv)
    try:
        req = load_request(a.request)
        if a.cmd == "fetch-check":
            import boto3

            fetch(boto3.client("s3"), a.bucket, req, a.dir)
            doc, warnings = check(a.dir, req)
            for w in warnings:
                print(f"::warning::{w}")
            m = doc.get("metrics", {})
            print(f"model {req['model_version']}: manifest, {len(doc['files'])} files and their digests check out; "
                  f"gate {'passed' if doc['gate'].get('passed') else 'REFUSED (overridden)'}; "
                  f"recall {m.get('recall', float('nan')):.3f}, fpr {m.get('fpr', float('nan')):.4f}")
        elif a.cmd == "selftest":
            for line in selftest(a.dir, req, artifact.SigstoreVerifier(a.identity, a.issuer),
                                 artifact.SigstoreVerifier(a.impostor, a.issuer)):
                print(f"ok: {line}")
        else:
            print("changed" if pin(a.values, req) else "unchanged")
    except (BadRequest, ValueError) as err:
        print(f"::error::{err}", file=sys.stderr)
        return 1
    except artifact.Refused as err:
        for code, msg in err.reasons:
            print(f"::error::refused ({code}): {msg}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
