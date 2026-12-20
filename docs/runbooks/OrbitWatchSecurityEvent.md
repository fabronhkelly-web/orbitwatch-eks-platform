# OrbitWatchSecurityEvent

No alert links here directly. Start it when [OrbitWatchPolicyDenied](OrbitWatchPolicyDenied.md) can't be explained, when
the audit log shows a shell in an app pod that nobody announced, or when a credential may have leaked.

Write down the time of each step (UTC). Don't paste a key or an account ID anywhere, this repository included.

## 1. Contain (first 15 minutes)
Assume that whoever had a shell in an app pod has read everything the pod can read, so the admin key is known.

**Save the evidence first.** It takes a minute, and deleting the pod destroys its log on the node:

```bash
bash scripts/timeline.sh <start-utc> <end-utc> security-event
kubectl -n orbitwatch logs <pod> --timestamps > ../.ow-logs/<pod>.log
```

**Rotate the admin key.** Every pod has the new one within about 2 minutes, without a restart. The script shows only a
fingerprint:

```bash
bash scripts/p3.sh secret-rotate
```

**Replace the pod**, so nothing that was started in it survives:

```bash
kubectl -n orbitwatch delete pod <pod>
```

**Cut off the identity**, if it isn't explained. In IAM Identity Center, disable the user and revoke the active
sessions. Until then the person can simply come back.

**Need a shell yourself?** The policy `restrict-pod-exec` refuses it in app pods. The break-glass group may, and the
audit log records the person and the group:

```bash
kubectl -n orbitwatch exec -it <pod> -c api --as=<your name> --as-group=system:masters --as-group=orbitwatch-break-glass -- sh
```

## 2. Investigate
Use the [audit queries](security-audit-queries.md), over at least the last 24 hours:
1. "Shell access": which pods, which commands, from which address?
2. "Everything one person did": what else did this identity do, before and after?
3. "Who read Secrets?"

Was the old admin key used? `POST /admin/refresh` is the only thing it opens:

```logql
{namespace="orbitwatch",app="orbitwatch"} | json | route="/admin/refresh"
```

## 3. Recover
- Git is the truth: check that `kubectl -n argocd get applications` says Synced, so nothing in the cluster differs from it.
- Every running image is signed: `bash scripts/p2.sh verify-signature`.
- Give the identity back only with a new session, once the cause is known.

## 4. Report
Write a [postmortem](../postmortems/_template.md), even if nothing was lost: what was reachable, for how long, and how we know.

## Escalate
At once if the identity isn't one of ours, if the old key was used after the event, or if another namespace was touched.
