# OrbitWatchTrainingFailed (ticket)

## What it means
A training Job (`orbitwatch-ml-train-*`) failed: it crashed, ran out of memory or time (20 minutes), or its Spot node
was taken away twice. Nothing serves differently: the model in production stays as it is.

A model **refused by the gate** is not a failure: the run succeeds, the version is registered with `gate=refused` and
is never released. This alert is about runs that didn't finish.

## Check
```bash
kubectl -n orbitwatch get jobs -l app=orbitwatch-ml-train
kubectl -n orbitwatch describe job <job_name>
```

```logql
{namespace="orbitwatch",app="orbitwatch-ml-train"} | json | level="error"
```

| What you see | Cause | Do |
|---|---|---|
| `OOMKilled` | The catalog grew past 2 GiB of working memory | Raise `train.resources.limits.memory` in the ml chart |
| `DeadlineExceeded` | Over 20 minutes: a slow node or MLflow | Look at the MLflow pod; run again |
| `ConnectionError` to `mlflow:5000` | MLflow is down or restarting | `kubectl -n orbitwatch get pods -l app=mlflow` |
| `no data snapshot` | The data CronJob has never succeeded | `kubectl -n orbitwatch get cronjob orbitwatch-ml-data` |
| Node gone (`Evicted`, Spot interruption) twice | `backoffLimit: 1` used up | Run again |

## Mitigate
Run it again once the cause is fixed: `bash scripts/p6.sh train`.

## Resolved when
The failed Job is cleaned up (6 hours after it finished) or you delete it after a successful run.

## Escalate
Not needed.
