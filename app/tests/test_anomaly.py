"""The API never fails because of the model: slow, down or broken scorer, the position is served."""

import os

os.environ["TLE_FILE"] = ""

import time  # noqa: E402

import httpx  # noqa: E402
import pytest  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402
from prometheus_client import REGISTRY  # noqa: E402

from orbitwatch import anomaly, main  # noqa: E402

GOOD = {"norad_id": 90001, "score": 0.42, "flagged": False, "threshold": 0.6, "model_version": "3", "name": "x"}


def lookups(result):
    return REGISTRY.get_sample_value("orbitwatch_anomaly_lookups_total", {"result": result}) or 0


class Scorer:
    """A transport that answers like orbitwatch-anomaly, or doesn't."""

    def __init__(self, mode="ok"):
        self.mode, self.calls = mode, 0

    def __call__(self, request):
        self.calls += 1
        if self.mode == "down":
            raise httpx.ConnectError("connection refused", request=request)
        if self.mode == "slow":
            raise httpx.ReadTimeout("timed out", request=request)  # what 150 ms of silence becomes
        if self.mode == "not-ready":
            return httpx.Response(503, json={"detail": "no verified model loaded"})
        if self.mode == "unknown":
            return httpx.Response(404, json={"detail": "not in the catalog"})
        return httpx.Response(200, json=GOOD)


@pytest.fixture
def scorer(monkeypatch):
    fake = Scorer()
    monkeypatch.setattr(main, "scorer", anomaly.Client("http://orbitwatch-anomaly", httpx.MockTransport(fake)))
    return fake


@pytest.fixture
def client():
    with TestClient(main.app) as c:
        yield c


def test_position_has_the_anomaly_score(client, scorer):
    body = client.get("/satellites/90001/position").json()
    assert body["latitude_deg"] is not None
    assert body["anomaly"] == {"status": "ok", "score": 0.42, "flagged": False, "threshold": 0.6, "model_version": "3"}


def test_the_score_is_cached_for_a_minute(client, scorer):
    before = lookups("cached")
    for _ in range(5):
        client.get("/satellites/90001/position")
    assert scorer.calls == 1 and lookups("cached") == before + 4


@pytest.mark.parametrize("mode", ["down", "slow", "not-ready"])
def test_scorer_trouble_never_fails_the_api(client, scorer, mode):
    scorer.mode = mode
    r = client.get("/satellites/90002/position")
    assert r.status_code == 200
    assert r.json()["anomaly"] == {"status": "unavailable"} and r.json()["altitude_km"] > 0


def test_after_a_failure_the_breaker_skips_the_scorer(client, scorer, monkeypatch):
    scorer.mode = "down"
    client.get("/satellites/90001/position")
    skipped = lookups("skipped")
    for _ in range(3):
        assert client.get("/satellites/90002/position").json()["anomaly"]["status"] == "unavailable"
    assert scorer.calls == 1 and lookups("skipped") == skipped + 3
    # 30 s later it tries again
    later = time.monotonic() + anomaly.BREAKER_SECONDS + 1
    monkeypatch.setattr(anomaly.time, "monotonic", lambda: later)
    scorer.mode = "ok"
    assert client.get("/satellites/90002/position").json()["anomaly"]["status"] == "ok"


def test_unknown_to_the_scorer_is_said_so(client, scorer):
    scorer.mode = "unknown"
    assert client.get("/satellites/90003/position").json()["anomaly"] == {"status": "not-in-catalog"}


def test_no_scorer_configured(client, monkeypatch):
    monkeypatch.setattr(main, "scorer", anomaly.Client(""))
    assert client.get("/satellites/90001/position").json()["anomaly"] == {"status": "unavailable"}


def test_the_timeout_is_short():
    assert anomaly.TIMEOUT.read == 0.15 and anomaly.TIMEOUT.connect == 0.15
