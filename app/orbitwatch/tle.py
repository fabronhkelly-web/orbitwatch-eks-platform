"""TLE text format: checksums, validation and the header that says when the data was fetched.

Shared by the API (reads the cache) and the refresh job (writes it). Standard library only,
so the refresh job stays small.
"""

from __future__ import annotations

REFRESHED = "# refreshed_at: "  # Unix time of the last successful check with CelesTrak
LAST_MODIFIED = "# last_modified: "  # CelesTrak's Last-Modified header, if it sent one


def checksum_ok(line: str) -> bool:
    """Column 69 is the sum of all digits before it, counting '-' as 1, modulo 10."""
    if len(line) != 69 or not line[68].isdigit():
        return False
    total = sum(int(c) if c.isdigit() else c == "-" for c in line[:68])
    return total % 10 == int(line[68])


def validate(text: str, min_satellites: int = 1) -> list[str]:
    """Return the clean lines of a 3-line TLE file, or raise ValueError. One bad line rejects
    the whole file: a truncated download must never replace good data."""
    lines = [ln.rstrip() for ln in text.splitlines() if ln.strip() and not ln.startswith("#")]
    if len(lines) % 3:
        raise ValueError(f"{len(lines)} lines is not a whole number of satellites")
    for i in range(0, len(lines), 3):
        name, l1, l2 = lines[i:i + 3]
        if not (l1.startswith("1 ") and l2.startswith("2 ") and l1[2:7] == l2[2:7]):
            raise ValueError(f"malformed element set at line {i + 1}")
        if not (checksum_ok(l1) and checksum_ok(l2)):
            raise ValueError(f"checksum error in {name.strip()[:24]!r}")
    if len(lines) // 3 < min_satellites:
        raise ValueError(f"only {len(lines) // 3} satellites, expected at least {min_satellites}")
    return lines


def read_header(text: str, prefix: str) -> str | None:
    for line in text.splitlines():
        if line.startswith(prefix):
            return line[len(prefix):].strip() or None
    return None


def refreshed_at(text: str) -> float | None:
    try:
        return float(read_header(text, REFRESHED) or "")
    except ValueError:
        return None


def render(lines: list[str], now: float, last_modified: str | None = None) -> str:
    header = [f"{REFRESHED}{int(now)}"]
    if last_modified:
        header.append(f"{LAST_MODIFIED}{last_modified}")
    return "\n".join(header + lines) + "\n"
