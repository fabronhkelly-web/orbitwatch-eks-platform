# OrbitWatchPolicyDenied (ticket)

## What it means
Kyverno refused at least one request in the app's namespace in the last 10 minutes. The policy worked: nothing
unapproved is running. The question is who tried, and why. Either a release is broken, or someone is deploying past the
pipeline. Treat it as the second until you know it is the first.

## Check
**Which policy refused it?** Both counters come from Kyverno:

```promql
sum by (policy_name, resource_kind) (kyverno_validating_policy_results_total{result="fail"})
sum by (policy_name, resource_kind) (kyverno_image_validating_policy_results_total{result="fail"})
```

**Is a release running?** If so, its ReplicaSet can't create pods and the rollout stands still:

```bash
kubectl argo rollouts get rollout orbitwatch -n orbitwatch
kubectl -n orbitwatch get events --field-selector type=Warning --sort-by=.lastTimestamp | tail
```

**Who tried?** Run "Refused pods" from the [audit queries](security-audit-queries.md).

| You see | Likely cause | Do |
|---|---|---|
| The user is `system:serviceaccount:kube-system:replicaset-controller` and a release is running | A broken release: unsigned image, or no requests and limits | Revert the commit in Git |
| The same user, no release, after a node was replaced | The signature can't be checked: ECR or Sigstore is unreachable | Check Kyverno's log. Existing pods are not affected |
| A person, and it was planned | A test or a mistake | Tell them to release through Git. Done |
| A person, and nobody knows about it | Possibly a stolen session | [OrbitWatchSecurityEvent](OrbitWatchSecurityEvent.md), now |

```bash
kubectl -n kyverno logs deploy/kyverno-admission-controller --since=15m | grep -i denied
```

## Mitigate
Nothing to undo: the request was refused. Never switch a policy to `Audit` to get a release out.

## Resolved when
10 minutes have passed without another refusal. That only means it stopped, not that it is explained.

## Escalate
To a security event if you can't name the person and the reason within 30 minutes.
