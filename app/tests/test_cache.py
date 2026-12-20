"""The TLE cache: reading it in the API, writing it in the refresh job. No network."""

import json
import logging
import time
from pathlib import Path

import httpx
import pytest
from fastapi.testclient import TestClient

from orbitwatch import logs, refresh, tle
from orbitwatch.catalog import Catalog
from orbitwatch.main import app, catalog


def line(body: str) -> str:
    """Append the correct checksum to 68 columns of a TLE line."""
    return body + str(sum(int(c) if c.isdigit() else c == "-" for c in body) % 10)


def tle_lines(count: int) -> list[str]:
    out = []
    for n in range(91001, 91001 + count):
        out += [f"TEST-{n}",
                line(f"1 {n}U 98067A   26340.50000000  .00016717  00000-0  10270-3 0  999"),
                line(f"2 {n}  51.6416 247.4627 0006703 130.5360 325.0288 15.7212539112345")]
    return out


class FakeCache:
    def __init__(self, text=""):
        self.text, self.writes = text, 0

    def read(self):
        return self.text

    def write(self, text):
        self.text, self.writes = text, self.writes + 1


@pytest.fixture
def upstream(monkeypatch):
    """Answers instead of CelesTrak and records the requests."""
    state = {"reply": httpx.Response(200, text="\r\n".join(tle_lines(11))), "requests": []}

    def get(url, headers, **_kwargs):
        state["requests"].append(headers)
        if isinstance(state["reply"], Exception):
            raise state["reply"]
        state["reply"].request = httpx.Request("GET", url)
        return state["reply"]

    monkeypatch.setattr(refresh.httpx, "get", get)
    return state


# --- the API reads the file -----------------------------------------------------
def test_file_source_and_age(tmp_path):
    path = tmp_path / "stations.tle"
    path.write_text(tle.render(tle_lines(11), time.time() - 600))
    cat = Catalog(str(path))
    assert cat.reload() is True
    assert (cat.size, cat.source) == (11, "celestrak-cache")
    assert 600 <= cat.age_seconds < 610


def test_missing_file_serves_the_sample_then_picks_up_the_cache(tmp_path):
    path = tmp_path / "stations.tle"
    cat = Catalog(str(path))
    assert cat.reload() is False
    assert (cat.source, cat.age_seconds) == ("sample", None)
    path.write_text(tle.render(tle_lines(11), time.time()))
    assert cat.reload() is True
    assert cat.source == "celestrak-cache"


def test_broken_or_deleted_file_keeps_the_last_good_data(tmp_path):
    path = tmp_path / "stations.tle"
    path.write_text(tle.render(tle_lines(11), time.time()))
    cat = Catalog(str(path))
    cat.reload()
    path.write_text("No GP data found")
    assert cat.reload() is False
    path.unlink()
    assert cat.reload() is False
    assert (cat.size, cat.source) == (11, "celestrak-cache")


def test_stale_data_is_still_served_and_reported(tmp_path, monkeypatch):
    path = tmp_path / "stations.tle"
    path.write_text(tle.render(tle_lines(11), time.time() - 7 * 3600))
    old = Catalog(str(path))
    old.reload()
    for name in ("_sats", "source", "refreshed_at"):
        monkeypatch.setattr(catalog, name, getattr(old, name))
    client = TestClient(app)  # without "with": no startup, so the patched catalog stays
    ready = client.get("/readyz")
    assert ready.status_code == 200
    assert ready.json()["source"] == "celestrak-cache"
    assert ready.json()["catalog_age_seconds"] >= 7 * 3600
    metrics = client.get("/metrics").text
    age = next(ln for ln in metrics.splitlines() if ln.startswith("orbitwatch_catalog_age_seconds "))
    assert float(age.split()[1]) > 6 * 3600  # what the staleness alert looks at
    assert 'orbitwatch_catalog_source{source="celestrak-cache"} 1.0' in metrics


def test_the_api_has_no_http_client():
    package = Path(refresh.__file__).parent
    for name in ("main.py", "catalog.py", "tle.py"):
        source = (package / name).read_text(encoding="utf8")
        assert "httpx" not in source and "celestrak.org" not in source


# --- the job writes it ------------------------------------------------------------
def test_refresh_writes_a_valid_download(upstream):
    cache = FakeCache()
    assert refresh.refresh(cache, now=1_000_000) == "refreshed"
    assert tle.refreshed_at(cache.text) == 1_000_000
    assert len(tle.validate(cache.text)) == 33
    assert upstream["requests"][0]["User-Agent"].startswith("orbitwatch-tle-refresh/")
    assert "If-Modified-Since" not in upstream["requests"][0]


def test_refresh_leaves_celestrak_alone_while_the_cache_is_fresh(upstream):
    cache = FakeCache(tle.render(tle_lines(11), 1_000_000))
    assert refresh.refresh(cache, now=1_000_000 + 3600) == "fresh"
    assert upstream["requests"] == [] and cache.writes == 0


def test_not_modified_renews_the_age_and_keeps_the_data(upstream):
    cache = FakeCache(tle.render(tle_lines(11), 1_000_000, "Mon, 12 Jan 1970 00:00:00 GMT"))
    upstream["reply"] = httpx.Response(304)
    assert refresh.refresh(cache, now=1_007_200) == "not-modified"
    assert upstream["requests"][0]["If-Modified-Since"] == "Mon, 12 Jan 1970 00:00:00 GMT"
    assert tle.refreshed_at(cache.text) == 1_007_200
    assert len(tle.validate(cache.text)) == 33


@pytest.mark.parametrize("reply", [
    httpx.Response(403, text="blocked"),
    httpx.Response(200, text="No GP data found"),
    httpx.Response(200, text="\n".join(tle_lines(11)[:-1])),  # truncated
    httpx.Response(200, text="\n".join(tle_lines(11)).replace("51.6416", "51.6417", 1)),  # checksum
    httpx.Response(200, text="\n".join(tle_lines(2))),  # suspiciously few
    httpx.ConnectError("unreachable"),
])
def test_a_bad_download_never_replaces_good_data(upstream, reply):
    cache = FakeCache(tle.render(tle_lines(11), 1_000_000))
    upstream["reply"] = reply
    with pytest.raises((httpx.HTTPError, ValueError)):
        refresh.refresh(cache, now=1_007_200)
    assert cache.writes == 0


def test_exit_codes(monkeypatch):
    monkeypatch.setattr(refresh.logs, "setup", lambda: None)
    monkeypatch.setattr(refresh, "ConfigMap", lambda: (_ for _ in ()).throw(OSError("no cluster")))
    monkeypatch.setattr(refresh.sys, "argv", ["refresh"])
    assert refresh.main() == 1
    monkeypatch.setattr(refresh.sys, "argv", ["refresh", "--best-effort"])
    assert refresh.main() == 0


# --- logs ---------------------------------------------------------------------------
def request_logs(caplog):
    return [r for r in caplog.records if r.getMessage() == "request"]


def test_request_log_is_json_with_the_request_id(caplog):
    caplog.set_level("INFO")
    reply = TestClient(app).get("/satellites", headers={"X-Request-ID": "abc-123"})
    assert reply.headers["X-Request-ID"] == "abc-123"
    entry = json.loads(logs.JsonFormatter().format(request_logs(caplog)[-1]))
    assert entry["request_id"] == "abc-123"
    assert (entry["method"], entry["route"], entry["status"]) == ("GET", "/satellites", 200)
    assert entry["duration_ms"] >= 0


def test_hostile_request_id_is_replaced_and_probes_are_not_logged(caplog):
    caplog.set_level("INFO")
    client = TestClient(app)
    assert client.get("/", headers={"X-Request-ID": 'x" injected'}).headers["X-Request-ID"].isalnum()
    count = len(request_logs(caplog))
    client.get("/healthz")
    assert len(request_logs(caplog)) == count


def test_a_crash_is_counted_and_logged_as_500(monkeypatch, caplog):
    caplog.set_level(logging.ERROR)
    monkeypatch.setattr(catalog, "list", lambda: 1 / 0)
    reply = TestClient(app).get("/satellites")
    assert reply.status_code == 500 and "ZeroDivision" not in reply.text
    assert 'route="/satellites",status="500"' in TestClient(app).get("/metrics").text
    assert any(r.exc_info for r in caplog.records)
