"""Shared test helpers: an in-memory S3, the tiny catalog, and a signer that stands in for
Sigstore (a real Ed25519 signature, so a changed manifest really fails to verify). The real
keyless signature is checked end to end in .github/workflows/model-release.yml."""

from __future__ import annotations

import io
from pathlib import Path

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from orbitwatch_ml import data as D
from orbitwatch_ml import elements

FIXTURES = Path(__file__).parent / "fixtures"
TAKEN_AT = 1797796800.0  # 2026-12-21T00:00:00Z, after every epoch in the fixture


class NoSuchKey(Exception):
    def __init__(self, key):
        super().__init__(key)
        self.response = {"Error": {"Code": "NoSuchKey"}}


class FakeS3:
    """The four calls the code makes, on a dict."""

    def __init__(self):
        self.objects: dict[tuple[str, str], bytes] = {}
        self.puts = 0

    def put_object(self, Bucket, Key, Body, **_):  # noqa: N803 - boto3's argument names
        self.objects[(Bucket, Key)] = Body if isinstance(Body, bytes) else Body.encode()
        self.puts += 1

    def get_object(self, Bucket, Key):  # noqa: N803
        if (Bucket, Key) not in self.objects:
            raise NoSuchKey(Key)
        return {"Body": io.BytesIO(self.objects[(Bucket, Key)])}

    def list_objects_v2(self, Bucket, Prefix, **_):  # noqa: N803
        keys = sorted(k for b, k in self.objects if b == Bucket and k.startswith(Prefix))
        return {"Contents": [{"Key": k, "Size": len(self.objects[(Bucket, k)])} for k in keys], "IsTruncated": False}


class TestSigner:
    """Signs like the release workflow would; verify() has the scorer's interface."""

    def __init__(self):
        self.key = Ed25519PrivateKey.generate()

    def sign(self, data: bytes) -> bytes:
        return self.key.sign(data)

    def verify(self, data: bytes, bundle: bytes) -> None:
        self.key.public_key().verify(bundle, data)  # raises InvalidSignature


@pytest.fixture
def s3():
    return FakeS3()


@pytest.fixture
def signer():
    return TestSigner()


@pytest.fixture
def active_csv() -> str:
    return (FIXTURES / "tiny-active.csv").read_text(encoding="utf-8")


@pytest.fixture
def catalog(active_csv) -> list[elements.ElementSet]:
    return elements.parse_csv(active_csv)


@pytest.fixture
def store(s3, active_csv) -> D.Store:
    """A bucket with one active snapshot and one stations copy."""
    st = D.Store("ml-bucket", s3)
    st.write(f"data/active/{D.stamp(TAKEN_AT)}.csv", active_csv)
    st.write(f"data/stations/{D.stamp(TAKEN_AT - 3600)}.tle", (FIXTURES / "tiny-stations.tle").read_text())
    return st
