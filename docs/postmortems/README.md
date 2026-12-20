# Postmortems

One page per incident, real or planned, in the [same format](_template.md). They are blameless: the question is what the
system allowed, not who was wrong.

| Incident | Kind | In one line | TTD | TTR |
|---|---|---|---|---|
| [2026-12-20: the orbit data refresh timed out](2026-12-20-tle-refresh-timeout.md) | Real | A 30 s limit set without data. No user impact, recovered by itself | 9 min 34 s | 1 h 59 min 49 s |
| [GD1: a slow release paged after 14 minutes](2026-12-20-gd1-slow-release.md) | Game day | The canary checks only errors; the burn-rate alert can't fire sooner than about 10.6 minutes | 886 s | 1,324 s |
| [GD2: a Spot interruption took two app pods at once](2026-12-20-gd2-spot-interruption.md) | Game day | All 4 pods were on one node. 10 of 3,107 requests failed, 2 of 4 pods ready | 31 s | 210 s |
| [GD3: losing a zone left a system node full](2026-12-20-gd3-az-loss.md) | Game day | No user impact. Nothing rebalances system pods, and the only alert e-mails nobody | none | about 26 min, by hand |
| [GD4: CelesTrak unreachable, revert stuck in Argo CD](2026-12-20-gd4-celestrak-unreachable.md) | Game day | Job and alert as designed. A failed CronJob run blocked every sync of the app | 592 s | 1,132 s |
| [GD5: an admin went around the pipeline](2026-12-20-gd5-unauthorised-change.md) | Game day | Deploys refused and seen in 33 s. A shell could read the admin key: rotated, and shells are now refused | 33 s | 628 s |

The [game day](../gameday/README.md) page has the hypotheses and the measurements. Time to detect and recover count from
the moment the fault took effect.
