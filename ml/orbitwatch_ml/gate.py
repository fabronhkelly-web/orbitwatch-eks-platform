"""The quality gate: a new model version is only offered for release if it passes every check.

Targets, from the development run on the 2026-12-20 catalog (16,949 objects; three seeds):
recall 80-82%, false-positive rate 1.0-1.1%, the seed moving recall by 0.9 points.

  recall >= 0.70     ten points below what the model does, room for one snapshot to the next.
                     Below it, mean-motion detection has collapsed (it is the weaker half)
  fpr <= 0.02        the threshold flags 1% of the training sample by design, so a held-out
                     rate of twice that means the model no longer fits the data. A model
                     trained on swapped columns scores 13%
  recall >= champion - 0.03   about three times what the seed alone moves it
  fpr <= champion + 0.005     about three standard errors of a 1% rate on 3,400 objects

The champion is evaluated again on the same held-out objects and the same injected
manoeuvres, not compared with numbers from its own run on older data.
"""

from __future__ import annotations

from dataclasses import asdict, dataclass


@dataclass(frozen=True)
class Targets:
    min_recall: float = 0.70
    max_fpr: float = 0.02
    recall_tolerance: float = 0.03
    fpr_tolerance: float = 0.005


def decide(candidate: dict[str, float], champion: dict[str, float] | None, targets: Targets = Targets(),
           champion_error: str | None = None) -> dict:
    """champion_error: there is a champion but it could not be evaluated. Then "no worse than
    the champion" can't be shown, and the gate refuses."""
    checks = [
        ("recall", candidate["recall"], ">=", targets.min_recall),
        ("fpr", candidate["fpr"], "<=", targets.max_fpr),
    ]
    if champion is not None:
        checks += [
            ("recall vs champion", candidate["recall"], ">=", round(champion["recall"] - targets.recall_tolerance, 4)),
            ("fpr vs champion", candidate["fpr"], "<=", round(champion["fpr"] + targets.fpr_tolerance, 4)),
        ]
    results = []
    for name, value, op, limit in checks:
        ok = value >= limit if op == ">=" else value <= limit
        results.append({"check": name, "value": round(value, 4), "op": op, "limit": limit, "ok": ok})
    failed = [f"{r['check']} {r['value']} is not {r['op']} {r['limit']}" for r in results if not r["ok"]]
    if champion_error:
        results.append({"check": "champion evaluated", "value": "no", "op": "==", "limit": "yes", "ok": False})
        failed.append(f"the champion could not be evaluated: {champion_error}"[:300])
    return {"passed": not failed, "checks": results, "reasons": failed, "targets": asdict(targets),
            "compared_with_champion": champion is not None or bool(champion_error)}


def summary(decision: dict) -> str:
    lines = [f"Quality gate: {'PASSED' if decision['passed'] else 'REFUSED'}"]
    for r in decision["checks"]:
        lines.append(f"  {'ok  ' if r['ok'] else 'FAIL'}  {r['check']:<20} {r['value']:<8} {r['op']} {r['limit']}")
    if not decision["compared_with_champion"]:
        lines.append("  (no champion yet: absolute targets only)")
    return "\n".join(lines)
