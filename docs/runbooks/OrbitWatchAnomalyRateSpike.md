# OrbitWatchAnomalyRateSpike (ticket)

## What it means
For 10 minutes, model version `model_version` has flagged at least 5 percentage points more of the scored objects than
it flagged of its own training sample (1%, by construction of the threshold). A few real manoeuvres move it by a
fraction of a point; 5 points means something is wrong with **the model or the data**, or something very unusual
happened.

## Check
Grafana, **OrbitWatch model**: "Flagged share by model version" and "Drift (PSI)".

| Also seen | Cause | Do |
|---|---|---|
| Only the newest version, during a rollout | A bad model got past the gate (the canary analysis should abort it within ~3 minutes) | `kubectl argo rollouts get rollout orbitwatch-anomaly -n orbitwatch`; abort if it hasn't |
| OrbitWatchModelDrift firing too | The input changed, not the model | [OrbitWatchModelDrift](OrbitWatchModelDrift.md) |
| Flagged objects all from one launch | A real event (a breakup, a deployment from a carrier) | Check the news and the objects: `/satellites/<id>/anomaly` |
| Nothing else | The catalog snapshot is damaged | Look at the data CronJob's last logs |

## Mitigate
A bad model: go back to the previous one. A model release is a Git commit, so revert it:

```bash
git log --oneline -- deploy/helm/orbitwatch-anomaly/values.yaml
git revert <the release commit> && git push
```

Argo CD rolls the previous pin out as a canary like any release.

## Resolved when
The flagged share is back within 5 points of the expected one.

## Escalate
Not needed. Practised in `bash scripts/p6.sh bad-model`.
