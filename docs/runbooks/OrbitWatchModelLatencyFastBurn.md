# OrbitWatchModelLatencyFastBurn (page)

## What it means
Scoring requests (`/score` and `/satellites/{id}/anomaly`) are too slow: over 14.4% of them took over 200 ms, over the
last hour and the last 5 minutes. At that rate the 30-day budget (1% slow requests) is gone in about 2 days.

For users: the API waits 150 ms at most, then serves positions without a score, and stops asking for 30 s after a
failure. So positions stay fast; **scores go missing**.

## Check
```bash
kubectl argo rollouts get rollout orbitwatch-anomaly -n orbitwatch
kubectl -n orbitwatch top pods -l app=orbitwatch-anomaly
```

Grafana, **OrbitWatch model**: "Scoring latency p99" and "Inference time".

| What you see | Cause | Do |
|---|---|---|
| Started with a new model version | The model is bigger or slower (more trees, deeper) | Revert the release (see [OrbitWatchAnomalyRateSpike](OrbitWatchAnomalyRateSpike.md#mitigate)) |
| Inference time normal, request time high | CPU throttling, or too many objects per `POST /score` | `kubectl top`; raise the CPU request |
| One pod only | A noisy node | Delete the pod |

## Mitigate
Revert the last model release if it started with one; otherwise add replicas
(`replicas` in `deploy/helm/orbitwatch-anomaly/values.yaml`).

## Resolved when
The 5-minute window is back under the threshold (it clears within minutes of the fix).

## Escalate
If it isn't the model and isn't resources, to whoever owns the node pools.
