# Game day

Five planned failures on the running platform. Each one has a hypothesis written down **before** the run, a controlled
fault, a response that follows the runbook, and measured times. A wrong hypothesis is the useful outcome: it shows
something we believed about the platform that isn't true.

## Rules of engagement
- **Lab only.** This cluster has no real users. The load generator and a sampler outside the cluster stand in for them.
- **Roles.** On call: the owner, who gets the alert e-mails. Injecting faults and keeping the record: Claude Code, with
  `scripts/p5.sh`.
- **One at a time.** A scenario starts only from steady state: 4 app pods ready, no alert pending or firing, every
  Deployment complete. `p5.sh` checks this and refuses to start otherwise.
- **Faults go through Git** (or Terraform, for the Spot interruption) and are reverted the same way. The exception is
  scenario 5, where going around Git is the point.
- **Every fault is undone when the script ends**, also when it fails or is interrupted.

**Abort** and revert at once when:
- no app pod has been ready for a minute, or
- a scenario has run 15 minutes past its expected end, or
- anything outside the cluster is affected, or costs rise beyond the known few cents.

## How the times are measured
All of them count from the moment the fault takes effect, not from the push that caused it.

| | Ends when |
|---|---|
| **TTD**, time to detect | The first alert fires, or the component that should handle it reacts (Karpenter in scenario 2) |
| **TTM**, time to mitigate | The cause is gone or users are no longer exposed to it |
| **TTR**, time to recover | Steady state again, alerts resolved |

**Budget spent** is the share of the 30-day error budget used by the scenario, assuming normal traffic for the whole
month. Prometheus's own "budget remaining" isn't used: on a cluster a few hours old, a short fault looks enormous.
Timelines come from `scripts/timeline.sh`, not from memory.

## Scenarios and hypotheses

| # | Fault | Hypothesis |
|---|---|---|
| 1 | **Slow release.** `FAULT_LATENCY_MS: "800"` through Git | The canary analysis lets it through, because it only checks errors. `OrbitWatchLatencyFastBurn` pages within 10 minutes of the canary's start. The fixed test script reverts at once, so far less latency budget is spent than in phase 4 |
| 2 | **Spot interruption.** AWS FIS sends a real 2-minute warning to one app node | Karpenter reads the warning from its queue, drains the node and has a replacement Ready before the node is gone. At least 3 app pods stay ready. No 5xx at the load balancer |
| 3 | **Loss of one Availability Zone** (simulated). Every node in it is drained, and Karpenter may not use it | The app's pods move to the other two zones within the SLO. Prometheus, Grafana and Argo CD come back by themselves. We expect at least one surprise: most add-ons have one replica, and their data is in `emptyDir` |
| 4 | **CelesTrak unreachable.** A NetworkPolicy blocks only the refresh job's way to the internet | The job fails within seconds with `stage=celestrak`. `OrbitWatchTleRefreshFailed` fires and is e-mailed after 10 minutes. The app serves the cache with no 5xx, and `OrbitWatchCatalogStale` stays quiet |
| 5 | **Unauthorised change and shell access.** An unsigned image, a `:latest` image, then a shell that reads the admin key file | Both deployments are refused, and `OrbitWatchPolicyDenied` shows it within 2 minutes. The shell is **not** prevented, but the audit log names who, what, when and from where within 5 minutes |

## What writing the hypotheses already changed
- **Scenario 2:** "at least 3 pods stay ready" wasn't true. The disruption budget allowed three of the four pods to be
  evicted at once. It now allows one at a time.
- **Scenario 4:** the plan was to start the refresh job by hand. A run started by hand that fails never fires the alert,
  which only looks at scheduled runs. The scenario moves the schedule instead.
- **Runbook:** it said a successful run by hand doesn't clear that alert. It does. Corrected.

## Results

| # | TTD | TTM | TTR | Fewest ready pods | 5xx at the load balancer | Budget spent | Hypothesis |
|---|---|---|---|---|---|---|---|
| 1 | **886 s** (target 600 s) | 1,051 s | 1,324 s | 4 of 4 | 0 | latency 3.15% | **Partly wrong.** The canary passed it, as expected, but the page came 286 s later than predicted. [Postmortem](../postmortems/2026-12-20-gd1-slow-release.md) |
| 2 | 31 s | 70 s | 210 s | **2 of 4** | **10** of 3,107 failed from outside (6 × 502, 4 no answer) | 0% (the failures never reached the app) | **Wrong.** All 4 pods were on the interrupted node; 2 were killed at shutdown. [Postmortem](../postmortems/2026-12-20-gd2-spot-interruption.md) |
| 3 | none: nothing for users to detect | 82 s | about 1,540 s, after a rebalance by hand | 3 of 4 | 0 | 0% | **Right for the app**, and the surprise came: a system node stayed at its pod limit, seen only by an `info` alert. [Postmortem](../postmortems/2026-12-20-gd3-az-loss.md) |
| 4 | 592 s (e-mail 621 s) | 751 s | 1,132 s (sync done at 1,199 s) | 4 of 4 | 0 | 0% | **Right** for the job, the alert and the cache. Not predicted: Argo CD didn't finish syncing the revert on its own. [Postmortem](../postmortems/2026-12-20-gd4-celestrak-unreachable.md) |
| 5 | 33 s (e-mail 63 s) | 248 s | 628 s | 3 of 4 | 0 | 0% | **Right.** Both deploys refused; the `exec` found in the audit log in 7 s. Finding: the shell could read the admin key, now refused. [Postmortem](../postmortems/2026-12-20-gd5-unauthorised-change.md) |

Run on 2026-12-20, UTC: GD2 17:55, GD3 18:03, GD4 18:34, GD5 18:56, GD1 19:30. 5xx at the load balancer comes from
CloudWatch; for GD2 it reported the same 10, all `TargetConnectionErrorCount`. Fewest ready pods is sampled every 5 s.
Budget spent comes from the app's own metrics, so it misses failures at the load balancer.

## What we learned
- **Fixed:** an admin could open a shell in an app pod and read the admin key (GD5). Now refused by `restrict-pod-exec`,
  except for a break-glass group; re-tested.
- **Fixed in the runbook and the runner:** a failed refresh run keeps Argo CD from finishing any sync of the app until a
  run succeeds (GD4).
- **Open, with a reason:** these need a rebuild and a rerun of their scenario to prove, so they are tracked in the
  postmortems: spread app pods across nodes (GD2), a latency check in the canary (GD1), an e-mailed alert and
  rebalancing for full nodes (GD3), and a CronJob health check in Argo CD (GD4).
- **Where we got lucky:** Prometheus, with one replica and its data in `emptyDir`, wasn't in the zone lost in GD3.

Phase 4, to compare with scenario 1: firing 523 s after the canary started, and the slow release stayed live about 35
minutes longer than needed because of a bug in the test script. That 523 s came from a cluster with about 10 minutes of
history, which is why the 600 s target was wrong; see the GD1 postmortem. This time the slow version was live 17 min 31 s.

## Run it
Order: 2, 3, 4, 5, then 1. After a slow release, the latency SlowBurn ticket can stay active for up to 6 hours, and the
next scenario may not start while an alert is active.

```bash
bash scripts/p5.sh steady   # the baseline
bash scripts/p5.sh gd2      # then gd3, gd4, gd5 and gd1, one at a time
```
