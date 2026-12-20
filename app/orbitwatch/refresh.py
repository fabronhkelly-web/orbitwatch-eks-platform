"""Download the TLE catalog once for the whole cluster: python -m orbitwatch.refresh [--best-effort]

Runs as a CronJob every 2 hours, and once after each Argo CD sync. CelesTrak blocks clients
that download the same data more than once per 2-hour update, so a run that finds a cache
younger than MIN_AGE_SECONDS stops without contacting it. The ConfigMap changes only if
every line of the download is valid.

Exit code: 0 refreshed, not modified or still fresh; 1 failed, and the old cache stays.
--best-effort always exits 0: CelesTrak being down must not fail a deployment.
"""

from __future__ import annotations

import logging
import os
import ssl
import sys
import time
from email.utils import formatdate
from pathlib import Path

import httpx

from . import logs, tle

LOG = logging.getLogger("orbitwatch.refresh")

URL = "https://celestrak.org/NORAD/elements/gp.php?GROUP=stations&FORMAT=tle"
USER_AGENT = "orbitwatch-tle-refresh/1.0 (one cached download every 2 hours)"
KEY = "stations.tle"
SERVICE_ACCOUNT = Path("/var/run/secrets/kubernetes.io/serviceaccount")


class ConfigMap:
    """The one ConfigMap this job may read and patch (see tle-refresh-cronjob.yaml)."""

    def __init__(self):
        namespace = (SERVICE_ACCOUNT / "namespace").read_text().strip()
        host, port = os.environ["KUBERNETES_SERVICE_HOST"], os.environ.get("KUBERNETES_SERVICE_PORT", "443")
        self.path = f"/api/v1/namespaces/{namespace}/configmaps/{os.environ.get('TLE_CONFIGMAP', 'orbitwatch-tle')}"
        self.client = httpx.Client(
            base_url=f"https://{host}:{port}",
            headers={"Authorization": f"Bearer {(SERVICE_ACCOUNT / 'token').read_text().strip()}"},
            verify=ssl.create_default_context(cafile=str(SERVICE_ACCOUNT / "ca.crt")),
            timeout=15.0,
        )

    def read(self) -> str:
        resp = self.client.get(self.path)
        resp.raise_for_status()
        return (resp.json().get("data") or {}).get(KEY, "")

    def write(self, text: str) -> None:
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
    resp = httpx.get(os.environ.get("TLE_URL", URL), headers=headers, timeout=30.0, follow_redirects=True)
    if resp.status_code == 304 and previous:
        lines, modified, result = tle.validate(current), tle.read_header(current, tle.LAST_MODIFIED), "not-modified"
    else:
        resp.raise_for_status()
        lines = tle.validate(resp.text, int(os.environ.get("MIN_SATELLITES", "5")))
        modified, result = resp.headers.get("Last-Modified"), "refreshed"
    cache.write(tle.render(lines, now, modified))
    LOG.info("cache updated", extra={"fields": {"result": result, "satellites": len(lines) // 3,
                                                "upstream_status": resp.status_code}})
    return result


def main() -> int:
    logs.setup()
    try:
        refresh(ConfigMap())
    except Exception as err:  # noqa: BLE001 - one log line, then the exit code
        LOG.error("refresh failed, the old cache stays",
                  extra={"fields": {"result": "failed", "error": f"{type(err).__name__}: {err}"[:300]}})
        return 0 if "--best-effort" in sys.argv[1:] else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
