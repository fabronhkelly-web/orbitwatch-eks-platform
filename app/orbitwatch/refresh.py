"""Download the TLE catalog once for the whole cluster: python -m orbitwatch.refresh [--best-effort]

Runs as a CronJob every 2 hours, and once after each Argo CD sync. CelesTrak blocks clients
that download the same data more than once per 2-hour update, so a run that finds a cache
younger than MIN_AGE_SECONDS stops without contacting it. The ConfigMap changes only if
every line of the download is valid.

Exit code: 0 refreshed, not modified or still fresh; 1 failed, and the old cache stays.
--best-effort always exits 0: CelesTrak being down must not fail a deployment.

A failure is logged as one JSON line that names the call that failed (stage), the host, the
seconds it took and the exception class. On 2026-12-20 a timeout could not be traced to one
call, because the log had none of that (docs/postmortems/2026-12-20-tle-refresh-timeout.md).
"""

from __future__ import annotations

import logging
import os
import ssl
import sys
import time
from contextlib import contextmanager
from email.utils import formatdate
from pathlib import Path

import httpx

from . import logs, tle

LOG = logging.getLogger("orbitwatch.refresh")

URL = "https://celestrak.org/NORAD/elements/gp.php?GROUP=stations&FORMAT=tle"
USER_AGENT = "orbitwatch-tle-refresh/1.0 (one cached download every 2 hours)"
KEY = "stations.tle"
SERVICE_ACCOUNT = Path("/var/run/secrets/kubernetes.io/serviceaccount")

# A successful run has taken 29 s in total. Wait long, try once: repeated downloads get an
# address blocked. activeDeadlineSeconds in the chart (_tle-refresh.tpl) must stay above the
# sum of all the timeouts here, or Kubernetes kills the job before it can log what went wrong.
CELESTRAK_TIMEOUT = httpx.Timeout(90.0, connect=10.0)
KUBERNETES_TIMEOUT = 15.0


@contextmanager
def call(stage: str, host: str):
    """Attach to any exception which call failed and how long it took."""
    start = time.monotonic()
    try:
        yield
    except Exception as err:
        err.call = {"stage": stage, "host": host, "elapsed_seconds": round(time.monotonic() - start, 1)}
        raise


class ConfigMap:
    """The one ConfigMap this job may read and patch (see tle-refresh-cronjob.yaml)."""

    def __init__(self):
        namespace = (SERVICE_ACCOUNT / "namespace").read_text().strip()
        host, port = os.environ["KUBERNETES_SERVICE_HOST"], os.environ.get("KUBERNETES_SERVICE_PORT", "443")
        self.host = host
        self.path = f"/api/v1/namespaces/{namespace}/configmaps/{os.environ.get('TLE_CONFIGMAP', 'orbitwatch-tle')}"
        self.client = httpx.Client(
            base_url=f"https://{host}:{port}",
            headers={"Authorization": f"Bearer {(SERVICE_ACCOUNT / 'token').read_text().strip()}"},
            verify=ssl.create_default_context(cafile=str(SERVICE_ACCOUNT / "ca.crt")),
            timeout=KUBERNETES_TIMEOUT,
        )

    def read(self) -> str:
        with call("kubernetes-api", self.host):
            resp = self.client.get(self.path)
            resp.raise_for_status()
        return (resp.json().get("data") or {}).get(KEY, "")

    def write(self, text: str) -> None:
        with call("kubernetes-api", self.host):
            resp = self.client.patch(self.path, json={"data": {KEY: text}},
                                     headers={"Content-Type": "application/merge-patch+json"})
            resp.raise_for_status()


def refresh(cache, now: float | None = None) -> str:
    """Returns what happened: fresh, not-modified or refreshed. Raises if it failed."""
    now = time.time() if now is None else now
    current = cache.read()
    previous = tle.refreshed_at(current) if current else None
    if previous and now - previous < int(os.environ.get("MIN_AGE_SECONDS", "6600")):
        LOG.info("cache is still fresh, CelesTrak not contacted",
                 extra={"fields": {"result": "fresh", "age_seconds": int(now - previous)}})
        return "fresh"

    headers = {"User-Agent": USER_AGENT}
    if previous:
        headers["If-Modified-Since"] = (tle.read_header(current, tle.LAST_MODIFIED)
                                        or formatdate(previous, usegmt=True))
    url = os.environ.get("TLE_URL", URL)
    host = httpx.URL(url).host
    start = time.monotonic()
    with call("celestrak", host):
        resp = httpx.get(url, headers=headers, timeout=CELESTRAK_TIMEOUT, follow_redirects=True)
        not_modified = resp.status_code == 304 and previous
        if not not_modified:
            resp.raise_for_status()
    seconds = round(time.monotonic() - start, 1)
    with call("validate", host):
        if not_modified:
            lines, modified, result = tle.validate(current), tle.read_header(current, tle.LAST_MODIFIED), "not-modified"
        else:
            lines = tle.validate(resp.text, int(os.environ.get("MIN_SATELLITES", "5")))
            modified, result = resp.headers.get("Last-Modified"), "refreshed"
    cache.write(tle.render(lines, now, modified))
    LOG.info("cache updated", extra={"fields": {"result": result, "satellites": len(lines) // 3,
                                                "upstream_status": resp.status_code, "upstream_seconds": seconds}})
    return result


def main() -> int:
    logs.setup()
    try:
        refresh(ConfigMap())
    except Exception as err:  # noqa: BLE001 - one log line, then the exit code
        where = getattr(err, "call", {"stage": "startup"})
        LOG.error("refresh failed, the old cache stays",
                  extra={"fields": {"result": "failed", **where, "exception": type(err).__name__,
                                    "error": f"{type(err).__name__}: {err}"[:300]}})
        return 0 if "--best-effort" in sys.argv[1:] else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
