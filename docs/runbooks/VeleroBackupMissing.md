# VeleroBackupMissing (page)

## What it means
The newest **completed** backup (scheduled or ad-hoc) is more than 26 hours old, or Velero reports nothing at all. The
RPO is 24 hours ([docs/dr](../dr/README.md)): if the namespace or the cluster were lost now, more than a day of state
would go with it (the orbit data cache, MLflow's registry and runs).

Velero recomputes the time of the newest completed backup every minute from the backups in S3, so this alert also works
on a rebuilt cluster and after Velero restarts. On a cluster rebuilt after a pause of more than a day, it is expected
until the first backup completes; the schedule runs one when it is created.

## Check
```bash
kubectl -n velero get deploy/velero ds/node-agent           # running at all?
velero schedule get                                         # velero-orbitwatch-daily: not paused, LAST BACKUP
velero backup get | head                                    # the newest backups and their status
velero backup-location get                                  # Available?
```

| What you see | Cause | Do |
|---|---|---|
| No Velero pod, or not Ready | Node gone, image pull, OOM | `kubectl -n velero describe pod -l app.kubernetes.io/name=velero` |
| Velero Ready, but Prometheus has no `velero_*` series | Scraping: the ServiceMonitor or a NetworkPolicy | Prometheus targets page: `serviceMonitor/velero/velero` |
| Schedule `Paused`, or no schedule | Someone paused it (`velero schedule pause`), or the release was changed | Terraform owns the schedule: `terraform -chdir=terraform/platform plan` shows the drift |
| Backups exist but all `Failed` | See [VeleroBackupFailed](VeleroBackupFailed.md) | |
| Backups `InProgress` for hours | A pod volume backup is stuck (node-agent) | `kubectl -n velero get podvolumebackups`; restart the node-agent pod on that node |
| A fresh cluster, the newest backup is the one before the teardown | Expected after a rebuild | Take one now (below) |

## Mitigate
```bash
bash scripts/p7.sh backup          # an ad-hoc backup: items, the MLflow volume, the copy in us-west-2
```
If Velero can't run at all and the app is healthy, nothing is lost **yet**: the risk is only what changes until it runs
again. Write down what changes in the meantime (models released, see `git log`).

## Resolved when
A backup completes. The alert clears within a minute of Velero's next resync.

## Escalate
If no backup can be made within the working day: the backups in S3 stay locked and valid, but a loss now has an RPO
longer than promised. Tell whoever depends on the RPO.
