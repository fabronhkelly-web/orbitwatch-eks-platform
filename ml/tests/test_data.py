"""The data job: CelesTrak's active group at most once a day, and copies of the API's cache."""

import json

import httpx
import pytest

from orbitwatch_ml import data as D

from .conftest import FIXTURES, TAKEN_AT


class Upstream:
    def __init__(self, reply):
        self.reply, self.requests = reply, []

    def __call__(self, url, headers, timeout, **_):
        self.requests.append(headers)
        self.reply.request = httpx.Request("GET", url)
        return self.reply


def test_first_run_downloads_and_records_the_check(s3, active_csv, monkeypatch):
    monkeypatch.setenv("MIN_ACTIVE_OBJECTS", "100")
    store, up = D.Store("b", s3), Upstream(httpx.Response(200, text=active_csv, headers={"Last-Modified": "x"}))
    assert D.refresh_active(store, TAKEN_AT, up) == "downloaded"
    assert "If-Modified-Since" not in up.requests[0]
    assert [s.key for s in store.list("active")] == [f"data/active/{D.stamp(TAKEN_AT)}.csv"]
    assert store.read_json(D.CHECK) == {"checked_at": int(TAKEN_AT), "last_modified": "x", "result": "downloaded"}


def test_a_second_run_the_same_day_never_contacts_celestrak(s3, active_csv, monkeypatch):
    monkeypatch.setenv("MIN_ACTIVE_OBJECTS", "100")
    store = D.Store("b", s3)
    D.refresh_active(store, TAKEN_AT, Upstream(httpx.Response(200, text=active_csv)))
    up = Upstream(httpx.Response(200, text=active_csv))
    assert D.refresh_active(store, TAKEN_AT + 23 * 3600, up) == "fresh"
    assert up.requests == []


def test_next_day_asks_with_if_modified_since_and_keeps_data_on_304(s3, active_csv, monkeypatch):
    monkeypatch.setenv("MIN_ACTIVE_OBJECTS", "100")
    store = D.Store("b", s3)
    D.refresh_active(store, TAKEN_AT, Upstream(httpx.Response(200, text=active_csv, headers={"Last-Modified": "LM"})))
    up = Upstream(httpx.Response(304))
    assert D.refresh_active(store, TAKEN_AT + 86400, up) == "not-modified"
    assert up.requests[0]["If-Modified-Since"] == "LM"
    assert len(store.list("active")) == 1


def test_a_truncated_download_never_becomes_training_data(s3, active_csv):
    store = D.Store("b", s3)
    short = "\n".join(active_csv.splitlines()[:20])
    with pytest.raises(ValueError, match="expected at least"):
        D.refresh_active(store, TAKEN_AT, Upstream(httpx.Response(200, text=short)))
    assert store.list("active") == [] and store.read_json(D.CHECK) is None


def test_stations_are_copied_once_per_refresh(s3):
    store = D.Store("b", s3)
    text = "# refreshed_at: 1797790000\n" + (FIXTURES / "tiny-stations.tle").read_text()
    assert D.copy_stations(store, text) == "copied"
    assert D.copy_stations(store, text) == "unchanged"
    assert D.copy_stations(store, "") == "empty"
    assert len(store.list("stations")) == 1


def test_load_merges_snapshots_newest_element_set_wins(store):
    ds = D.load(store)
    assert ds.taken_at == TAKEN_AT
    assert len(ds.current) == 157 + 3  # the fixture's stations are test objects of their own
    assert {s.kind for s in ds.snapshots} == {"active", "stations"}


def test_load_without_data_says_what_to_do(s3):
    with pytest.raises(LookupError, match="orbitwatch-ml-data"):
        D.load(D.Store("b", s3))


def test_check_file_is_not_a_snapshot(store):
    store.write(D.CHECK, json.dumps({"checked_at": 1}))
    assert all(s.key.endswith(".csv") for s in store.list("active"))
