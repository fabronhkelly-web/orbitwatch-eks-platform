# Model release requests

`request.json` asks [model-release.yml](../../.github/workflows/model-release.yml) to sign a trained model and pin it
in the scorer chart. `bash scripts/p6.sh promote` writes and commits it from the training run's output:

```json
{
  "model_version": "3",
  "serving_path": "1/<MLflow run id>/artifacts/serving",
  "manifest_sha256": "<SHA-256 of that run's manifest.json>",
  "override_gate": false
}
```

The workflow signs nothing unless the manifest in S3 has exactly that hash, names that version and path, every file
has the digest the manifest lists, and the training run's quality gate passed. `"override_gate": true` (with a
`"reason"`) releases a model the gate refused; it is only for the `bad-model` drill, where the canary analysis has to
stop it. The override is a warning in the run's log and stays in Git history.

A release is two commits: this request (by a person), then the pin in
`deploy/helm/orbitwatch-anomaly/values.yaml` (by the workflow). Roll back by reverting the pin commit.
