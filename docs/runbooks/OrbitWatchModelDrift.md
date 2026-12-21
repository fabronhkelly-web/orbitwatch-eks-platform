# OrbitWatchModelDrift (ticket)

## What it means
The objects scored in the last 15 minutes no longer look like the model's training sample, for one input (`feature`).
The measure is the **population stability index** (PSI) over the deciles of the training sample: under 0.1 is stable,
0.1-0.25 is worth watching, over 0.25 is a real shift. It needs at least 300 distinct objects in the window, so a few
odd requests can't fire it.

Nothing is down. The scores may be less trustworthy: the model judges new objects by an old picture of the catalog.

## Check
Grafana, dashboard **OrbitWatch model**, panel "Drift (PSI)": which feature, since when, all pods or one.

| Feature | Usual reason |
|---|---|
| `epoch_age_days` | The catalog snapshot the scorer uses is old: the data CronJob isn't running (`kubectl -n orbitwatch get cronjob orbitwatch-ml-data`) |
| `mean_motion`, `perigee_km`, `apogee_km` | A large launch (hundreds of objects in one shell), or someone posting element sets that aren't the catalog's |
| `bstar` | Solar activity: drag terms move together after a geomagnetic storm |
| `inclination`, `eccentricity` | Rare in the real catalog: suspect the input first |

```logql
{namespace="orbitwatch",app="orbitwatch-anomaly"} |= "POST /score"
```

## Mitigate
- Real catalog change: retrain on recent data. The nightly CronJob does it; to do it now,
  `bash scripts/p6.sh train`, then release the model if the gate passes (`bash scripts/p6.sh promote`).
- Odd input: find the caller. Only the API, the load generator and Prometheus may reach the scorer (NetworkPolicy).

## Resolved when
PSI is under 0.25 for 5 minutes, or a new model trained on the new population serves.

## Escalate
Not needed. Practised in `bash scripts/p6.sh drift`.
