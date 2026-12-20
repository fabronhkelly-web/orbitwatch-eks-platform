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

The log line names the call that failed:

| `stage` | Which call | Whose problem |
|---|---|---|
| `celestrak` | The download from `host` | Usually CelesTrak |
| `validate` | None: the download arrived, but is damaged | CelesTrak |
| `kubernetes-api` | Reading or writing the ConfigMap | Ours |
| `startup` | None: the job didn't get that far | Ours |

| `error` in the log | Cause | Do |
|---|---|---|
| `ReadTimeout` | Connected, but no answer in time | See [ReadTimeout](#readtimeout) |
| `403 Forbidden` from celestrak.org | Rate limited: too many downloads from our NAT address | **Wait** for the next run. Find out what else downloads |
| `ConnectTimeout`, `5xx` | CelesTrak is down | Wait for the next run |
| `checksum error`, `malformed`, `only N satellites` | Damaged or changed download; it was rejected | Compare with the URL in a browser, once |
| `403` from the Kubernetes API | RBAC | Compare the Role with Git; Argo CD should have fixed it |
| No log at all | The pod never started | `describe job`: image, Kyverno or no node |

## ReadTimeout
This happened on 2026-12-20 ([postmortem](../postmortems/2026-12-20-tle-refresh-timeout.md)).

1. **Look at `stage` and `elapsed_seconds`.** `celestrak` with about 90: CelesTrak accepted the connection and then
   didn't answer within our limit. `kubernetes-api` with about 15: the problem is in the cluster, so check the API server
   and the node instead, and skip the rest.
2. **Was it getting slower?** Successful runs log how long CelesTrak took:
   ```logql
   {namespace="orbitwatch",app="orbitwatch-tle-refresh"} | json | upstream_seconds > 20
   ```
3. **Is CelesTrak up?** Open [celestrak.org](https://celestrak.org) in a browser. Don't download the TLE file again to
   test it: repeated downloads are what gets an address blocked.
4. **How old is the cache?** `curl -s https://app.orbitwatch-fk.com/readyz` shows `catalog_age_seconds`. Under 21600
   (6 hours) there is **nothing to do**: the next run is at 17 minutes past the next even hour (UTC).

Escalate when three runs in a row time out, or OrbitWatchCatalogStale fires. Don't add retries, and don't raise the
limit further without raising `activeDeadlineSeconds` too.

## Mitigate
Usually nothing: one failed run is harmless. After fixing a cause on our side, run it once by hand:

```bash
kubectl -n orbitwatch create job --from=cronjob/orbitwatch-tle-refresh "tle-manual-$(date +%s)"
```

### Argo CD is stuck Degraded after the fix
Argo CD calls the CronJob Degraded while its last run is a failed one, and a sync waits for Healthy before its PostSync
refresh. So after a revert (game day 4), the sync doesn't finish until a run succeeds, and **no other release of the
app can sync either**. Don't wait up to 2 hours for the schedule: run it once by hand, as above. In game day 4 the sync
finished 103 s later.

```bash
kubectl -n argocd get application orbitwatch -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}'
```

## Resolved when
A later run succeeds: the next scheduled one, or one started by hand as above. The CronJob controller counts both. The
reverse isn't true: a run started by hand that **fails** never fires this alert, so check its result yourself.

## Escalate
Not needed, unless it turns into OrbitWatchCatalogStale.
