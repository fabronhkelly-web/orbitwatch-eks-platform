# OrbitWatchTleRefreshFailed (ticket)

## What it means
The last run of the CronJob `orbitwatch-tle-refresh` did not succeed. Nothing is broken for users: the previous data
stays in place, and the next run is at most 2 hours away. If it keeps failing,
[OrbitWatchCatalogStale](OrbitWatchCatalogStale.md) follows after 6 hours.

## Check
```logql
{namespace="orbitwatch",app="orbitwatch-tle-refresh"} | json | result="failed"
```

```bash
kubectl -n orbitwatch get jobs -l app=orbitwatch-tle-refresh
kubectl -n orbitwatch describe job <failed job>
```

| `error` in the log | Cause | Do |
|---|---|---|
| `403 Forbidden` from celestrak.org | Rate limited: too many downloads from our NAT address | **Wait** for the next run. Find out what else downloads |
| `ConnectTimeout`, `5xx` | CelesTrak is down | Wait for the next run |
| `checksum error`, `malformed`, `only N satellites` | Damaged or changed download; it was rejected | Compare with the URL in a browser, once |
| `403` from the Kubernetes API | RBAC | Compare the Role with Git; Argo CD should have fixed it |
| No log at all | The pod never started | `describe job`: image, Kyverno or no node |

## Mitigate
Usually nothing: one failed run is harmless. After fixing a cause on our side, run it once by hand:

```bash
kubectl -n orbitwatch create job --from=cronjob/orbitwatch-tle-refresh "tle-manual-$(date +%s)"
```

## Resolved when
A later run of the CronJob succeeds. A job started by hand refreshes the data but does not clear the alert.

## Escalate
Not needed, unless it turns into OrbitWatchCatalogStale.
