"""The model artifact's supply chain: a manifest of SHA-256 digests, signed in CI, and the
checks the scorer makes before it opens a single model file.

  training Job     writes model.skops, reference.json, model_card.md and manifest.json (the
                   digest and size of each file, the gate decision, the data it used)
  model-release    CI (.github/workflows/model-release.yml) checks the digests again, signs
                   manifest.json with cosign keyless and stores the bundle next to it
  Git              pins the model version and the SHA-256 of manifest.json
  scorer           checks, in this order, and refuses to load the model if any fails:
                     pin        manifest.json is the exact file Git pins
                     signature  manifest.json was signed by model-release.yml on main
                     version    manifest.json is for the version Git pins
                     digest     every file has the digest the manifest lists
                   Only then are the files downloaded and opened. The file list itself comes
                   from the manifest, so it is not used before the signature is verified.

Why keyless signing in CI and not in the training Job: Sigstore's public Fulcio only issues
certificates to OIDC issuers it knows (GitHub Actions among them), not to this cluster's
service account tokens. A KMS key would work from the Job, but then the key's holder is the
cluster itself: whoever can run a Job could sign. In CI, the signature says "this repository's
release workflow on main approved this exact manifest", which the cluster can't forge.
"""

from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path
from typing import Protocol

from . import MODEL_NAME

MANIFEST = "manifest.json"
BUNDLE = "manifest.sigstore.json"
SCHEMA = 1
SAFE_NAME = re.compile(r"^[a-z0-9][a-z0-9_.-]{0,63}$")  # file names only, never paths
ISSUER = "https://token.actions.githubusercontent.com"


class Refused(Exception):
    """The artifact must not be loaded. reasons: (code, message) pairs, code is one of
    pin, signature, version, digest, manifest."""

    def __init__(self, reasons: list[tuple[str, str]]):
        self.reasons = reasons
        super().__init__("; ".join(f"{code}: {msg}" for code, msg in reasons))


class SignatureVerifier(Protocol):
    def verify(self, data: bytes, bundle: bytes) -> None:
        """Raise if bundle is not a valid signature over data by the expected identity."""


class SigstoreVerifier:
    """cosign keyless (Sigstore bundle): certificate from Fulcio for the release workflow's OIDC
    identity, entry in the Rekor transparency log. The trust root comes from Sigstore's TUF
    repository (cached in $XDG_CACHE_HOME)."""

    def __init__(self, identity: str, issuer: str = ISSUER, offline: bool = False):
        self.identity, self.issuer, self.offline = identity, issuer, offline

    def verify(self, data: bytes, bundle: bytes) -> None:
        from sigstore.models import Bundle
        from sigstore.verify import Verifier
        from sigstore.verify.policy import Identity

        Verifier.production(offline=self.offline).verify_artifact(
            input_=data, bundle=Bundle.from_json(bundle), policy=Identity(identity=self.identity, issuer=self.issuer))


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def render_manifest(files: list[Path], meta: dict) -> bytes:
    """Canonical JSON (sorted keys, LF), so the same content always has the same digest."""
    entries = {}
    for path in files:
        if not SAFE_NAME.match(path.name):
            raise ValueError(f"unsafe artifact file name: {path.name!r}")
        entries[path.name] = {"sha256": sha256_file(path), "bytes": path.stat().st_size}
    doc = {"schema": SCHEMA, "model": MODEL_NAME, **meta, "files": entries}
    return (json.dumps(doc, indent=1, sort_keys=True) + "\n").encode()


def write_manifest(directory: Path, files: list[Path], meta: dict) -> Path:
    path = directory / MANIFEST
    path.write_bytes(render_manifest(files, meta))
    return path


def verify_manifest(manifest: bytes, bundle: bytes | None, pinned_sha256: str, version: str | None,
                    verifier: SignatureVerifier | None) -> dict:
    """Check the manifest itself. Every check runs, so the log names every problem at once.
    verifier=None skips the signature (only for the training Job's re-evaluation of the
    champion, which never serves it; the scorer always passes one)."""
    reasons: list[tuple[str, str]] = []
    digest = sha256_bytes(manifest)
    if digest != pinned_sha256.lower():
        reasons.append(("pin", f"manifest.json has SHA-256 {digest[:16]}..., Git pins {pinned_sha256[:16]}..."))
    if verifier is not None:
        try:
            if bundle is None:
                raise ValueError("no signature bundle")
            verifier.verify(manifest, bundle)
        except Exception as err:  # noqa: BLE001 - any failure to verify is a refusal
            reasons.append(("signature", f"{type(err).__name__}: {err}"[:300]))
    try:
        doc = json.loads(manifest)
        files = doc["files"]
        if doc.get("schema") != SCHEMA or doc.get("model") != MODEL_NAME or not isinstance(files, dict) or not files:
            raise ValueError("not an orbit-anomaly manifest")
        bad = [n for n in files if not SAFE_NAME.match(n)]
        if bad:
            raise ValueError(f"unsafe file names {bad[:3]}")
    except (ValueError, KeyError, TypeError) as err:
        reasons.append(("manifest", str(err)[:200]))
        raise Refused(reasons) from None
    if version is not None and str(doc.get("model_version")) != str(version):
        reasons.append(("version", f"manifest is for version {doc.get('model_version')}, Git pins {version}"))
    if reasons:
        raise Refused(reasons)
    return doc


def verify_files(directory: Path, doc: dict) -> None:
    reasons = []
    for name, meta in sorted(doc["files"].items()):
        path = directory / name
        if not path.is_file():
            reasons.append(("digest", f"{name} is missing"))
        elif (actual := sha256_file(path)) != meta["sha256"]:
            reasons.append(("digest", f"{name} has SHA-256 {actual[:16]}..., "
                                      f"the manifest says {meta['sha256'][:16]}..."))
    if reasons:
        raise Refused(reasons)
