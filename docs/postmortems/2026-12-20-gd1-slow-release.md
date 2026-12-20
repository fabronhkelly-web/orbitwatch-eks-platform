# A slow release reached all traffic, and the page came after 14 minutes, not 10

| | |
|---|---|
| Date | 2026-12-20, 19:30:12 to 19:52:16 UTC |
| Authors | Fabron Kelly, with Claude Code |
| Status | Action items open |
| Kind | Game day scenario 1 (the phase 4 alert test, run again in full) |

_Blameless: this describes what the system allowed, not who was wrong._

## Summary
A release that adds 800 ms to every request went out through Git. The canary passed it, as expected: its analysis only
checks errors. `OrbitWatchLatencyFastBurn` paged 886 s after the canary started, against a target of 600 s. The runbook's
Git revert with a full promote put the good version back 150 s after the revert.

## Impact
- **Users:** every request to the slow pods took about 800 ms longer, for 17 min 31 s in all: 20% of traffic from
  19:30:20, 50% from 19:32:39, 100% from 19:35:17 to 19:47:43. 0 of 10,233 requests from outside failed; they were
  slow, not broken.
- **Capacity:** 4 of 4 pods ready throughout.
- **Error budget spent:** latency **3.15%** of the 30-day budget; availability 0%.

## Detection
- **TTD 886 s** from the canary's first traffic to `OrbitWatchLatencyFastBurn` firing (19:44:58), **against the
  hypothesis of 600 s**. SNS accepted the page 12 s later.
- `OrbitWatchLatencyMediumBurn` paged at 19:46:12. `OrbitWatchLatencySlowBurn` (ticket) fired at 19:49:42, and can stay
  active up to 6 hours: that is its window.
- **What could have caught it in 2 minutes:** the canary's own analysis, at its first step (19:32:30), if it measured
  latency. It passed the release twice.

## Response
- Revert pushed at 19:45:13, 15 s after the page. Following
  [OrbitWatchLatencyFastBurn](../runbooks/OrbitWatchLatencyFastBurn.md): roll back through Git, then
  `kubectl argo rollouts promote --full` to skip the canary steps.
- **TTM 1,051 s:** the good version had all traffic at 19:47:43, 150 s after the revert.
- **TTR 1,324 s:** FastBurn resolved at 19:52:16; the resolved notice was accepted by SNS at 19:53:08.
- The runner, fixed after phase 4, reverted at once this time. In phase 4 the slow release stayed live about 35 minutes
  longer than needed.

## Timeline
UTC, from `scripts/timeline.sh` (`../.ow-logs/timeline-gd1.md`, 174 rows).

| Time | Event |
|---|---|
| 19:29:10 | Commit ffe6df8: `FAULT_LATENCY_MS: "800"` |
| 19:30:12 | The slow canary gets its first traffic (**T0**) |
| 19:30:20 | 20% of traffic |
| 19:32:30 | Analysis 1: success rate fine, **passed** |
| 19:32:39 | 50% of traffic |
| 19:34:50 | Analysis 2: **passed** |
| 19:35:17 | 100% of traffic on the slow version |
| 19:42:57 | FastBurn condition true: 1-hour burn rate over 14.4x (14.5x) |
| 19:44:58 | `OrbitWatchLatencyFastBurn` firing after its 2 minutes (**TTD**) |
| 19:45:07 | Alertmanager: delivered to SNS |
| 19:45:13 | Revert 9a8c3ef pushed |
| 19:46:12 | `OrbitWatchLatencyMediumBurn` firing |
| 19:47:43 | Good version has all traffic (**TTM**) |
| 19:49:42 | `OrbitWatchLatencySlowBurn` (ticket) firing |
| 19:52:16 | `OrbitWatchLatencyFastBurn` resolved (**TTR**) |
| 19:53:08 | Resolved notice accepted by SNS |

## Root cause and trigger
**Trigger:** a release that is slower but not failing (by design, for the test).

1. **Why did the release reach all traffic?** The canary analysis checks only the share of 5xx. A slow release has none.
2. **Why did the page take 886 s?** FastBurn needs more than 14.4% of the last hour's requests to be slow, then 2 more
   minutes. With a full hour of good traffic before the fault, that is 8.6 minutes of fully slow traffic. The canary's
   ramp (20%, then 50%) adds about 3 more, and the 2-minute `for` and the rule evaluation add the rest.
3. **Why did we expect 600 s?** From phase 4's 523 s. But that cluster had only about 10 minutes of history, so its
   1-hour window filled quickly. The phase 4 write-up said so; the hypothesis didn't take it into account.
4. **Why is the alert built that way?** On purpose: a 1-hour window keeps a short blip from paging anyone. The price is
   that even a release that is 100% slow at once can't page in under about 10.6 minutes.
5. **Why does it matter?** The alert is the only defence against a slow release, and it is a slow one by design.

**Root cause:** latency isn't checked where it is cheap to check, in the canary; the burn-rate alert is a backstop, and
its floor is above 10 minutes. The hypothesis was wrong because it was based on a number taken on a nearly empty window.

## What went well
- The page was delivered and the runbook's rollback worked: 150 s from revert to all traffic on the good version.
- The runner reverted at once and always cleans up. The phase 4 bug is gone.
- Every request succeeded: a slow release costs latency budget, not availability.

## What went badly
- 886 s to detect, not 600 s. The slow release had all traffic for 9.7 minutes before the page.
- The canary passed it at both analysis steps.
- An `OrbitWatchPolicyDenied` e-mail arrived at 19:32:49, during this scenario. Prometheus shows no such alert firing in
  the scenario, so it was most likely the resolved notice from the exec re-test at 19:18. Unrelated, but it is noise in
  the on-call's inbox.

## Where we got lucky
- The fault slowed every request by the same amount. A release that is slow only for some requests, or only under load,
  burns the budget more slowly: it would page later, or only as a ticket.

## Action items

| Item | Type | Owner | Status | Link |
|---|---|---|---|---|
| Add a latency check to the canary analysis: the share of requests under 300 ms, against the SLO | prevent | Fabron Kelly | open: next rebuild, with GD1 run again | |
| Write down how soon each burn-rate alert can fire, so hypotheses use it | detect | Fabron Kelly | done | [README, SLOs](../../README.md#slos-and-alerts) |
| Run the full alert test again (the fixed `p4.sh alert-test`) | detect | Fabron Kelly | done: this scenario | |
