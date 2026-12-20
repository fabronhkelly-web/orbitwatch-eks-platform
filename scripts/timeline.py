"""Merge the raw files timeline.sh collected into one Markdown table, sorted by UTC time.

  timeline.py <raw-dir> <start-epoch> <end-epoch> <name> <output.md>

Every source is optional: a file that is missing or unreadable is listed as such in the
output, because evidence that could not be collected has to be visible too.
Standard library only. Tests: scripts/tests/test_timeline.py
"""

from __future__ import annotations

import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

STEP = 15  # seconds between samples in the Prometheus queries (timeline.sh)
QUIET_ALERTS = {"Watchdog", "InfoInhibitor"}
ROUTINE = {"Pulling", "Pulled", "Created", "Started"}  # container noise, unless it is a warning
OTHER_NAMESPACES = {"Scheduled", "Killing", "Evicted", "FailedScheduling", "Preempted"}
KARPENTER_FIELDS = ("NodeClaim", "Node", "Pods", "reason", "command", "messageKind", "instance-type", "zone",
                    "capacity-type", "error")
SOURCES = {  # raw file -> name in the output
    "alerts.json": "Prometheus", "for_state.json": "Prometheus (ALERTS_FOR_STATE)", "alertmanager.log": "Alertmanager",
    "events.json": "Kubernetes", "rollouts.log": "Argo Rollouts", "karpenter.log": "Karpenter",
    "refresh.json": "Refresh job", "git.txt": "Git", "marks.txt": "Game day",
}


def epoch(text: str) -> float:
    """RFC 3339 to epoch. Kubernetes logs have nanoseconds, which fromisoformat can't read."""
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?(Z|[+-]\d\d:\d\d)$", text)
    if not m:
        raise ValueError(f"not a timestamp: {text[:40]!r}")
    zone = "+00:00" if m[3] == "Z" else m[3]
    return datetime.fromisoformat(m[1] + zone).timestamp() + float(m[2] or 0)


def utc(seconds: float, form: str = "%H:%M:%S") -> str:
    return datetime.fromtimestamp(seconds, timezone.utc).strftime(form)


def stamped(text: str):
    """Lines of `kubectl logs --timestamps`: (epoch, rest of the line)."""
    for line in text.splitlines():
        when, _, rest = line.partition(" ")
        try:
            yield epoch(when), rest
        except ValueError:
            continue


def logfmt(line: str, key: str) -> str:
    m = re.search(rf'(?:^|\s){key}=("(?:[^"\\]|\\.)*"|\S+)', line)
    if not m:
        return ""
    return m[1][1:-1].replace('\\"', '"') if m[1].startswith('"') else m[1]


# --- one reader per source: text -> rows of (epoch, event) ------------------------------
def alerts(text: str, start: float, end: float):
    for series in json.loads(text)["data"]["result"]:
        m = series["metric"]
        if m["alertname"] in QUIET_ALERTS:
            continue
        name = f"{m['alertname']} ({m.get('severity', '-')})"
        times = [float(t) for t, _ in series["values"]]
        spans = [[times[0], times[0]]]
        for t in times[1:]:
            if t - spans[-1][1] > 2 * STEP:
                spans.append([t, t])
            spans[-1][1] = t
        for first, last in spans:
            before = first - start < STEP
            yield first, f"{name} {m['alertstate'].upper()}" + (" (already, when this timeline starts)" if before else "")
            if m["alertstate"] == "firing":
                if end - last <= 2 * STEP:
                    yield last, f"{name} still firing when this timeline ends"
                else:
                    yield last + STEP, f"{name} RESOLVED"


def for_state(text: str, start: float, end: float):
    seen = set()
    for series in json.loads(text)["data"]["result"]:
        name = series["metric"]["alertname"]
        for _, value in series["values"]:
            since = float(value)
            if name not in QUIET_ALERTS and (name, since) not in seen and start <= since <= end:
                seen.add((name, since))
                yield since, f"{name}: condition true since this moment"


def alertmanager(text: str, *_):
    for when, line in stamped(text):
        message, level = logfmt(line, "msg"), logfmt(line, "level").upper()
        if message == "Notify success" and logfmt(line, "receiver") != "nobody":
            yield when, f"notification delivered through {logfmt(line, 'integration')}: {logfmt(line, 'alerts')}"
        elif level in ("ERROR", "WARN"):
            yield when, f"{level}: {message} {logfmt(line, 'err')}"


def events(text: str, *_):
    for e in json.loads(text)["items"]:
        obj, reason = e.get("involvedObject") or {}, e.get("reason") or ""
        kind, name = obj.get("kind") or "?", obj.get("name") or "?"  # some controllers leave them out
        namespace, warning = obj.get("namespace", ""), e.get("type") == "Warning"
        interesting = (warning or (namespace == "orbitwatch" and reason not in ROUTINE)
                       or kind in ("Node", "NodeClaim") or reason in OTHER_NAMESPACES)
        if not interesting:
            continue
        first = e.get("firstTimestamp") or e.get("eventTime") or e["metadata"]["creationTimestamp"]
        series = e.get("series") or {}
        last = series.get("lastObservedTime") or e.get("lastTimestamp") or first
        count = series.get("count") or e.get("count") or 1
        more = f" (x{count} until {utc(epoch(last))})" if count > 1 else ""
        place = f"{namespace}/" if namespace else ""
        text_ = f"{'WARNING ' if warning else ''}{reason}: {place}{kind}/{name}: {e.get('message')}{more}"
        yield epoch(first), text_


def rollouts(text: str, *_):
    for when, line in stamped(text):
        reason = logfmt(line, "event_reason")
        if reason or logfmt(line, "level") == "error":
            yield when, f"{reason or 'ERROR'}: {logfmt(line, 'msg')}"


def karpenter(text: str, *_):
    for when, line in stamped(text):
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if entry.get("level") == "DEBUG":
            continue
        fields = []
        for key in KARPENTER_FIELDS:
            value = entry.get(key)
            if value:
                fields.append(f"{key}={value.get('name', value) if isinstance(value, dict) else value}")
        level = f"{entry['level']}: " if entry.get("level") not in ("INFO", None) else ""
        yield when, f"{level}{entry.get('message', '')} {', '.join(fields)}"


def refresh(text: str, *_):
    for stream in json.loads(text)["data"]["result"]:
        for nanoseconds, line in stream["values"]:
            try:
                entry = json.loads(line)
            except ValueError:
                entry = {"msg": line}
            keys = ("result", "stage", "host", "elapsed_seconds", "upstream_seconds", "exception")
            detail = ", ".join(f"{k}={entry[k]}" for k in keys if k in entry)
            yield int(nanoseconds) / 1e9, f"{entry.get('msg', '')} ({detail})"


def plain(text: str, *_):
    """<epoch> <text>: the Git log and the game day's own marks."""
    for line in text.splitlines():
        when, _, rest = line.partition(" ")
        if rest:
            yield float(when), rest


READERS = {"alerts.json": alerts, "for_state.json": for_state, "alertmanager.log": alertmanager, "events.json": events,
           "rollouts.log": rollouts, "karpenter.log": karpenter, "refresh.json": refresh, "git.txt": plain,
           "marks.txt": plain}


# --- output -----------------------------------------------------------------------------
class Mask:
    """Hide account IDs, addresses, e-mail addresses and session names. Node names contain an IP
    address, so each gets a stable alias instead: the reader can still follow one node."""

    def __init__(self):
        self.nodes: dict[str, str] = {}

    def node(self, m: re.Match) -> str:
        return self.nodes.setdefault(m[1], f"node-{len(self.nodes) + 1}")

    def __call__(self, text: str) -> str:
        text = re.sub(r"\b(ip-\d+-\d+-\d+-\d+)(\.ec2\.internal|\.[a-z0-9-]+\.compute\.internal)?", self.node, text)
        text = re.sub(r"[\w.+-]+@[\w-]+(\.[\w-]+)+", "<email>", text)
        text = re.sub(r"(assumed-role/[^/\s\"]+/)[^\s\",}]+", r"\1<user>", text)
        text = re.sub(r"(?<!\d)\d{12}(?!\d)", "<acct>", text)
        return re.sub(r"(?<![\d.])\d{1,3}(\.\d{1,3}){3}(?![\d.]*\d)", "<ip>", text)


def build(raw: Path, start: float, end: float, name: str) -> str:
    rows, notes = [], []
    for file, source in SOURCES.items():
        path = raw / file
        if not path.exists():
            if file != "marks.txt":
                notes.append(f"{source}: **not available**")
            continue
        try:
            text = path.read_text(encoding="utf8", errors="replace")
            found = [(t, source.split(" (")[0], e) for t, e in READERS[file](text, start, end) if start <= t <= end]
        except (ValueError, KeyError, TypeError, AttributeError, IndexError) as err:
            notes.append(f"{source}: **not readable** ({type(err).__name__})")
            continue
        rows += found
        notes.append(f"{source}: {len(found)}")

    # The Rollouts controller writes each of its messages to its log and as an event
    logged = {(e.split(": ", 1)[-1], round(t / 5)) for t, s, e in rows if s == "Argo Rollouts"}

    def duplicate(t: float, source: str, event: str) -> bool:
        return source == "Kubernetes" and "/Rollout/" in event and any(
            (event.split(": ", 2)[-1], round(t / 5) + d) in logged for d in (-1, 0, 1))

    mask, lines = Mask(), []
    for t, source, event in sorted(rows, key=lambda r: r[0]):
        if duplicate(t, source, event):
            continue
        event = mask(" ".join(event.split())).replace("|", "\\|")
        lines.append(f"| {utc(t, '%m-%d %H:%M:%S')} | {source} | {event if len(event) <= 300 else event[:297] + '...'} |")
    return "\n".join([
        f"# Timeline: {name}", "",
        f"{utc(start, '%Y-%m-%d %H:%M:%S')} to {utc(end, '%Y-%m-%d %H:%M:%S')} UTC, built by scripts/timeline.sh. "
        f"Alert states are sampled every {STEP} s, so those times can be up to {STEP} s late.", "",
        "Rows per source: " + "; ".join(notes), "",
        "| UTC | Source | Event |", "|---|---|---|", *lines]) + "\n"


if __name__ == "__main__":
    if len(sys.argv) != 6:
        sys.exit(__doc__)
    table = build(Path(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3]), sys.argv[4])
    Path(sys.argv[5]).write_text(table, encoding="utf8", newline="\n")
