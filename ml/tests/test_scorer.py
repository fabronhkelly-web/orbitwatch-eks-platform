"""The scorer: serves only a verified model, refuses a tampered one, and heals when it's restored."""

import json

import pytest
from fastapi.testclient import TestClient
from prometheus_client import REGISTRY

from orbitwatch_anomaly import loader
from orbitwatch_anomaly import main as scorer
from orbitwatch_ml import artifact, model_card, train
from orbitwatch_ml import data as D
from orbitwatch_ml import model as M

PATH = "1/run1/artifacts/serving"
BASE = f"mlflow/{PATH}"


def publish(s3, store, tmp_path, signer, version="1"):
    """What training, then the release workflow, put in the bucket. Returns the manifest's digest."""
    result = train.fit(D.load(store))
    out = tmp_path / "artifact"
    files = M.save(result.model, out, {"model_version": version})
    meta = {"model_version": version, "run_id": "run1", "serving_path": PATH, "created_at": "now",
            "image_tag": "test", "gate": {"passed": True, "checks": [], "reasons": []},
            "metrics": result.metrics, "params": result.params}
    (out / "model_card.md").write_text(model_card.render(meta))
    manifest = artifact.write_manifest(out, [*files, out / "model_card.md"], meta)
    for f in out.iterdir():
        s3.put_object(Bucket="ml-bucket", Key=f"{BASE}/{f.name}", Body=f.read_bytes())
    s3.put_object(Bucket="ml-bucket", Key=f"{BASE}/{artifact.BUNDLE}", Body=signer.sign(manifest.read_bytes()))
    return artifact.sha256_file(manifest)


@pytest.fixture
def service(s3, store, tmp_path, signer):
    digest = publish(s3, store, tmp_path, signer)
    svc = scorer.Service(loader.Pin("ml-bucket", PATH, "1", digest), s3, signer, store, tmp_path / "model")
    scorer.service = svc
    yield svc
    svc.stop()
    scorer.service = None


@pytest.fixture
def client(service):
    with TestClient(scorer.app) as c:
        yield c


def metric(name, **labels):
    return REGISTRY.get_sample_value(name, labels)


def test_ready_with_a_verified_model(client):
    r = client.get("/readyz")
    assert r.status_code == 200 and r.json()["model_version"] == "1"
    assert metric("orbitwatch_anomaly_model_loaded") == 1
    info = client.get("/").json()
    assert info["loaded"] and info["gate_passed"]
    assert info["features"] == ["d_mean_motion_launch", "d_inclination_launch"]


def test_anomaly_of_a_catalog_object(client, catalog):
    norad = catalog[0].norad_id
    before = metric("orbitwatch_anomaly_scored_total", model_version="1") or 0
    r = client.get(f"/satellites/{norad}/anomaly")
    body = r.json()
    assert r.status_code == 200 and body["norad_id"] == norad and 0 < body["score"] < 1
    assert body["model_version"] == "1" and isinstance(body["flagged"], bool) and body["launch"]
    assert metric("orbitwatch_anomaly_scored_total", model_version="1") == before + 1
    assert client.get("/satellites/1/anomaly").status_code == 404


def test_score_a_batch_and_an_obvious_outlier(client, catalog):
    sibling = next(es for es in catalog if es.launch == "2021-041")
    normal = {"NORAD_CAT_ID": sibling.norad_id, "OBJECT_ID": f"{sibling.launch}A", "EPOCH": "2026-12-20T00:00:00",
              "MEAN_MOTION": sibling.mean_motion, "ECCENTRICITY": sibling.eccentricity,
              "INCLINATION": sibling.inclination, "BSTAR": sibling.bstar}
    moved = normal | {"NORAD_CAT_ID": None, "INCLINATION": sibling.inclination + 12}
    r = client.post("/score", json={"elements": [normal, moved]})
    assert r.status_code == 200
    results = r.json()["results"]
    assert results[1]["score"] > results[0]["score"] and results[1]["flagged"]


def test_bad_requests_are_400s_not_500s(client):
    assert client.post("/score", json={"elements": []}).status_code == 422
    assert client.post("/score", json={"elements": [{"EPOCH": "x", "MEAN_MOTION": 15}]}).status_code == 422
    too_many = [{"EPOCH": "2026-12-20T00:00:00", "MEAN_MOTION": 15, "ECCENTRICITY": 0, "INCLINATION": 50}] * 501
    assert client.post("/score", json={"elements": too_many}).status_code == 422


def test_metrics_have_drift_and_the_model_version(client, catalog):
    for es in catalog[:30]:
        client.get(f"/satellites/{es.norad_id}/anomaly")
    text = client.get("/metrics").text
    assert 'orbitwatch_anomaly_feature_psi{feature="inclination",model_version="1"}' in text
    assert "orbitwatch_anomaly_request_duration_seconds_bucket" in text and 'le="0.2"' in text
    assert metric("orbitwatch_anomaly_drift_window_objects") == 30


def test_shifted_inputs_raise_psi(client, catalog):
    shifted = [{"NORAD_CAT_ID": es.norad_id, "OBJECT_ID": f"{es.launch}A", "EPOCH": "2026-12-20T00:00:00",
                "MEAN_MOTION": es.mean_motion * 1.08, "ECCENTRICITY": es.eccentricity, "INCLINATION": es.inclination,
                "BSTAR": es.bstar * 10} for es in catalog]
    client.post("/score", json={"elements": shifted})
    client.get("/metrics")
    assert metric("orbitwatch_anomaly_feature_psi", feature="mean_motion", model_version="1") > 0.25


def test_tampered_artifact_is_refused_and_restoring_it_heals(s3, store, tmp_path, signer):
    digest = publish(s3, store, tmp_path, signer)
    key = ("ml-bucket", f"{BASE}/{M.MODEL_FILE}")
    original = s3.objects[key]
    s3.objects[key] = original + b"tampered"
    svc = scorer.Service(loader.Pin("ml-bucket", PATH, "1", digest), s3, signer, store, tmp_path / "model")
    scorer.service = svc
    try:
        with TestClient(scorer.app) as c:
            r = c.get("/readyz")
            assert r.status_code == 503 and r.json()["status"] == "refused"
            assert any(reason.startswith("digest: model.skops") for reason in r.json()["reasons"])
            assert metric("orbitwatch_anomaly_model_refused", reason="digest") == 1
            assert metric("orbitwatch_anomaly_model_loaded") == 0
            assert c.post("/score", json={"elements": [{"EPOCH": "2026-12-20T00:00:00", "MEAN_MOTION": 15,
                                                        "ECCENTRICITY": 0, "INCLINATION": 50}]}).status_code == 503
            assert not (tmp_path / "model").exists()  # nothing of the refused model is kept
            s3.objects[key] = original  # S3 versioning: the previous version restored
            assert svc.try_load_model()
            assert c.get("/readyz").status_code == 200
            assert metric("orbitwatch_anomaly_model_refused", reason="digest") == 0
    finally:
        svc.stop()
        scorer.service = None


def test_manifest_rewritten_to_match_is_refused_by_signature_and_pin(s3, store, tmp_path, signer):
    digest = publish(s3, store, tmp_path, signer)
    s3.objects[("ml-bucket", f"{BASE}/{M.MODEL_FILE}")] += b"tampered"
    doc = json.loads(s3.objects[("ml-bucket", f"{BASE}/{artifact.MANIFEST}")])
    doc["files"][M.MODEL_FILE]["sha256"] = artifact.sha256_bytes(s3.objects[("ml-bucket", f"{BASE}/{M.MODEL_FILE}")])
    forged = (json.dumps(doc, indent=1, sort_keys=True) + "\n").encode()
    s3.objects[("ml-bucket", f"{BASE}/{artifact.MANIFEST}")] = forged
    svc = scorer.Service(loader.Pin("ml-bucket", PATH, "1", digest), s3, signer, store, tmp_path / "model")
    assert not svc.try_load_model()
    assert sorted(code for code, _ in svc.refused) == ["pin", "signature"]
    assert metric("orbitwatch_anomaly_model_refused", reason="signature") == 1


def test_a_missing_artifact_is_a_download_problem_not_tampering(s3, store, tmp_path, signer):
    svc = scorer.Service(loader.Pin("ml-bucket", "9/none/artifacts/serving", "9", "0" * 64), s3, signer, store,
                         tmp_path / "model")
    assert not svc.try_load_model()
    assert [code for code, _ in svc.refused] == ["download"]
