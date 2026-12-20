# The 14:00 orbit data refresh timed out

| | |
|---|---|
| Date | 2026-12-20, 14:00 to 16:00 UTC (07:00 to 09:00 local) |
| Authors | Fabron Kelly, with Claude Code |
| Status | Action items done, except two that are tracked below |
| Kind | Real incident |

_Blameless: this describes what the system allowed, not who was wrong._

## Summary
The job that downloads the satellite orbit data every 2 hours timed out once. An alert reported it 10 minutes later by
e-mail. The app kept serving the previous data, nobody had to act, and the next scheduled run fixed it.

## Impact
- **Users: none found.** All 4 pods kept serving the 11 satellites of the 12:00 download. Between 13:30 and 14:54 the app
  answered about 26,600 requests with no 5xx.
- **Data age:** 4 hours at most, instead of the usual 2. Our limit is 6.
- **Duration:** 1 h 59 min 49 s from the failed run to the next successful one. The alert was active for 1 h 50 min 30 s.
- **Error budget spent:** none. Neither SLO measures the age of the data; it has its own alert.

## Detection
`OrbitWatchTleRefreshFailed` fired 9 min 34 s after the failure, and SNS accepted the e-mail 31 s later. That is by design:
the alert waits 10 minutes so that a slow run doesn't raise it. `KubeJobFailed` reported the same failure 6 minutes after
that, which added nothing.

An earlier sign was missed. The 10:00 run had taken 29 s from start to finish, close to the 30 s limit. Nothing recorded
how long the download took, so nobody could have seen it.

## Response
- **Time to mitigate:** not applicable, users weren't affected.
- **Time to recover:** 1 h 59 min 49 s, automatic.
- **Runbook:** [OrbitWatchTleRefreshFailed](../runbooks/OrbitWatchTleRefreshFailed.md) gave the right advice (wait for the
  next run), but didn't mention `ReadTimeout`.

## Timeline
UTC. Collected from Loki, Prometheus, Alertmanager's log and Kubernetes on the day. This was before `scripts/timeline.sh`
existed.

| Time | Event |
|---|---|
| 10:00:31 | Refresh succeeds, 29 s after its pod started |
| 12:00:20 | Refresh succeeds after 18 s. This is the data served during the incident |
| 14:00:02 | The scheduled refresh starts |
| 14:00:33 | It fails: `ReadTimeout: The read operation timed out`. The ConfigMap is not changed |
| 14:10:07 | `OrbitWatchTleRefreshFailed` fires |
| 14:10:38 | SNS accepts the e-mail |
| 14:16:10 | `KubeJobFailed` fires for the same job |
| 14:54 | Evidence collected: all pods serve the 12:00 data, the public API answers 200 |
| 16:00:02 | The next scheduled refresh starts |
| 16:00:22 | It succeeds: status 200, 11 satellites |
| 16:00:37 | `OrbitWatchTleRefreshFailed` resolves; SNS accepts the notice one second later |

## Root cause and trigger
**Trigger:** most likely, CelesTrak took longer than 30 s to answer at 14:00.

1. **Why did the refresh fail?** A network read timed out, about 31 s after the pod started.
2. **Why did it time out?** The download was limited to 30 s, and a successful run earlier that night had already taken
   29 s in total.
3. **Why was the limit so tight?** 30 s was chosen without measuring how long CelesTrak really takes.
4. **Why might CelesTrak be slow just then?** The job ran exactly on the hour, when scheduled jobs everywhere start. We
   have no proof that this is the reason: all our measurements are from on the hour.
5. **Why can't we say for certain which call failed?** The log had only the exception, not the call or the time it took.
   The job also reads and writes a ConfigMap through the Kubernetes API, with a 15 s limit. The timing fits a 30 s limit
   almost exactly, so CelesTrak is the likely one, but the evidence doesn't rule out the other.

**Root cause:** a time limit set without data, on a job that makes one attempt and didn't log enough to show it was
running close to that limit. Not proven, because of the missing log fields. The new ones will settle it next time.

## What went well
- The design held: one job downloads, every pod serves the cache, and a failed download never replaces good data.
- The alert, the e-mail and the runbook link worked on the first real incident, hours after they were built.
- One attempt, no retries. Repeated downloads are what got our address blocked in phase 3.

## What went badly
- The log didn't say which call failed. That question can no longer be answered.
- The 29 s run was a warning that nothing recorded.
- Two alerts reported one failure.

## Where we got lucky
- It failed once. If the 16:00 run had failed too, the data would have passed the 6-hour limit at 18:00.
- The cluster was still up the next morning. A few hours later it would have been torn down, logs included.

## Action items

| Item | Type | Owner | Status | Link |
|---|---|---|---|---|
| Wait up to 90 s for CelesTrak (10 s to connect), still one attempt. The job's own limit went from 180 to 300 s to stay above it | prevent | Fabron Kelly | done | [142a361](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/commit/142a361b8cd06f790c107cb2ca37c73ecd775710) |
| Run at 17 minutes past, not on the hour | prevent | Fabron Kelly | done | [142a361](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/commit/142a361b8cd06f790c107cb2ca37c73ecd775710) |
| Log the failed call, host, seconds and exception class in one JSON line, with tests | detect | Fabron Kelly | done | [142a361](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/commit/142a361b8cd06f790c107cb2ca37c73ecd775710) |
| Log how long each successful download took (`upstream_seconds`) | detect | Fabron Kelly | done | [142a361](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/commit/142a361b8cd06f790c107cb2ca37c73ecd775710) |
| Add `ReadTimeout` to the runbook. Also corrected there: a successful run by hand does clear the alert | mitigate | Fabron Kelly | done | [335bf2f](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/commit/335bf2f2377664200b3f1f7940359f91e2af80ee) |
| Prove the new log line and the alert with CelesTrak unreachable | detect | Fabron Kelly | done: game day 4, `stage=celestrak` after 10.1 s, alert e-mailed | [GD4](2026-12-20-gd4-celestrak-unreachable.md) |
| One alert per failed refresh: silence `KubeJobFailed` for this job | detect | Fabron Kelly | open: it e-mailed twice more in game day 4 | [GD4](2026-12-20-gd4-celestrak-unreachable.md) |

"Done" means merged and tested in CI. The cluster was already torn down, so the first real run follows with the next
rebuild.
