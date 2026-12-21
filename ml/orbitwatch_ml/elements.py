"""Element sets from CelesTrak: OMM CSV (the `active` group) and three-line TLE text (the
`stations` group the API already caches). Both become the same record.

CSV is used for `active` because the TLE format has only five digits for the catalog number,
and new objects will pass 99999; OMM has no such limit.
"""

from __future__ import annotations

import csv
import io
import re
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

CSV_FIELDS = ("NORAD_CAT_ID", "OBJECT_NAME", "OBJECT_ID", "EPOCH", "MEAN_MOTION", "ECCENTRICITY", "INCLINATION",
              "BSTAR")
_COSPAR = re.compile(r"^(\d{4}-\d{3})[A-Z]*$")


@dataclass(frozen=True)
class ElementSet:
    norad_id: int
    name: str
    epoch: float  # Unix seconds, UTC
    mean_motion: float  # revolutions per day
    eccentricity: float
    inclination: float  # degrees
    bstar: float  # drag term, 1/Earth radii
    launch: str = ""  # COSPAR launch, e.g. "1998-067" for every object of that launch

    def shifted(self, **changes) -> ElementSet:
        values = {**self.__dict__, **changes}
        return ElementSet(**values)


def _utc(text: str) -> float:
    dt = datetime.fromisoformat(text.strip().replace("Z", "+00:00"))
    return (dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)).timestamp()


def parse_csv(text: str) -> list[ElementSet]:
    """OMM CSV as CelesTrak serves it. Raises ValueError if the header is not the expected one;
    rows that don't parse are skipped (and counted by the caller through the length)."""
    reader = csv.DictReader(io.StringIO(text))
    missing = [f for f in CSV_FIELDS if f not in (reader.fieldnames or [])]
    if missing:
        raise ValueError(f"not an OMM CSV file: missing {', '.join(missing)}")
    out = []
    for row in reader:
        try:
            out.append(ElementSet(
                norad_id=int(row["NORAD_CAT_ID"]), name=row["OBJECT_NAME"].strip(), epoch=_utc(row["EPOCH"]),
                mean_motion=float(row["MEAN_MOTION"]), eccentricity=float(row["ECCENTRICITY"]),
                inclination=float(row["INCLINATION"]), bstar=float(row["BSTAR"] or 0),
                launch=launch_of(row["OBJECT_ID"])))
        except (KeyError, TypeError, ValueError):
            continue
    return out


def launch_of(cospar: str) -> str:
    """'1998-067A' -> '1998-067'. Empty if it isn't a COSPAR designator."""
    m = _COSPAR.match(cospar.strip())
    return m.group(1) if m else ""


def _tle_launch(field: str) -> str:
    """TLE columns 10-17: '98067A  ' -> '1998-067'."""
    f = field.strip()
    if len(f) < 5 or not f[:5].isdigit():
        return ""
    year = int(f[:2])
    return f"{year + (2000 if year < 57 else 1900)}-{f[2:5]}"


def _tle_exp(field: str) -> float:
    """TLE 'assumed decimal point' notation: ' 34123-4' is 0.34123e-4."""
    s = field.strip()
    if not s or s.strip("+-0") == "":
        return 0.0
    sign = -1.0 if s[0] == "-" else 1.0
    s = s.lstrip("+-")
    return sign * float("0." + s[:-2]) * 10 ** int(s[-2:])


def _tle_epoch(field: str) -> float:
    year = int(field[:2])
    year += 2000 if year < 57 else 1900
    day = float(field[2:])
    return (datetime(year, 1, 1, tzinfo=timezone.utc) + timedelta(days=day - 1)).timestamp()


def parse_tle(text: str) -> list[ElementSet]:
    """Three-line TLE text (name, line 1, line 2). Comment lines (# ...) are ignored."""
    lines = [ln.rstrip() for ln in text.splitlines() if ln.strip() and not ln.startswith("#")]
    out, i = [], 0
    while i + 2 < len(lines):
        name, l1, l2 = lines[i], lines[i + 1], lines[i + 2]
        if not (l1.startswith("1 ") and l2.startswith("2 ")):
            i += 1
            continue
        try:
            out.append(ElementSet(
                norad_id=int(l1[2:7]), name=name.strip(), epoch=_tle_epoch(l1[18:32]),
                mean_motion=float(l2[52:63]), eccentricity=float("0." + l2[26:33].strip()),
                inclination=float(l2[8:16]), bstar=_tle_exp(l1[53:61]), launch=_tle_launch(l1[9:17])))
        except ValueError:
            pass
        i += 3
    return out


def parse(text: str, kind: str) -> list[ElementSet]:
    return parse_csv(text) if kind == "csv" else parse_tle(text)
