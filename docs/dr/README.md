# Disaster recovery

The plan was written before any drill. The results table at the end holds what was measured.

## Targets

| What | RTO | RPO | Why |
|---|---|---|---|
| Anything in Git: Terraform, Helm charts, policies, dashboards, alert rules, the released model's pin and signed request | (rebuilt) | **0** | A commit is the backup. GitHub is the copy outside AWS. |
| The app after a namespace loss (DR1) | **15 min** | **24 h** | Velero restores into the running cluster. Detection takes 2 to 5 minutes; the restore itself takes minutes. |
| The app from an empty region: VPC, EKS and add-ons gone (DR2) | **30 min** | **24 h** | Terraform and Argo CD rebuild the platform, then Velero restores the state. EKS control-plane creation alone takes 10 to 15 minutes. |
| Cluster state that is not in Git (below) | as above | **24 h** | A daily backup at 03:00 UTC, plus an on-demand backup before risky work. |
| Container images, model artifacts, backups | survive | **0** | They live in the separate `terraform/data` stack, which a platform teardown does not touch. |
| Prometheus metrics, Loki logs | **lost** | lost | Accepted. See below. |

RPO 24 h is the gap between scheduled backups. For a drill, the run takes a backup first, so the RPO it measures is minutes. Both are reported.

## What is rebuilt and what is restored

| State | Where it lives | How it comes back |
|---|---|---|
| VPC, EKS, node pools, IAM, Pod Identity, KMS, DNS, certificates, add-ons | `terraform/platform` | `terraform apply` |
| Everything deployed in the cluster: the app, scorer, MLflow, jobs, policies, monitoring | `deploy/` in Git | Argo CD syncs it |
| Images: the app, ML jobs, scorer (by digest), with their signatures | ECR (`terraform/data`) | Survive; restored pods pull the same digests |
| Model artifacts and signed manifests | S3 model bucket (`terraform/data`) | Survive |
| **TLE cache**: the `orbitwatch-tle` ConfigMap's `data` (not in Git by design) | etcd | **Velero** (resource backup). Without it, the API has nothing to serve until the next CelesTrak refresh, and none if CelesTrak is down. |
| **MLflow registry and run metadata**: SQLite on an `emptyDir` | the MLflow pod's volume | **Velero file-system backup** (kopia, opt-in annotation `backup.velero.io/backup-volumes: db`). The fallback is `scripts/mlflow-restore.sh`, which re-registers the models from S3 but loses run history and aliases. |
| Argo Rollouts and Argo CD history: revisions, ReplicaSets, analysis templates | etcd | **Velero**. Old AnalysisRuns and Jobs are kept in the backup but not restored, so a finished canary or job doesn't run again. |
| Secrets: the API admin key, Grafana's admin, the kopia key | AWS Secrets Manager | **Not backed up.** External Secrets writes them again, so no secret value is ever stored in a backup. |
| Prometheus TSDB, Loki chunks | EBS volumes | **Lost.** Metrics and logs describe the old cluster; alerting needs only fresh data. Their retention is 24 h anyway. Keeping them would mean a remote-write or S3 setup costing more than this lab is worth. |
| Kyverno policy reports, VPA checkpoints, Endpoints, TargetGroupBindings | etcd | Excluded: the controllers regenerate them. A restored TargetGroupBinding would point at a target group that no longer exists. |

## Backups that a compromised cluster can't destroy

Velero writes to `orbitwatch-velero-<account>` in us-east-1. Three independent layers protect what it writes:

1. **IAM: Velero's role (Pod Identity) can only add.** It can put, get and delete *current* objects, which Velero needs to expire backups. It cannot `DeleteObjectVersion`, change retention, bypass governance, or touch the bucket's configuration. A "deleted" backup leaves its versions behind.
2. **S3 Object Lock, governance mode, 7 days.** Every version is locked when it is written. Deleting a locked version needs `s3:BypassGovernanceRetention`, even for the account's administrator.
3. **The bucket policy** denies the bypass, and every change to versioning, lifecycle, replication, lock settings or the policy itself, to everyone except the SSO administrator role and root.

On top of that:
- **S3 Cross-Region Replication** copies every version to `orbitwatch-velero-replica-<account>` in **us-west-2**, encrypted with a KMS key in that region and locked the same way. Delete markers are not replicated, so deleting in us-east-1 doesn't delete in us-west-2.
- **CloudTrail** (`orbitwatch-backup-audit`) records every write and delete on backup objects as S3 data events, including refused ones. The log goes to an encrypted bucket and to CloudWatch Logs (`/orbitwatch/backup-audit`) with file validation on. No organisation trail exists in this account, so the trail is part of the stack.
- The **kopia repository key** is in Secrets Manager, not Velero's built-in default. The backup data is encrypted with a key the cluster doesn't hold at rest.

### Why governance mode and not compliance mode

| | Governance (chosen) | Compliance |
|---|---|---|
| Cluster credential stolen | Can't delete or shorten the lock (no bypass permission) | Same |
| Account administrator | Can delete with an explicit bypass, which is logged | **Nobody can delete until the retention ends**, not even root |
| Lab teardown | `p7.sh down` empties the buckets with the bypass, the same day | Buckets must stay (and be paid for) until each version's lock expires |
| A mistake in the retention setting | Fixable | Permanent for the locked versions |

The threat this protects against is the cluster, and governance mode stops it completely. Compliance mode adds protection against a compromised administrator. That matters for regulated retention (SEC 17a-4, for example), but here it would make every teardown leave billable buckets behind for a week. In production with a records requirement, the choice would be compliance mode, a longer retention, and the replica in a separate account.

This follows the owner's earlier project, [aws-backup-dr-vault-lock](https://github.com/fabronhkelly-web/aws-backup-dr-vault-lock). There AWS Backup Vault Lock also ran in governance mode, for the same teardown reason.

## Restoring when Argo CD is running

Argo CD auto-syncs the `orbitwatch` namespace with `selfHeal` and `CreateNamespace=true`. After a namespace loss it re-creates everything from Git within a minute: an **empty** TLE cache, an **empty** MLflow database and a fresh Rollout history. Velero skips objects that already exist. So if Argo CD gets there first, the restore brings back almost nothing, and the result looks healthy while the state is gone.

**Decision: freeze, restore everything, unfreeze.**

1. Remove `automated` from the three Applications that own the namespace (`orbitwatch`, `orbitwatch-ml`, `orbitwatch-anomaly`), and stop any sync already running.
2. Delete whatever Argo CD re-created before the freeze: a fresh copy of Git without the state.
3. `velero restore` the whole namespace from the backup.
4. When the app, scorer and MLflow are ready, apply the Applications again (auto-sync on). The restored objects carry Argo CD's tracking annotations and match Git, so they are adopted as Synced and nothing is replaced.

The alternative was to restore only what Git doesn't hold: the ConfigMap's data and the MLflow volume. It was rejected. A volume can only be restored together with the pod that mounts it. The Rollout history and revisions would be lost. It would also need a custom list of resources that goes stale as the charts change.

After a full cluster loss (DR2), the order is: Terraform, then the Kyverno policies (so restored pods are admitted by the same rules), then `velero restore`, then the app's Application at once (it brings this platform's certificate and host to the restored Ingress), then the rest. Argo CD never runs against an empty namespace. Restored pods whose ALB readiness gate names a target group that no longer exists are recreated; they hold no state.

## Restored pods still pass Kyverno

Kyverno guards `orbitwatch`, and Velero's restore is no exception. Restored pods use the same signed image digests, so the signature policies admit them. For a file-system restore, Velero adds an init container named `restore-wait` that runs its own image. The image policy allows exactly that: an init container with that name, running `docker.io/velero/velero:v1.18.5` pinned by digest. It is not allowed as a regular container, under another name, or unpinned. Each case has a policy test (`deploy/policy-tests`). The helper runs non-root, read-only, with no capabilities (`fs-restore-action-config`).

The node-agent reads pod volumes from the node's filesystem (hostPath), not over the network, so no NetworkPolicy change was needed.

## MLflow consistency

The file-system backup of the SQLite file is crash-consistent: a copy taken while a write is in progress may need SQLite's own journal recovery. Velero's pre-backup hooks would need `exec` into the pod, which the `restrict-pod-exec` policy forbids. Training and promotion are short and run on demand, so no write is in flight at 03:00 or during a drill. If a restored database doesn't open, `scripts/mlflow-restore.sh` rebuilds the registry from S3.

## Alerts

| Alert | Fires when | Runbook |
|---|---|---|
| `VeleroBackupFailed` | the last backup of a schedule ended Failed or PartiallyFailed (5 min) | [VeleroBackupFailed](../runbooks/VeleroBackupFailed.md) |
| `VeleroBackupMissing` | no successful backup for 26 h, or none at all (15 min) | [VeleroBackupMissing](../runbooks/VeleroBackupMissing.md) |

## Drills

Run with `scripts/p7.sh`. Each one states its hypothesis, takes its own backup first, measures from the moment of loss, and compares the state before and after: the cache hash, the pinned model, the scorer's verification, the MLflow versions, the champion alias, and the run count.

| Drill | What happens | Measured from / to |
|---|---|---|
| **DR1** accidental deletion | `kubectl delete namespace orbitwatch`. Detection by `OrbitWatchDown`, then freeze, restore, unfreeze. | deletion → HTTPS 200 from the API; deletion → state verified |
| **DR2** full cluster loss | The platform is destroyed (the data stack stays), then rebuilt with Terraform and restored. The rebuild must show the same Plan line the owner approved. | platform gone → HTTPS 200 serving the restored model and registry |
| **DR3** backup tampering | A pod with Velero's ServiceAccount tries to delete a locked version, bypass the lock, shorten it, and change the bucket. Then the administrator tries without the bypass. | Every attempt refused; the refusals found in CloudTrail |

## Results

Measured on 2026-12-23 with `scripts/p7.sh` (timelines in the run logs).

| | Target | Measured | Notes |
|---|---|---|---|
| DR1: time to detect | 5 min | **2m41s** | `OrbitWatchDown` paged (email). Argo CD saw the deletion in 3 s |
| DR1: RTO (HTTPS 200) | 15 min | **5m21s** | Freeze 2m58s after the deletion, restore to ready 2m21s, unfreeze 27 s |
| DR1: RPO | 24 h (drill: minutes) | **32 s** | Pre-drill backup |
| DR1: state verified | same cache, model and registry | **all the same** | Cache hash, pinned model 1 verified on 3/3 scorer pods, MLflow version 1, champion alias, 1 run; 0 Kyverno refusals |
| DR2: RTO (empty region → HTTPS 200) | 30 min | **43m25s** (about 25 min without the stall) | Missed: an 18-minute stall from two restore bugs, below. The estimate is the measured steps plus the fixed path's measured times, not a second run |
| DR2: of which EKS and add-ons | | **17m31s** | `terraform apply` of the same 162 resources the owner approved |
| DR2: of which the restore | | **52 s** to restored, then the stall | Restore started at +19m47s and finished at +20m39s, with the volume restored |
| DR2: RPO | 24 h (drill: minutes) | **31 s** | Pre-drill backup, checked in us-west-2 |
| DR2: state verified | same as the backup | cache **newer**, model **same**, registry **empty in the backup** | See below |
| DR3: refused for the cluster's role | all | **5 of 5** | Delete a version, delete with the bypass, change retention: IAM (no identity-based policy). Lifecycle and lock settings: the bucket policy (explicit deny) |
| DR3: refused for the administrator without the bypass | yes | **yes** | "Access Denied because object protected by object lock"; the version stayed |
| DR3: in CloudTrail | yes | **4 of 4 object-level attempts** | In `/orbitwatch/backup-audit` within 2 to 5 minutes. The two bucket-level calls are management events, outside this data-event trail |
| Replica in us-west-2 | every backup | **every backup checked** | `REPLICA`, GOVERNANCE lock with the same retain-until date, KMS |

### What went wrong in DR2, and what changed

1. **The restored Ingress named the old cluster's certificate.** Terraform recreated the ACM certificate with a new ARN. The Ingress came back from the backup with the old one, so the load balancer controller failed `CertificateNotFound` and created no ALB. The ARN is filled in by the app's Argo CD Application, which the runner only applied *after* waiting for the app to be ready: a deadlock.
2. **The restored API pods kept the old ALB's readiness gate.** They carry a gate named after the old cluster's target group. The new cluster's TargetGroupBindings have new names, so the gate could never pass, even once the ALB existed.
3. **Not a cause, but it looked like one:** the restore ended `PartiallyFailed` with "node-agent pod is not running in node …". Karpenter launched a node for the restored pods, and the restore checked it seconds before its node-agent started. MLflow's volume restore then completed on that node (DR1 hit the same race). The runner now waits for every node-agent before restoring, and waits for every volume restore to complete afterwards. If one fails, it deletes MLflow and restores its Deployment, ReplicaSet and pod (and so its volume) on their own.

Fixed by hand at +37 min: apply the app's Application (new certificate, ALB up 22 s later), then delete the 4 stateless API pods so the webhook gave them the new gates (Ready 60 s later). The runner now does both steps right after the restore (`fix_stale_gates`). It also restarts Grafana if it has been waiting for its secret, and `dr2-finish` finishes an interrupted drill on the drill's clock.

**Why "about 25 min":** +20m39s restore done, plus about 1.5 min for the Application, ALB and pods (measured above), plus about 2 min of gitops and the first HTTPS 200 (measured in the finish). Still inside the 30 min target, but this is not a measured run. Most of it is EKS and the add-ons (17.5 min), which is the honest floor for a rebuild in a new region.

### The registry was already empty before DR2

DR2's pre-drill snapshot shows MLflow with no versions and no champion alias. The right-sizing change gave MLflow new requests, which replaced its pod at about 17:56. Its SQLite registry is on an `emptyDir` (the Phase 6 open item), so the new pod started empty, and the backup at 18:58 faithfully held an empty registry. DR2 restored exactly that. `scripts/mlflow-restore.sh` then rebuilt the registry from the signed manifests in S3: version 1, gate metrics, champion → 1. The run history is gone.

The scorer was never affected: it loads the model Git pins, from S3, and verifies its signature. The runner now refuses to start a drill when a pinned model has an empty registry (`baseline_whole`), and `rightsize-after` rebuilds the registry after MLflow restarts. The lasting fix is the one Phase 6 named: MLflow on a database that outlives the pod.

The catalog came back newer, not lost: Argo CD's sync ran the chart's `orbitwatch-tle-refresh-sync` job after the restore. The size and the 11 satellites are the same, but the hash differs. The comparison now accepts a different hash only when a refresh job ran after the restore.
