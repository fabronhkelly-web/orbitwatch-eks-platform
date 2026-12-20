# OrbitWatchAvailabilityMediumBurn (page)

## What it means
At least 99.5% of requests must not fail with a 5xx. Right now too many do.

The error budget has been burning more than **6x** too fast over the last 6 hours, and still is over the last 30 minutes.
That spends 5% of the 30-day budget in 6 hours. At this speed the whole budget is gone in 5 days. **Act now, unless a FastBurn page for the same SLO is already being worked on.**

The same SLO at other speeds: [FastBurn](OrbitWatchAvailabilityFastBurn.md), [SlowBurn](OrbitWatchAvailabilitySlowBurn.md).

## Check
- [SLO dashboard](https://grafana.orbitwatch-fk.com/d/orbitwatch-slo): how fast the budget is burning, and since when
- [Service dashboard](https://grafana.orbitwatch-fk.com/d/orbitwatch-service): error ratio, and whether one version or all of them fail

```promql
# Which route and status?
sum by (route, status) (rate(orbitwatch_http_requests_total{namespace="orbitwatch",status=~"5.."}[5m]))
# One version only (bad release) or all of them (dependency, node, traffic)?
sum by (rollouts_pod_template_hash) (rate(orbitwatch_http_requests_total{namespace="orbitwatch",status=~"5.."}[5m]))
```

```logql
{namespace="orbitwatch",app="orbitwatch"} | json | status >= 500
{namespace="orbitwatch",app="orbitwatch"} | json | exception != ""
```

What changed? Most incidents start with a release:

```bash
git log --oneline -5 -- deploy/helm/orbitwatch app
kubectl argo rollouts get rollout orbitwatch -n orbitwatch
```

| You see | Likely cause | Do |
|---|---|---|
| Only the newest version fails | Bad release that got past the canary | Roll back |
| Every version fails, `FAULT_ERROR_RATE` is not 0 | Fault injection left on | Revert that commit |
| Pods restart or are OOMKilled | Memory or a crash loop | Roll back, or raise the limit in `values.yaml` |
| The load balancer returns 5xx but the app logs none | Unhealthy targets | See [OrbitWatchDown](OrbitWatchDown.md) |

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
The 30 minutes window is back under 6x, so expect the alert to clear up to 30 minutes after the fix.

## Escalate
If it has not improved 30 minutes after the page, or a rollback did not help, bring in a second person and open an incident.
