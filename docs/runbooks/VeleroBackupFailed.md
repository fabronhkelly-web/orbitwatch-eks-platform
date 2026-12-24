# VeleroBackupFailed (ticket)

## What it means
The last backup of a schedule (`velero-orbitwatch-daily`), or the last ad-hoc one (`schedule` empty, e.g. before a drill), ended
`Failed` or `PartiallyFailed`. The earlier backups are still in S3, locked for 7 days and copied to us-west-2, so
**nothing is lost yet**. What is at risk is the next restore point: if tomorrow's backup fails too,
[VeleroBackupMissing](VeleroBackupMissing.md) follows once the newest good backup is 26 hours old.

How backups work here, and what is in them: [docs/dr](../dr/README.md).

## Check
```bash
velero backup get                                    # the newest first; STATUS, ERRORS, WARNINGS
velero backup describe <name> --details              # which items or pod volumes failed
velero backup logs <name> | grep -iE 'level=(error|warn)'
velero backup-location get                           # PHASE must be Available
kubectl -n velero get podvolumebackups -l velero.io/backup-name=<name>
```

| What you see | Cause | Do |
|---|---|---|
| `backup-location get` says `Unavailable` | Velero can't reach or use the bucket: role, KMS key or bucket policy | `kubectl -n velero logs deploy/velero \| grep -i accessdenied`; compare the role (terraform/platform/backup.tf) with the bucket policy (terraform/data/backup.tf) |
| `AccessDenied` on `PutObject`, BSL Available | The KMS key: `kms:GenerateDataKey` through S3 | Same as above, the `UseTheBackupKey` statement |
| A PodVolumeBackup `Failed`, `unable to find pod` or `pod is not running` | MLflow was restarting when the backup ran | Take one by hand (below) once MLflow is Ready |
| A PodVolumeBackup `Failed`, `repository password` or `unable to open repository` | `velero-repo-credentials` is not the key from Secrets Manager | [Repository key](#repository-key) |
| `PartiallyFailed`, item errors only | An object Velero couldn't read, usually a CRD that went away mid-backup | Read the item in `describe --details`; usually take one again |
| `Failed` with `validation` errors | The schedule's template was changed and is invalid | `kubectl -n velero get schedule velero-orbitwatch-daily -o yaml`; Terraform owns it |

### Repository key
File-system backups are encrypted by kopia with the password in Secrets Manager (`orbitwatch/velero-repository-password`,
data stack). External Secrets copies it to `velero/velero-repo-credentials`. If Velero started first, it wrote its
fixed default password there and External Secrets refuses to take the Secret over:

```bash
kubectl -n velero get externalsecret velero-repo-credentials       # READY must be True
kubectl -n velero get secret velero-repo-credentials -o jsonpath='{.metadata.ownerReferences[0].kind}{"\n"}'  # ExternalSecret
```
Before the first file-system backup, fix it with `bash scripts/p7.sh connect` (it deletes the default Secret and
restarts Velero). **After** backups were written with the wrong key, don't: the old backups need the key they were
written with. Escalate.

## Mitigate
Take a backup by hand, from the schedule's template, and watch it:

```bash
bash scripts/p7.sh backup          # or: velero backup create manual-$(date +%s) --from-schedule velero-orbitwatch-daily --wait
```

## Resolved when
The next backup of the same schedule completes (the alert is per schedule). A good ad-hoc backup does not clear a failed
scheduled one, but it does keep VeleroBackupMissing quiet.

## Escalate
When two scheduled backups in a row fail, or the backup location stays Unavailable: then the RPO is at risk.
