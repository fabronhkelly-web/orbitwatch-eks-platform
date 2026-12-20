# CelesTrak unreachable: the alert worked, the revert got stuck in Argo CD

| | |
|---|---|
| Date | 2026-12-20, 18:34:34 to 18:54:33 UTC |
| Authors | Fabron Kelly, with Claude Code |
| Status | Action items open |
| Kind | Game day scenario 4 |

_Blameless: this describes what the system allowed, not who was wrong._

## Summary
A NetworkPolicy blocked only the refresh job's way to the internet. The job failed in 10 s with the new log line, and
`OrbitWatchTleRefreshFailed` was e-mailed 10 minutes later, while the app kept serving its cache. Then the revert
didn't finish syncing: Argo CD rated the CronJob Degraded after its failed run, and waited for it. A run by hand cleared
it.

## Impact
- **Users: none.** 0 of 16,352 requests from outside failed. The app served the 11 cached satellites, about an hour old.
- **Data age:** under 2 hours throughout; `OrbitWatchCatalogStale` stayed quiet, as it should under 6 hours.
- **Duration:** 1,199 s (20 min) from the failed run to the end of the revert's sync.
- **Error budget spent:** 0%.

## Detection
- The job failed at 18:34:32 with exactly one JSON line: `stage=celestrak`, `host=celestrak.org`,
  `elapsed_seconds=10.1`, `exception=ConnectTimeout`. This is the line that was missing in the
  [real incident](2026-12-20-tle-refresh-timeout.md).
- `OrbitWatchTleRefreshFailed` fired at 18:44:26: **TTD 592 s**. SNS accepted the e-mail at 18:44:55 (621 s). By design:
  the alert waits 10 minutes.
- `KubeJobFailed` e-mailed the same failure again at 18:50:14, and again during scenario 5 at 19:00:14.

## Response
- **Revert pushed at 18:45:02**, per the runbook. **TTM 751 s:** Argo CD removed the NetworkPolicy at 18:47:05.
- **The sync didn't finish.** Argo CD's health check for CronJobs looks at the last run. It was failed, so the app
  stayed Degraded, the sync waited for Healthy, and its PostSync job (a refresh after every sync) never started. Nothing
  would have changed that until the next scheduled run, up to 2 hours later. The runner stopped with "Argo CD did not
  sync the revert".
- **Diagnosed at 18:52:43.** A run by hand at 18:52:50 succeeded (it found the cache fresh and didn't contact
  CelesTrak). The alert resolved at 18:53:26 (**TTR 1,132 s**) and Argo CD finished the sync at 18:54:33 (1,199 s).
- [Runbook](../runbooks/OrbitWatchTleRefreshFailed.md): right about the cause and the wait. It didn't mention Argo CD.
  It does now.

## Timeline
UTC, from `scripts/timeline.sh` (`../.ow-logs/timeline-gd4.md`) and the runner's log.

| Time | Event |
|---|---|
| 18:29 | Commit 54bd9f5: `blockCelesTrak: true`, and the schedule moved to 18:34 so a scheduled run fails (a failed run by hand never fires the alert) |
| 18:30:45 | The sync's own refresh fails: `stage=celestrak`, `ConnectTimeout`, 10.1 s |
| 18:30:56 | Block in place |
| 18:34:32 | Scheduled run fails with the same line (**T0**, 18:34:34 as the runner saw it) |
| 18:44:26 | `OrbitWatchTleRefreshFailed` firing (**TTD**) |
| 18:44:55 | SNS accepts the e-mail |
| 18:45:02 | Revert 3111b2d pushed |
| 18:47:05 | NetworkPolicy removed (**TTM**) |
| 18:49:49 | `KubeJobFailed` firing; e-mailed 18:50:14 |
| 18:52:43 | Diagnosed: the CronJob is Degraded after its failed run, so the sync can't finish |
| 18:52:50 | Run by hand succeeds |
| 18:53:26 | `OrbitWatchTleRefreshFailed` resolved (**TTR**) |
| 18:54:33 | Argo CD finishes the sync of the revert |

## Root cause and trigger
**Trigger:** the refresh job lost its route to CelesTrak (by design, for the test).

That part behaved as planned. The incident is the stuck revert:

1. **Why didn't the revert finish syncing?** Argo CD waits for every resource to be Healthy before PostSync hooks.
2. **Why wasn't the CronJob Healthy?** Argo CD's built-in check calls a CronJob Degraded when its last run failed.
3. **Why didn't the fix change that?** Removing the NetworkPolicy doesn't change the last run's result. Only a new run
   does, and the next scheduled one was up to 2 hours away.
4. **Why didn't we know?** Every earlier failure of this job (the real incident included) ended with a successful
   scheduled run, never with a revert waiting on it.
5. **Why does it matter?** While the app is Degraded, **every** sync of the app waits, including an urgent release or
   rollback. One failed background job blocks delivery.

**Root cause:** Argo CD's default health rule makes the app's delivery depend on the result of a background job's last
run. Proven by the timeline: the sync finished 103 s after the run by hand.

## What went well
- The phase 5 changes to the job proved themselves: one attempt, a clear log line naming the stage, no retries against
  CelesTrak.
- The alert and the e-mail arrived as designed. The cache kept users unaffected.
- The block was scoped to one pod label, so nothing else lost the internet.

## What went badly
- The revert didn't take effect on its own. Without a person, the app would have stayed Degraded for up to 2 hours.
- Two alerts e-mailed one failure, and `KubeJobFailed` e-mailed it again 15 minutes later.
- The runner didn't expect this and stopped; the end of the scenario was done by hand.

## Where we got lucky
- The cache was young. With an old one, the blocked sync would also have delayed the refresh that fixes
  `OrbitWatchCatalogStale`.
- No release was waiting behind the blocked sync.

## Action items

| Item | Type | Owner | Status | Link |
|---|---|---|---|---|
| A custom Argo CD health check for `batch/CronJob` that doesn't depend on the last run (Terraform `configs.cm`) | prevent | Fabron Kelly | open: next rebuild | |
| Runbook: if Argo CD is Degraded on the CronJob, run the job by hand | mitigate | Fabron Kelly | done | [runbook](../runbooks/OrbitWatchTleRefreshFailed.md) |
| Runner: run the refresh by hand before waiting for Argo CD | mitigate | Fabron Kelly | done | [a3960dd](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/commit/a3960dd) |
| One alert per failed refresh: silence `KubeJobFailed` for this job (carried over from the real incident) | detect | Fabron Kelly | open | [postmortem](2026-12-20-tle-refresh-timeout.md) |
