# A Spot interruption took two of the four app pods at once

| | |
|---|---|
| Date | 2026-12-20, 17:55:16 to 17:58:46 UTC |
| Authors | Fabron Kelly, with Claude Code |
| Status | Action items open |
| Kind | Game day scenario 2 |

_Blameless: this describes what the system allowed, not who was wrong._

## Summary
AWS FIS sent a real 2-minute Spot interruption warning to the one app node. Karpenter reacted within seconds and had a
replacement node Ready after 70 s. But all four app pods were on that node, and only two could be moved one at a time
before the instance shut down. The other two were killed at once: ready pods fell to 2 of 4, and 10 requests failed.

## Impact
- **Users:** 10 of 3,107 requests from the sampler outside the cluster failed between 17:58:04 and 17:58:19: 6 with
  `502`, 4 with no answer. CloudWatch shows the same 10 as load balancer 5xx at 17:58, all of them
  `TargetConnectionErrorCount`: the load balancer couldn't reach a pod that was already gone. The app itself returned
  no 5xx.
- **Capacity:** 3 of 4 pods ready for 2 min 20 s, then **2 of 4** for about 5 s.
- **Duration:** 210 s from the warning to all pods ready again.
- **Error budget spent:** 0% by our SLO, which counts requests the app served. The 10 failures never reached the app, so
  our SLIs didn't see them. That is a gap in its own right (see action items).

## Detection
Karpenter read the interruption from its SQS queue and tainted the node at 17:55:42. The game day counts detection
at 17:55:47, when the node was out of service: **TTD 31 s**. No alert fired, which is right for a Spot reclaim that is
handled. Nothing would have alerted on the 10 failed requests either.

## Response
- **TTM 70 s:** the first replacement node was Ready at 17:56:26.
- **TTR 210 s:** all four pods ready at 17:58:46, on nodes in three zones.
- No human action. No runbook needed.

## Timeline
UTC, from `scripts/timeline.sh` (`../.ow-logs/timeline-gd2.md`, 53 rows) and the sampler.

| Time | Event |
|---|---|
| 17:54:16 | Steady state: 4 of 4 pods, all on one Spot `t3.medium` in us-east-1b, with the load generator |
| 17:55:16 | FIS experiment starts: 2-minute interruption warning, at most 1 instance |
| 17:55:42 | Karpenter: `SpotInterrupted`, node tainted. First pod evicted (`2g7km`); 6 pods wait to be evicted |
| 17:55:43 | Karpenter creates three new NodeClaims, one per zone |
| 17:55:47 | Node out of service (**TTD**) |
| 17:56:20 | The first replacement pod is scheduled; it had waited for a node |
| 17:56:26 | First replacement node Ready (**TTM**) |
| 17:56:55 | Second pod evicted (`8f88j`), once its predecessor's replacement was ready |
| 17:57:44 | Two minutes after the warning, the instance shuts down: the last two pods (`82b68`, `pnchg`) are killed together |
| 17:58:03 | Karpenter: `Pdb prevents pod evictions` |
| 17:58:04–19 | 10 requests fail from outside |
| 17:58:06 | **2 of 4** pods ready |
| 17:58:40 | The interrupted node is gone |
| 17:58:46 | 4 of 4 ready (**TTR**) |

## Root cause and trigger
**Trigger:** a Spot interruption of the only node that ran app pods.

1. **Why did requests fail?** Two pods were killed by the instance shutdown, not evicted. The load balancer kept them as
   targets until its health checks gave up, and could no longer connect to them.
2. **Why weren't they evicted in time?** The disruption budget allows one pod down at a time (`minAvailable: 3`). Each
   move takes about a minute, as the replacement has to be scheduled, start and pass its readiness check. Four pods
   don't fit in the 2-minute warning.
3. **Why did all four have to move in those two minutes?** All four were on one node.
4. **Why were they on one node?** The only spread rule is across zones, and it is `ScheduleAnyway`: a preference.
   Karpenter packs pods onto the cheapest node that fits, and one `t3.medium` fits four. Karpenter's own log said so: "pod(s)
   have a preferred TopologySpreadConstraint which can prevent consolidation".
5. **Why wasn't this caught earlier?** No earlier test gave a drain a deadline: Karpenter's consolidation in phase 1
   moves pods with no time limit. The disruption budget was reviewed before the game day, but only its numbers, not
   where the pods were.

**Root cause:** no rule keeps the app's pods on separate nodes, so one Spot interruption is a single point of failure
with a 2-minute deadline. Proven by the timeline.

## What went well
- The real AWS signal worked end to end: FIS → EventBridge → SQS → Karpenter, in 26 s.
- Karpenter launched the replacements in three zones at once, and they were Ready long before the old node was gone.
- The disruption budget did its job for the pods that could be evicted.
- The FIS template is limited to one instance and two minutes, and cost about 20 cents.

## What went badly
- The hypothesis was wrong: 2 ready pods, not 3, and 10 failed requests, not 0.
- Our SLO didn't count the failures, because they happened at the load balancer.
- The runner first read CloudWatch too early and printed 0 load balancer 5xx. The 10 were confirmed later.

## Where we got lucky
- The load was light. At peak traffic, 3 pods for over 2 minutes and 2 for a few seconds would have meant more
  failures or slow answers.
- The new nodes came up fast. A Spot shortage for `t3`/`t3a` in all three zones would have left pods Pending.

## Action items

| Item | Type | Owner | Status | Link |
|---|---|---|---|---|
| Spread app pods across nodes as a requirement: a second topology spread on `kubernetes.io/hostname`, `DoNotSchedule` | prevent | Fabron Kelly | open: next rebuild, with GD2 run again | |
| Count load balancer 5xx in the availability SLI, or alert on `HTTPCode_ELB_5XX_Count` | detect | Fabron Kelly | open | |
| Deregister targets before the pod stops (pod readiness gate, or a longer `preStop` sleep) | mitigate | Fabron Kelly | open | |
| Runner: wait for a CloudWatch data point after the scenario before reading 5xx | detect | Fabron Kelly | done | [5a5aecd](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/commit/5a5aecd) |
