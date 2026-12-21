"""Training, evaluation on injected manoeuvres, the quality gate, and the model file format."""

import numpy as np
import pytest
import skops.io as sio

from orbitwatch_ml import data as D
from orbitwatch_ml import evaluate as E
from orbitwatch_ml import gate, train
from orbitwatch_ml import model as M


@pytest.fixture
def dataset(store):
    return D.load(store)


def test_training_is_deterministic(dataset):
    a, b = train.fit(dataset), train.fit(dataset)
    assert a.metrics == b.metrics
    assert a.model.threshold == b.model.threshold


def test_held_out_objects_are_the_same_in_every_snapshot(catalog):
    _, held = E.split(catalog)
    assert held and all(es.norad_id % 5 == 0 for es in held)


def test_injection_moves_every_copy_by_the_stated_amount(catalog):
    shifted, kinds, sizes = E.inject(catalog)
    for es, new, kind, size in zip(catalog, shifted, kinds, sizes, strict=True):
        if kind == "mean_motion":
            assert abs(new.mean_motion / es.mean_motion - 1) == pytest.approx(size)
            assert E.MEAN_MOTION_SHIFT[0] <= size <= E.MEAN_MOTION_SHIFT[1]
        else:
            assert abs(new.inclination - es.inclination) == pytest.approx(size)
            assert 0 <= new.inclination <= 180
    assert E.inject(catalog)[2].tolist() == sizes.tolist()  # seeded


def test_metrics_are_rates_and_the_corrupted_model_is_worse(dataset):
    good = train.fit(dataset).metrics
    bad = train.fit(dataset, corrupt="shuffle-columns").metrics
    for m in (good, bad):
        assert 0 <= m["recall"] <= 1 and 0 <= m["fpr"] <= 1
    assert good["recall"] > good["fpr"]  # better than flagging at random
    assert bad["fpr"] > good["fpr"]


def test_unknown_corruption_is_an_error(dataset):
    with pytest.raises(ValueError, match="unknown corruption"):
        train.fit(dataset, corrupt="flip-bits")


def test_gate_passes_a_good_model_without_champion():
    d = gate.decide({"recall": 0.81, "fpr": 0.011}, None)
    assert d["passed"] and not d["reasons"] and not d["compared_with_champion"]


@pytest.mark.parametrize("metrics, champion, failed", [
    ({"recall": 0.60, "fpr": 0.01}, None, "recall"),
    ({"recall": 0.85, "fpr": 0.13}, None, "fpr"),  # what the swapped-columns model scores
    ({"recall": 0.75, "fpr": 0.01}, {"recall": 0.82, "fpr": 0.01}, "recall vs champion"),
    ({"recall": 0.82, "fpr": 0.017}, {"recall": 0.82, "fpr": 0.010}, "fpr vs champion"),
])
def test_gate_refuses(metrics, champion, failed):
    d = gate.decide(metrics, champion)
    assert not d["passed"]
    assert [c["check"] for c in d["checks"] if not c["ok"]] == [failed]
    assert "REFUSED" in gate.summary(d)


def test_gate_refuses_if_the_champion_could_not_be_evaluated():
    d = gate.decide({"recall": 0.9, "fpr": 0.01}, None, champion_error="digest mismatch")
    assert not d["passed"] and "champion could not be evaluated" in d["reasons"][0]


def test_save_and_load_give_the_same_scores(dataset, tmp_path):
    result = train.fit(dataset)
    M.save(result.model, tmp_path)
    loaded = M.load(tmp_path)
    X = np.random.default_rng(0).normal(size=(20, len(loaded.features)))
    assert np.array_equal(loaded.scores(X), result.model.scores(X))
    assert loaded.threshold == result.model.threshold


class Payload:
    """Stands for code someone slipped into a model file."""


def test_a_model_file_with_untrusted_types_is_never_loaded(dataset, tmp_path):
    M.save(train.fit(dataset).model, tmp_path)
    sio.dump({"forest": Payload()}, tmp_path / M.MODEL_FILE)
    with pytest.raises(M.UntrustedModel, match="untrusted types"):
        M.load(tmp_path)


def test_a_model_file_with_another_estimator_is_refused(dataset, tmp_path):
    from sklearn.tree import DecisionTreeRegressor

    M.save(train.fit(dataset).model, tmp_path)
    sio.dump(DecisionTreeRegressor().fit([[0], [1]], [0, 1]), tmp_path / M.MODEL_FILE)
    with pytest.raises(M.UntrustedModel, match="not an IsolationForest"):
        M.load(tmp_path)
