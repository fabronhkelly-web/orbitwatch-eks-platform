"""The training Job against a real MLflow (local SQLite and artifacts): every run is a registered
version, the gate compares with the champion, and a corrupted run is refused on record."""

import json

import pytest

from orbitwatch_ml import MODEL_NAME, artifact, gate, restore, train
from orbitwatch_ml import data as D

REAL = gate.decide


@pytest.fixture
def mlflow_env(tmp_path, monkeypatch, store):
    mlflow = pytest.importorskip("mlflow")
    monkeypatch.chdir(tmp_path)  # a SQLite store puts its artifacts in ./mlruns: keep them out of the repo
    monkeypatch.setenv("MLFLOW_TRACKING_URI", f"sqlite:///{(tmp_path / 'mlflow.db').as_posix()}")
    monkeypatch.setenv("MLFLOW_DISABLE_AGENT_HINT", "1")
    monkeypatch.setenv("ML_BUCKET", "ml-bucket")
    monkeypatch.delenv("TRAIN_CORRUPT", raising=False)
    monkeypatch.setattr(D, "Store", lambda bucket: store)
    # The fixture has 157 objects: too few for the real targets. The flow is what is tested here;
    # the targets are tested in test_model_gate.py, and production has no way to change them
    loose = gate.Targets(min_recall=0.0, max_fpr=0.5, recall_tolerance=0.5, fpr_tolerance=0.5)
    monkeypatch.setattr(train.gate, "decide", lambda c, ch, champion_error=None: REAL(c, ch, loose, champion_error))
    mlflow.set_tracking_uri(f"sqlite:///{(tmp_path / 'mlflow.db').as_posix()}")
    yield mlflow.MlflowClient()


def last_line(capsys):
    return json.loads(capsys.readouterr().out.strip().splitlines()[-1])


def test_runs_are_versions_and_the_gate_compares_with_the_champion(mlflow_env, capsys, monkeypatch, tmp_path):
    client = mlflow_env
    assert train.main() == 0
    first = last_line(capsys)
    assert first["model_version"] == "1" and first["gate"] is True
    mv = client.get_model_version(MODEL_NAME, "1")
    assert mv.tags["gate"] == "passed" and mv.tags["manifest_sha256"] == first["manifest_sha256"]

    # The manifest in the run's artifacts is the one the tag pins, and it lists every file
    local = client.download_artifacts(mv.run_id, "serving", str(tmp_path))
    data = open(f"{local}/{artifact.MANIFEST}", "rb").read()
    doc = artifact.verify_manifest(data, None, first["manifest_sha256"], "1", None)
    assert set(doc["files"]) == {"model.skops", "reference.json", "model_card.md"}
    assert doc["gate"]["passed"] and doc["model_version"] == "1"

    client.set_registered_model_alias(MODEL_NAME, "champion", "1")
    assert train.main() == 0
    second = last_line(capsys)
    run = client.get_run(client.get_model_version(MODEL_NAME, second["model_version"]).run_id)
    assert second["gate"] is True and "champion_recall" in run.data.metrics  # judged against the champion

    monkeypatch.setattr(train.gate, "decide", REAL)  # the real targets: the corrupted model fails them
    monkeypatch.setenv("TRAIN_CORRUPT", "shuffle-columns")
    assert train.main() == 0  # a refusal is a result, not a crash
    bad = last_line(capsys)
    assert bad["gate"] is False and client.get_model_version(MODEL_NAME, bad["model_version"]).tags["gate"] == "refused"


class FakeClient:
    """The registry calls restore() makes."""

    def __init__(self, existing=()):
        self.versions = list(existing)
        self.tags, self.alias = {}, None

    def get_registered_model(self, name):
        return name

    def search_model_versions(self, _filter):
        return [type("MV", (), {"version": v}) for v in self.versions]

    def create_model_version(self, name, source, run_id, tags):
        self.versions.append(str(len(self.versions) + 1))
        return type("MV", (), {"version": self.versions[-1]})

    def set_model_version_tag(self, name, version, key, value):
        self.tags[(version, key)] = value

    def set_registered_model_alias(self, name, alias, version):
        self.alias = version


def test_restore_registers_missing_versions_in_order_and_sets_the_champion(mlflow_env):
    docs = [{"model_version": str(v), "run_id": f"r{v}", "serving_path": f"1/r{v}/artifacts/serving",
             "params": {"seed": "42"}, "metrics": {"recall": 0.8, "fpr": 0.01},
             "gate": {"passed": v != 3}} for v in (1, 2, 3)]
    client = FakeClient(existing=["1"])
    copied = []

    def fetch(doc, directory):
        (directory / "manifest.json").write_text("{}")
        copied.append(doc["model_version"])

    done = restore.restore(client, docs, "2", lambda d: "sha-" + d["model_version"], fetch)
    assert copied == ["2", "3"]
    assert done == ["2", "3"] and client.alias == "2"
    assert client.tags[("2", "manifest_sha256")] == "sha-2" and client.tags[("3", "restored_from_run")] == "r3"


def test_restore_skips_duplicate_manifests_and_follows_renumbering(mlflow_env):
    """A restored run holds a copy of its manifest, so S3 can list a version twice; and a
    version without a manifest (a crashed run) shifts the numbers after it. The champion alias
    must still land on the model Git pins."""
    def doc(v, run):
        return {"model_version": v, "run_id": run, "serving_path": f"1/{run}/artifacts/serving",
                "params": {}, "metrics": {"recall": 0.8, "fpr": 0.01}, "gate": {"passed": True}}

    docs = [doc("1", "r1"), doc("1", "restored1"), doc("3", "r3")]  # version 2 crashed: no manifest
    client = FakeClient()
    done = restore.restore(client, docs, "3", lambda d: "sha", lambda d, directory: None)
    assert done == ["1", "2"]  # registered once each; version 3 is now number 2
    assert client.alias == "2" and client.tags[("2", "restored_from_run")] == "r3"


def test_restore_refuses_a_champion_without_a_manifest(mlflow_env):
    client = FakeClient()
    with pytest.raises(RuntimeError, match="version 9"):
        restore.restore(client, [], "9", lambda d: "sha", lambda d, directory: None)
