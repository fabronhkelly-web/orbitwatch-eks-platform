# OrbitWatchCatalogStale (ticket)

## What it means
Either the cached orbit data is more than 6 hours old (three missed refreshes), or a pod has no cache at all and serves
the bundled sample of 3 synthetic satellites. The API still answers. Positions from old data get less accurate over the
following days, so that can wait for working hours. Sample data is worse: users get satellites that don't exist.

## Check
- [Service dashboard](https://grafana.orbitwatch-fk.com/d/orbitwatch-service): "Catalog age" and "Satellites"

```promql
orbitwatch_catalog_age_seconds{namespace="orbitwatch"}
orbitwatch_catalog_source{namespace="orbitwatch"} == 1
```

```bash
kubectl -n orbitwatch get cronjob,job -l app=orbitwatch-tle-refresh
kubectl -n orbitwatch get configmap orbitwatch-tle -o yaml | head -8     # refreshed_at
```

```logql
{namespace="orbitwatch",app="orbitwatch-tle-refresh"} | json
{namespace="orbitwatch",app="orbitwatch"} |= "TLE cache"
```

| You see | Likely cause | Do |
|---|---|---|
| The last jobs failed | CelesTrak or the job | See [OrbitWatchTleRefreshFailed](OrbitWatchTleRefreshFailed.md) |
| No recent jobs | The CronJob is suspended, or its pod can't start | `kubectl -n orbitwatch describe cronjob orbitwatch-tle-refresh` |
| The ConfigMap is fresh, one pod is not | That pod's volume is stuck | Delete the pod |

## Mitigate
```bash
kubectl -n orbitwatch create job --from=cronjob/orbitwatch-tle-refresh "tle-manual-$(date +%s)"
```

Run it once. If the cache is less than 1 hour 50 minutes old, the job does nothing. If it is older, every run contacts
CelesTrak, and repeated downloads get our address blocked. Pods see the new file within about 2 minutes, with no restart.

## Escalate
If CelesTrak has been unreachable for more than a day, choose another source of the same data (`TLE_URL`).
