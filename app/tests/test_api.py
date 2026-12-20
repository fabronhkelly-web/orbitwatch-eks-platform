"""Unit tests. They use the bundled synthetic TLEs and never touch the network."""

import os
import time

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


@pytest.fixture
def key_file(tmp_path, monkeypatch):
    path = tmp_path / "admin-key"
    path.write_text("first-key\n")
    monkeypatch.setenv("ADMIN_KEY_FILE", str(path))
    return path


def refresh_status(client, key=None):
    return client.post("/admin/refresh", headers={"X-API-Key": key} if key else {}).status_code


def test_admin_refresh_with_the_right_key(client, key_file, monkeypatch):
    calls = []
    monkeypatch.setattr(catalog, "refresh", lambda: calls.append(1) or True)
    monkeypatch.setattr(catalog, "last_attempt", 0.0)
    reply = client.post("/admin/refresh", headers={"X-API-Key": "first-key"})
    assert reply.status_code == 200
    assert reply.json()["refreshed"] is True
    assert calls == [1]


def test_admin_refresh_downloads_at_most_once_a_minute(client, key_file, monkeypatch):
    monkeypatch.setattr(catalog, "refresh", lambda: pytest.fail("downloaded again"))
    monkeypatch.setattr(catalog, "last_attempt", time.time())
    reply = client.post("/admin/refresh", headers={"X-API-Key": "first-key"})
    assert reply.status_code == 200
    assert reply.json()["refreshed"] is False


def test_failed_downloads_are_rate_limited_too(client, key_file, monkeypatch):
    calls = []

    def failing_get(*_args, **_kwargs):
        calls.append(1)
        raise OSError("unreachable")

    monkeypatch.setattr("orbitwatch.catalog.httpx.get", failing_get)
    monkeypatch.setattr(catalog, "url", "https://tle.invalid")
    monkeypatch.setattr(catalog, "last_attempt", 0.0)
    for _ in range(3):
        assert refresh_status(client, "first-key") == 200
    assert calls == [1]


def test_admin_refresh_refuses_a_wrong_or_missing_key(client, key_file):
    assert refresh_status(client, "wrong") == 401
    assert refresh_status(client) == 401


def test_admin_key_rotates_without_a_restart(client, key_file):
    assert refresh_status(client, "first-key") == 200
    key_file.write_text("second-key")
    assert refresh_status(client, "first-key") == 401
    assert refresh_status(client, "second-key") == 200


def test_admin_refresh_is_503_without_a_key_file(client, key_file):
    key_file.write_text("")
    assert refresh_status(client, "first-key") == 503  # empty file: nobody gets in
    key_file.unlink()
    assert refresh_status(client, "first-key") == 503


def test_admin_key_is_never_logged(client, key_file, caplog):
    caplog.set_level("DEBUG")
    refresh_status(client, "first-key")
    refresh_status(client, "guessed-key")
    assert "first-key" not in caplog.text
    assert "guessed-key" not in caplog.text
