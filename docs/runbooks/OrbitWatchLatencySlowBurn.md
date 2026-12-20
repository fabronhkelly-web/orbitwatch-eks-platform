# OrbitWatchLatencySlowBurn (ticket)

## What it means
99% of `/satellites` requests must finish within 300 ms. Right now too many take longer.

The error budget has been burning more than **1x** too fast over the last 3 days, and still is over the last 6 hours.
That spends 10% of the 30-day budget in 3 days. If nothing changes, the SLO is missed this month. **Look at it during working hours.**

The same SLO at other speeds: [FastBurn](OrbitWatchLatencyFastBurn.md), [MediumBurn](OrbitWatchLatencyMediumBurn.md).

## Check
- [SLO dashboard](https://grafana.orbitwatch-fk.com/d/orbitwatch-slo): how fast the budget is burning, and since when
- [Service dashboard](https://grafana.orbitwatch-fk.com/d/orbitwatch-service): p95 and p99, and "Slow requests by version"

```promql
# Which route is slow?
histogram_quantile(0.95, sum by (le, route) (rate(orbitwatch_http_request_duration_seconds_bucket{namespace="orbitwatch"}[5m])))
# One version only, or all of them?
1 - sum by (rollouts_pod_template_hash) (rate(orbitwatch_http_request_duration_seconds_bucket{namespace="orbitwatch",route=~"/satellites.*",le="0.3"}[5m]))
  / sum by (rollouts_pod_template_hash) (rate(orbitwatch_http_request_duration_seconds_count{namespace="orbitwatch",route=~"/satellites.*"}[5m]))
# Short of CPU?
sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="orbitwatch",container="api"}[5m]))
```

```logql
{namespace="orbitwatch",app="orbitwatch"} | json | duration_ms > 300
```

The canary analysis checks errors, not latency, so a slow release **can** reach 100% of traffic.

What changed? Most incidents start with a release:

```bash
git log --oneline -5 -- deploy/helm/orbitwatch app
kubectl argo rollouts get rollout orbitwatch -n orbitwatch
```

| You see | Likely cause | Do |
|---|---|---|
| Slow since the last release | Bad release | Roll back |
| `FAULT_LATENCY_MS` is not 0 | Fault injection left on | Revert that commit |
| CPU close to the node's capacity, traffic up | Too few pods | Raise `replicas` in `values.yaml`; Karpenter adds nodes |
| Only `/conjunctions` traffic is up | Expensive queries starve the rest | Raise `replicas`; consider a limit on that route |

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
The 6 hours window is back under 1x, so expect the alert to clear up to 6 hours after the fix.

## Escalate
If less than 25% of the budget is left, stop feature releases until the cause is fixed.
