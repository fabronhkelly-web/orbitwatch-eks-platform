# OrbitWatchModelServerDown (ticket)

## What it means
For 5 minutes no pod of the anomaly scorer (`orbitwatch-anomaly`) has answered a metrics scrape, or none has a verified
model loaded. **Users still get positions**: the API waits at most 150 ms for the scorer, then answers with
`"anomaly": {"status": "unavailable"}`. Only the anomaly scores are missing.

It stays silent before the first model release, because the scorer's Service only exists once Git pins a model.

## Check
```bash
kubectl -n orbitwatch get rollout orbitwatch-anomaly
kubectl -n orbitwatch get pods -l app=orbitwatch-anomaly
kubectl -n orbitwatch exec deploy/loadgen -- curl -s http://orbitwatch-anomaly/readyz
```

```logql
{namespace="orbitwatch",app="orbitwatch-anomaly"} | json | result=~"refused|loaded"
```

| What you see | Cause | Do |
|---|---|---|
| Pods `Running`, `/readyz` says `refused` with `download: ...` | S3 unreachable, or the pinned object is gone | See [Download](#download) |
| `/readyz` says `refused` with any other reason | The artifact failed verification | [OrbitWatchModelIntegrity](OrbitWatchModelIntegrity.md) is firing too: go there |
| Pods `Pending` | No node (Karpenter) or no capacity | `kubectl describe pod`, Karpenter logs |
| `CrashLoopBackOff`, `OOMKilled` | The model or catalog doesn't fit in 768 MiB | `kubectl describe pod`; compare the model size in the model card |
| No pods, the Rollout is `Degraded` | Kyverno refused the image | [OrbitWatchPolicyDenied](OrbitWatchPolicyDenied.md) |

## Download
1. `download: NoCredentialsError` or `AccessDenied`: the Pod Identity association for the ServiceAccount
   `orbitwatch-anomaly` is missing or the role doesn't allow `mlflow/`. `terraform plan` in `terraform/platform` shows it.
2. `NoSuchKey`: the pinned path no longer exists in the bucket. The bucket is versioned: restore the object
   (`bash scripts/p6.sh tamper` shows how) or release a model that exists.
3. A timeout: the VPC's NAT gateway or the S3 endpoint. The pods retry every 30 s by themselves.

## Mitigate
Nothing to do for users: positions keep working. Once the cause is fixed, the pods load the model at their next retry
(30 s). They don't need a restart.

## Resolved when
`orbitwatch_anomaly_model_loaded` is 1 on the pods and `/readyz` says `ready`.

## Escalate
Not needed: this is a degraded feature, not an outage.
