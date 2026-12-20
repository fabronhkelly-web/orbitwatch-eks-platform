"""Measure what users get through the load balancer during a release.

  run <https-url> <samples-file>              request it in a loop until stopped, one line each
  report <samples-file> <weights-file> <new>  share of requests answered by release <new>, per ALB weight

Sample line: <epoch> <http-status or ERR> <release>. Weight line: <epoch> <canary weight>.
"""

import http.client
import json
import sys
import threading
import time
from collections import Counter
from urllib.parse import urlsplit

WORKERS = 4
PAUSE = 0.2  # per worker: about 15 requests/s in total
EDGE_START, EDGE_END = 3, 8  # seconds ignored around a weight change (it is polled, not instant)


def run(url: str, path: str) -> None:
    host = urlsplit(url).netloc
    lock = threading.Lock()

    def worker() -> None:
        conn = None
        while True:
            try:
                conn = conn or http.client.HTTPSConnection(host, timeout=10)
                conn.request("GET", "/")
                reply = conn.getresponse()
                body = reply.read()
                status = str(reply.status)
                release = json.loads(body).get("release", "-") if reply.status == 200 else "-"
            except (OSError, http.client.HTTPException, ValueError) as err:
                status, release, conn = "ERR", type(err).__name__, None
            with lock:
                out.write(f"{time.time():.2f} {status} {release}\n")
                out.flush()
            time.sleep(PAUSE)

    with open(path, "w", encoding="utf8") as out:
        for _ in range(WORKERS):
            threading.Thread(target=worker, daemon=True).start()
        while True:
            time.sleep(1)


def report(samples_path: str, weights_path: str, new: str) -> None:
    with open(samples_path, encoding="utf8") as f:
        rows = [line.split() for line in f]
    samples = [(float(r[0]), r[1], r[2]) for r in rows if len(r) == 3]
    with open(weights_path, encoding="utf8") as f:
        weights = [(float(a), int(b)) for a, b in (line.split() for line in f)]
    print(f"{'ALB canary weight':>18} {'requests':>9} {'to ' + new:>10} {'measured':>9}")
    for i, (start, weight) in enumerate(weights):
        end = weights[i + 1][0] if i + 1 < len(weights) else samples[-1][0] + EDGE_END
        part = [s for s in samples if start + EDGE_START <= s[0] <= end - EDGE_END and s[1] == "200"]
        hits = sum(s[2] == new for s in part)
        if part:
            print(f"{weight:>17}% {len(part):>9} {hits:>10} {100 * hits / len(part):>8.1f}%")
    codes = Counter(s[1] if s[1] != "ERR" else f"ERR({s[2]})" for s in samples)
    bad = sum(n for code, n in codes.items() if code != "200")
    print(f"whole release: {len(samples)} requests, {bad} failed ({100 * bad / len(samples):.2f}%)  {dict(codes)}")


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "run":
        run(sys.argv[2], sys.argv[3])
    elif len(sys.argv) == 5 and sys.argv[1] == "report":
        report(*sys.argv[2:])
    else:
        sys.exit(__doc__)
