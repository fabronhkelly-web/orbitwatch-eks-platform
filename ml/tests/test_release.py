"""The release workflow's checks: it signs only what was requested, and only a model whose
digests check out and whose gate passed (or that a request overrides on the record)."""

import json

import pytest

from orbitwatch_ml import artifact, release

RUN = "0123456789abcdef0123456789abcdef"
PATH = f"1/{RUN}/artifacts/serving"
BUCKET = "orbitwatch-mlflow-test"


@pytest.fixture
def published(tmp_path, s3):
    """A trained model as MLflow left it in S3, and a request that matches it."""
    src = tmp_path / "src"
    src.mkdir()
    (src / "model.skops").write_bytes(b"model bytes")
    (src / "reference.json").write_text("{}")
    meta = {"model_version": "4", "run_id": RUN, "serving_path": PATH,
            "gate": {"passed": True, "reasons": []}, "metrics": {"recall": 0.81, "fpr": 0.0104}}
    manifest = artifact.write_manifest(src, [src / "model.skops", src / "reference.json"], meta)
    for f in src.iterdir():
        s3.objects[(BUCKET, f"mlflow/{PATH}/{f.name}")] = f.read_bytes()
    req = {"model_version": "4", "serving_path": PATH, "manifest_sha256": artifact.sha256_bytes(manifest.read_bytes()),
           "override_gate": False}
    return src, req


def write_request(tmp_path, req):
    p = tmp_path / "request.json"
    p.write_text(json.dumps(req))
    return release.load_request(p)


def fetch(s3, tmp_path, req):
    d = tmp_path / "fetched"
    release.fetch(s3, BUCKET, req, d)
    return d


def test_a_good_request_checks_out(tmp_path, s3, published):
    _, req = published
    req = write_request(tmp_path, req)
    doc, warnings = release.check(fetch(s3, tmp_path, req), req)
    assert doc["model_version"] == "4" and warnings == []


@pytest.mark.parametrize("change, message", [
    ({"model_version": "0"}, "model_version"),
    ({"serving_path": "../../data/active"}, "serving_path"),
    ({"serving_path": f"mlflow/1/{RUN}/artifacts/serving"}, "serving_path"),
    ({"manifest_sha256": "ABC"}, "manifest_sha256"),
    ({"override_gate": "yes"}, "override_gate"),
    ({"override_gate": True}, "reason"),
])
def test_malformed_requests_are_rejected(tmp_path, published, change, message):
    _, req = published
    with pytest.raises(release.BadRequest, match=message):
        write_request(tmp_path, {**req, **change})


def test_a_changed_file_in_s3_is_not_signed(tmp_path, s3, published):
    _, req = published
    s3.objects[(BUCKET, f"mlflow/{PATH}/model.skops")] = b"model bytes with a payload"
    req = write_request(tmp_path, req)
    with pytest.raises(artifact.Refused) as err:
        release.check(fetch(s3, tmp_path, req), req)
    assert [c for c, _ in err.value.reasons] == ["digest"]


def test_a_request_for_another_hash_is_not_signed(tmp_path, s3, published):
    _, req = published
    req = write_request(tmp_path, {**req, "manifest_sha256": "0" * 64})
    with pytest.raises(artifact.Refused) as err:
        fetch(s3, tmp_path, req)
    assert "pin" in {c for c, _ in err.value.reasons}


def test_a_refused_model_needs_an_override_with_a_reason(tmp_path, s3, published):
    src, req = published
    doc = json.loads((src / "manifest.json").read_text())
    doc["gate"] = {"passed": False, "reasons": ["fpr 0.13 is not <= 0.02"]}
    data = artifact.render_manifest([src / "model.skops", src / "reference.json"],
                                    {k: v for k, v in doc.items() if k not in ("schema", "model", "files")})
    s3.objects[(BUCKET, f"mlflow/{PATH}/manifest.json")] = data
    req = {**req, "manifest_sha256": artifact.sha256_bytes(data)}
    plain = write_request(tmp_path, req)
    with pytest.raises(artifact.Refused, match="gate"):
        release.check(fetch(s3, tmp_path, plain), plain)
    forced = write_request(tmp_path, {**req, "override_gate": True,
                                      "reason": "bad-model drill: the canary must stop it"})
    _, warnings = release.check(fetch(s3, tmp_path, forced), forced)
    assert warnings and "GATE OVERRIDDEN" in warnings[0]


def test_selftest_passes_on_a_real_signature_and_catches_forgeries(tmp_path, s3, published, signer):
    from tests.conftest import TestSigner

    _, req = published
    req = write_request(tmp_path, req)
    d = fetch(s3, tmp_path, req)
    (d / artifact.BUNDLE).write_bytes(signer.sign((d / artifact.MANIFEST).read_bytes()))
    lines = release.selftest(d, req, signer, TestSigner())
    assert len(lines) == 3


def test_selftest_fails_if_the_verifier_accepts_anything(tmp_path, s3, published):
    class Lax:
        def verify(self, data, bundle):
            return None

    _, req = published
    req = write_request(tmp_path, req)
    d = fetch(s3, tmp_path, req)
    (d / artifact.BUNDLE).write_bytes(b"{}")
    with pytest.raises(AssertionError):
        release.selftest(d, req, Lax(), Lax())


def test_pin_rewrites_only_the_model_lines(tmp_path):
    values = tmp_path / "values.yaml"
    values.write_text('image:\n  tag: "dev"\n\n'
                      'model:\n  version: ""\n  path: ""\n  manifestSha256: ""\n\nreplicas: 3\n')
    req = {"model_version": "4", "serving_path": PATH, "manifest_sha256": "a" * 64}
    assert release.pin(values, req)
    text = values.read_text()
    assert f'  version: "4"\n  path: "{PATH}"\n  manifestSha256: "{"a" * 64}"\n' in text
    assert '  tag: "dev"' in text and "replicas: 3" in text
    assert not release.pin(values, req)


def test_pin_fails_on_a_values_file_without_the_model_block(tmp_path):
    values = tmp_path / "values.yaml"
    values.write_text('image:\n  tag: "dev"\n')
    with pytest.raises(ValueError, match="model.manifestSha256"):
        release.pin(values, {"model_version": "4", "serving_path": PATH, "manifest_sha256": "a" * 64})


def test_the_scorer_chart_can_be_pinned(tmp_path):
    from pathlib import Path

    real = Path(__file__).resolve().parents[2] / "deploy/helm/orbitwatch-anomaly/values.yaml"
    copy = tmp_path / "values.yaml"
    copy.write_text(real.read_text(encoding="utf-8"), encoding="utf-8")
    release.pin(copy, {"model_version": "4", "serving_path": PATH, "manifest_sha256": "a" * 64})
    assert '  version: "4"' in copy.read_text(encoding="utf-8")
