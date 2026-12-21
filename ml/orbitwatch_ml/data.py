"""Training data: snapshots of CelesTrak element sets in S3 (KMS, versioned).

  data/active/<UTC time>.csv     the `active` group, about 17,000 objects. Downloaded at most
                                 once a day, with If-Modified-Since. CelesTrak blocks clients
                                 that ask more often, so this never runs from a request path
  data/stations/<UTC time>.tle   a copy of the API's own 2-hourly cache (the orbitwatch-tle
                                 ConfigMap). Not downloaded again: one download per update is
                                 the agreement with CelesTrak, and the API's job already made it
  data/active/_last_check.json   when CelesTrak was last asked, and its Last-Modified header

Run as the CronJob orbitwatch-ml-data, every 2 hours, 10 minutes after the API's refresh:
  python -m orbitwatch_ml.data      exit 0 if both steps worked or had nothing to do
"""

from __future__ import annotations

import json
import logging
import os
import ssl
import sys
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from email.utils import formatdate
from pathlib import Path

from . import elements, logs
from . import features as F

LOG = logging.getLogger("orbitwatch_ml.data")

PREFIX = "data"
ACTIVE_URL = "https://celestrak.org/NORAD/elements/gp.php?GROUP=active&FORMAT=csv"
USER_AGENT = "orbitwatch-ml-data/1.0 (the active group, at most once a day)"
ACTIVE_MIN_INTERVAL = 24 * 3600
MIN_ACTIVE_OBJECTS = 5000  # a truncated download must never become training data
STATIONS_HISTORY = 24 * 3600
CHECK = f"{PREFIX}/active/_last_check.json"
SERVICE_ACCOUNT = Path("/var/run/secrets/kubernetes.io/serviceaccount")


@dataclass(frozen=True)
class Snapshot:
    key: str
    taken_at: float
    size: int

    @property
    def kind(self) -> str:
        return self.key.split("/")[1]


def stamp(t: float) -> str:
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def parse_stamp(text: str) -> float:
    return datetime.strptime(text, "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc).timestamp()


class Store:
    """The data/ prefix of the ML bucket. client: a boto3 S3 client (or a fake in tests)."""

    def __init__(self, bucket: str, client=None):
        if client is None:
            import boto3
            client = boto3.client("s3")
        self.bucket, self.s3 = bucket, client

    def list(self, kind: str) -> list[Snapshot]:
        out, token = [], None
        while True:
            args = {"Bucket": self.bucket, "Prefix": f"{PREFIX}/{kind}/"}
            if token:
                args["ContinuationToken"] = token
            page = self.s3.list_objects_v2(**args)
            for obj in page.get("Contents", []):
                name = obj["Key"].rsplit("/", 1)[-1]
                try:
                    out.append(Snapshot(obj["Key"], parse_stamp(name.split(".")[0]), obj["Size"]))
                except ValueError:
                    continue  # _last_check.json and anything else that isn't a snapshot
            if not page.get("IsTruncated"):
                return sorted(out, key=lambda s: s.taken_at)
            token = page["NextContinuationToken"]

    def read(self, key: str) -> str:
        return self.s3.get_object(Bucket=self.bucket, Key=key)["Body"].read().decode()

    def write(self, key: str, text: str, content_type: str = "text/plain") -> None:
        self.s3.put_object(Bucket=self.bucket, Key=key, Body=text.encode(), ContentType=content_type)

    def read_json(self, key: str) -> dict | None:
        try:
            return json.loads(self.read(key))
        except Exception:  # noqa: BLE001 - missing or unreadable: treat as never checked
            return None


# --- what training and the scorer read ------------------------------------------------
@dataclass
class Dataset:
    current: list[elements.ElementSet]  # one element set per object, the newest
    previous: dict[int, elements.ElementSet]  # an older element set per object, where there is one
    taken_at: float  # when the newest active snapshot was downloaded
    snapshots: list[Snapshot]


def load(store: Store) -> Dataset:
    """The newest active snapshot, the one before it, and the stations copies of the last 24 h.
    The current element set of an object is its newest one across all of them."""
    active = store.list("active")
    if not active:
        raise LookupError("no active snapshot in S3 yet: run the orbitwatch-ml-data job")
    newest = active[-1]
    used = active[-2:] + [s for s in store.list("stations") if s.taken_at >= newest.taken_at - STATIONS_HISTORY]
    every = []
    for snap in used:
        every += elements.parse(store.read(snap.key), "csv" if snap.key.endswith(".csv") else "tle")
    current = F.latest(every)
    return Dataset(current, F.previous_sets(current, every), newest.taken_at, used)


# --- the CronJob -----------------------------------------------------------------------
def refresh_active(store: Store, now: float | None = None, get=None) -> str:
    """Returns fresh (asked less than a day ago), not-modified or downloaded. Raises if it failed."""
    now = time.time() if now is None else now
    last = store.read_json(CHECK) or {}
    if now - float(last.get("checked_at", 0)) < ACTIVE_MIN_INTERVAL:
        LOG.info("active group checked less than a day ago, CelesTrak not contacted",
                 extra={"fields": {"result": "fresh", "age_seconds": int(now - float(last["checked_at"]))}})
        return "fresh"
    if get is None:
        import httpx
        get = httpx.get
    headers = {"User-Agent": USER_AGENT}
    if last.get("checked_at"):
        headers["If-Modified-Since"] = last.get("last_modified") or formatdate(float(last["checked_at"]), usegmt=True)
    start = time.monotonic()
    resp = get(os.environ.get("ACTIVE_URL", ACTIVE_URL), headers=headers, timeout=120.0, follow_redirects=True)
    seconds = round(time.monotonic() - start, 1)
    if resp.status_code == 304 and last.get("checked_at"):
        result, count, key = "not-modified", None, None
    else:
        resp.raise_for_status()
        count = len(elements.parse_csv(resp.text))
        if count < int(os.environ.get("MIN_ACTIVE_OBJECTS", MIN_ACTIVE_OBJECTS)):
            raise ValueError(f"only {count} valid element sets in the download, expected at least {MIN_ACTIVE_OBJECTS}")
        key = f"{PREFIX}/active/{stamp(now)}.csv"
        store.write(key, resp.text, "text/csv")
        result = "downloaded"
    store.write(CHECK, json.dumps({"checked_at": int(now), "last_modified": resp.headers.get("Last-Modified")
                                   or last.get("last_modified"), "result": result}), "application/json")
    LOG.info("active group checked", extra={"fields": {"result": result, "objects": count, "key": key,
                                                       "upstream_status": resp.status_code,
                                                       "upstream_seconds": seconds}})
    return result


def read_stations_configmap() -> str:
    """The API's cache, through the Kubernetes API (Role: get on that one ConfigMap)."""
    import httpx
    host, port = os.environ["KUBERNETES_SERVICE_HOST"], os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    namespace = (SERVICE_ACCOUNT / "namespace").read_text().strip()
    name = os.environ.get("TLE_CONFIGMAP", "orbitwatch-tle")
    resp = httpx.get(f"https://{host}:{port}/api/v1/namespaces/{namespace}/configmaps/{name}",
                     headers={"Authorization": f"Bearer {(SERVICE_ACCOUNT / 'token').read_text().strip()}"},
                     verify=ssl.create_default_context(cafile=str(SERVICE_ACCOUNT / "ca.crt")), timeout=15.0)
    resp.raise_for_status()
    return (resp.json().get("data") or {}).get("stations.tle", "")


def copy_stations(store: Store, text: str) -> str:
    """Returns copied, unchanged or empty. The cache says when CelesTrak last confirmed it."""
    refreshed = next((ln.split(":", 1)[1].strip() for ln in text.splitlines() if ln.startswith("# refreshed_at:")), "")
    if not refreshed or not elements.parse_tle(text):
        LOG.info("the API's cache is empty, nothing to copy", extra={"fields": {"result": "empty"}})
        return "empty"
    taken_at = float(refreshed)
    if any(s.taken_at == taken_at for s in store.list("stations")):
        LOG.info("stations already copied", extra={"fields": {"result": "unchanged", "refreshed_at": int(taken_at)}})
        return "unchanged"
    key = f"{PREFIX}/stations/{stamp(taken_at)}.tle"
    store.write(key, text)
    LOG.info("stations copied", extra={"fields": {"result": "copied", "key": key,
                                                  "objects": len(elements.parse_tle(text))}})
    return "copied"


def main() -> int:
    logs.setup()
    store, failed = Store(os.environ["ML_BUCKET"]), False
    for stage, step in (("stations", lambda: copy_stations(store, read_stations_configmap())),
                        ("active", lambda: refresh_active(store))):
        try:
            step()
        except Exception as err:  # noqa: BLE001 - log the stage, try the other one, then fail
            failed = True
            LOG.error("data step failed", extra={"fields": {"result": "failed", "stage": stage,
                                                            "exception": type(err).__name__, "error": str(err)[:300]}})
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
