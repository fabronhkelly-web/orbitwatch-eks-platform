# A cluster admin went around the pipeline: deploys refused, but a shell could read the admin key

| | |
|---|---|
| Date | 2026-12-20, 18:56:38 to 19:07:06 UTC |
| Authors | Fabron Kelly, with Claude Code |
| Status | Finding fixed; action items open |
| Kind | Game day scenario 5 |

_Blameless: this describes what the system allowed, not who was wrong. The "attacker" is a stolen or misused admin
session, the most likely way in for a small team._

## Summary
Using the cluster admin role, a "compromised" operator tried to deploy an unsigned image and a `:latest` image with
kubectl. Kyverno refused both, `OrbitWatchPolicyDenied` fired after 33 s, and the audit log named the role, the source IP
and the action. Then the same operator opened a shell in an app pod and read the admin key file. Nothing stopped that.
The key was rotated in 2 minutes, and a new policy now refuses shells in app pods.

## Impact
- **Users: none.** 0 of 9,752 requests failed. 3 of 4 app pods were ready at the lowest, while the pod that had the
  shell was replaced.
- **Exposure:** the 32-byte admin key could be read for 2 min 30 s, from 18:57:45 until the rotation was live in every
  pod at 19:00:15. With it, anyone could call `POST /admin/refresh`. It gives no other access.
- **Error budget spent:** 0%.

## Detection
- **The refused deploys:** Kyverno refused both within 8 s of the start. `OrbitWatchPolicyDenied` fired at 18:57:11,
  **TTD 33 s**. SNS accepted the e-mail at 18:57:41 (63 s). The hypothesis was 2 minutes.
- **The shell:** no alert, as expected. The CloudWatch Logs Insights query from the
  [security audit queries](../runbooks/security-audit-queries.md) found the `exec` 7 s after it happened, with who, what,
  when and from where. The hypothesis was 5 minutes.

## Response
Per [OrbitWatchSecurityEvent](../runbooks/OrbitWatchSecurityEvent.md):
1. **Contain:** the admin key rotated in Secrets Manager at 18:58:05. External Secrets updated the Kubernetes Secret at
   18:58:48, and from 19:00:04 every pod refused the old key (20 tries in a row) and accepted the new one. No pod
   restarted.
2. **Remove:** the pod that had the shell was deleted at 19:00:46 and replaced (**TTM 248 s**).
3. **Recover:** `OrbitWatchPolicyDenied` resolved at 19:07:06 (**TTR 628 s**). It stays active for about 10 minutes after
   the last refusal.
4. **Fix (after the scenario):** a new policy, then a re-test at 19:18:12.

## Timeline
UTC, from `scripts/timeline.sh` (`../.ow-logs/timeline-gd5.md`) and the runner's log. Principal and IP are masked here.

| Time | Event |
|---|---|
| 18:56:38 | The "compromised" operator deploys with kubectl, past the pipeline (**T0**) |
| 18:56:42 | Unsigned image refused: `verify-orbitwatch-images` |
| 18:56:46 | `:latest` image refused: `disallow-latest-tag` and `restrict-image-sources` |
| 18:57:11 | `OrbitWatchPolicyDenied` firing (**TTD**) |
| 18:57:41 | SNS accepts the e-mail |
| 18:57:43 | `kubectl exec` into an app pod |
| 18:57:45 | **Finding:** the shell reads the admin key file (32 bytes) |
| 18:57:50 | Audit log query returns the `exec`: role, IP, pod, command |
| 18:58:05 | Admin key rotated in Secrets Manager |
| 19:00:15 | Old key refused by every pod, new key accepted |
| 19:00:46 | Pod with the shell replaced (**TTM**) |
| 19:07:06 | `OrbitWatchPolicyDenied` resolved (**TTR**) |
| 19:18:12 | Re-test: the admin's `exec` is refused by `restrict-pod-exec`; the break-glass group and the load generator still work |

## Root cause and trigger
**Trigger:** an admin session used outside the pipeline.

1. **Why could the shell read the key?** The key is mounted as a file in the app container, and a shell in the
   container can read everything the app can.
2. **Why could the admin open a shell?** Cluster admins may `exec` into any pod, and no policy said otherwise.
3. **Why weren't shells covered by the policies?** Phase 3's policies looked at what runs (images, tags, resources), not
   at who gets into what is running.
4. **Why does an admin session reach app secrets at all?** One SSO role is used for everything, including day-to-day
   work, so a stolen session is a full one.
5. **Why was it found only now?** No one had tried. The deploy path was tested from every angle; the access path wasn't.

**Root cause:** no control between "cluster admin" and "shell in an app pod", and the app's secrets are files in that
pod. Proven: the file was read.

## What went well
- Every attempt to deploy past the pipeline was refused, and an e-mail said so within about a minute.
- The audit log answered who, what, when and from where in seconds, with a saved query.
- Key rotation needed no restart and no downtime, as built in phase 3.

## What went badly
- The shell itself raised no alert. It was found because the scenario looked for it.
- `KubeJobFailed`, left over from scenario 4, e-mailed in the middle of the response. Noise during an incident.

## Where we got lucky
- The key only protects one endpoint, which makes the app re-read its cached copy of public data. A key with more power would have made this a
  real breach.
- The person with the session was us.

## Action items

| Item | Type | Owner | Status | Link |
|---|---|---|---|---|
| Refuse `exec` and `attach` in app pods except for the `orbitwatch-break-glass` group (the load generator stays open, for the tests). Re-tested: admin refused | prevent | Fabron Kelly | done | [6451d82](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/commit/6451d82), [4a92277](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/commit/4a92277) |
| Add `restrict-pod-exec` to the offline Kyverno tests in CI. Today the live `p5.sh exec-test` is its only test | prevent | Fabron Kelly | open | |
| Alert on `exec` into the `orbitwatch` namespace from the audit log (CloudWatch metric filter → alarm → SNS) | detect | Fabron Kelly | open | |
| A day-to-day role without cluster admin; the admin role only for break-glass | prevent | Fabron Kelly | open | |
| Silence `KubeJobFailed` for the refresh job, so it doesn't e-mail during other incidents | detect | Fabron Kelly | open | [GD4](2026-12-20-gd4-celestrak-unreachable.md) |

What the new policy doesn't do: an admin can still edit or delete the policy itself. Argo CD puts it back from Git within
minutes, and the audit log records the change.
