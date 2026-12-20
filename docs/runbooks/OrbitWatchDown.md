# OrbitWatchDown (page)

## What it means
Prometheus has not reached a single API pod for 2 minutes. The API is probably down for everyone. The SLO alerts stay
silent in this case, because they are computed from what the app itself reports. **Act now.**

## Check
```bash
curl -s -m 5 https://app.orbitwatch-fk.com/readyz       # is it down for users too?
kubectl -n orbitwatch get pods -o wide
kubectl -n orbitwatch get events --sort-by=.lastTimestamp | tail -20
kubectl argo rollouts get rollout orbitwatch -n orbitwatch
```

```logql
{namespace="orbitwatch",app="orbitwatch"}
```

| You see | Likely cause | Do |
|---|---|---|
| The API answers users | Only the scraping is broken: NetworkPolicy, Service label `metrics`, ServiceMonitor | Fix the scrape; not an outage |
| Pods `Pending` | No node: Spot capacity, the NodePool's CPU limit, Karpenter | `kubectl get nodeclaims`, then `kubectl -n kube-system logs deploy/karpenter` |
| No pods, "denied the request" in the events | Kyverno refuses the image, or Kyverno itself is down (it fails closed) | `kubectl -n kyverno get pods`; release a signed image |
| `ImagePullBackOff` | The tag is not in ECR | Set `image.tag` to one that is |
| `CrashLoopBackOff` | Bad release | Roll back |

## Mitigate
**Roll back through Git.** Argo CD puts the cluster back to what Git says, so Git is where the fix has to be.

```bash
git revert --no-edit <bad commit> && git push
# The revert is released as a canary too (about 6 minutes). In an incident, skip the steps
# once Argo CD has synced it:
kubectl argo rollouts promote orbitwatch -n orbitwatch --full
```

`kubectl argo rollouts undo orbitwatch -n orbitwatch` is quicker, but Argo CD puts the bad version back within a
minute or so unless auto-sync is off. Use it only if Git is unavailable, and turn auto-sync off first:

```bash
kubectl -n argocd patch application orbitwatch --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
```

## Resolved when
One pod answers a scrape again (every 10 seconds).

## Escalate
At once if the cluster itself doesn't answer `kubectl`, or if it lasts longer than 15 minutes.
