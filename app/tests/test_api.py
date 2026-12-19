"""Unit tests. They use the bundled synthetic TLEs and never touch the network."""

import os

os.environ["TLE_URL"] = ""  # no download: load data/sample.tle

from datetime import datetime, timezone  # noqa: E402

import pytest  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from orbitwatch import RELEASE  # noqa: E402
from orbitwatch.catalog import parse_tle_text  # noqa: E402
from orbitwatch.main import app, catalog  # noqa: E402

EPOCH = "2026-12-06T12:00:00Z"  # the sample TLEs' epoch (day 340 of 2026)


@pytest.fixture(scope="module")
def client():
    with TestClient(app) as c:
        yield c


def test_health_and_ready(client):
    assert client.get("/healthz").json() == {"status": "ok"}
    ready = client.get("/readyz").json()
    assert ready["satellites"] == 3
    assert ready["source"] == "sample"


def test_root_shows_the_release(client):
    assert client.get("/").json()["release"] == RELEASE


def test_list(client):
    ids = [s["norad_id"] for s in client.get("/satellites").json()]
    assert ids == [90001, 90002, 90003]


def test_position_is_physical(client):
    pos = client.get(f"/satellites/90001/position?at={EPOCH}").json()
    assert -90 <= pos["latitude_deg"] <= 90
    assert -180 <= pos["longitude_deg"] <= 180
    assert 300 < pos["altitude_km"] < 500  # ISS-like orbit
    # 51.6 degree inclination: latitude can never exceed it
    assert abs(pos["latitude_deg"]) <= 51.7


def test_unknown_satellite_is_404(client):
    assert client.get("/satellites/1/position").status_code == 404


def test_conjunctions_finds_the_close_pair(client):
    # A and B share almost the same orbit; C is polar and far away.
    body = client.get("/conjunctions?threshold_km=100&hours=1&step_seconds=60").json()
    pairs = {(c["satellite_a"]["norad_id"], c["satellite_b"]["norad_id"]) for c in body["conjunctions"]}
    assert (90001, 90002) in pairs
    assert all(90003 not in p for p in pairs)
    assert body["count"] == len(body["conjunctions"])


def test_conjunction_threshold_is_validated(client):
    assert client.get("/conjunctions?threshold_km=0").status_code == 422


def test_metrics_exposed(client):
    client.get("/satellites")
    text = client.get("/metrics").text
    assert "orbitwatch_http_requests_total" in text
    assert 'route="/satellites"' in text
    assert "orbitwatch_catalog_satellites 3.0" in text


def test_fault_injection(client, monkeypatch):
    monkeypatch.setenv("FAULT_ERROR_RATE", "1")
    assert client.get("/satellites").status_code == 500
    assert client.get("/healthz").status_code == 200  # probes are never faulted


def test_parser_skips_garbage():
    ts = catalog.ts
    text = "junk line\nORBITWATCH-TEST-A\n" + "\n".join(
        open(os.path.join(os.path.dirname(__file__), "..", "data", "sample.tle")).read().splitlines()[2:4])
    assert list(parse_tle_text(text, ts)) == [90001]


def test_position_at_explicit_time():
    when = datetime(2026, 12, 6, 12, tzinfo=timezone.utc)
    a = catalog.position(90001, when)
    b = catalog.position(90001, when)
    assert a == b  # deterministic for a fixed time
