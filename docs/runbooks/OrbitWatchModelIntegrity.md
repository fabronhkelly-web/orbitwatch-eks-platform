# OrbitWatchModelIntegrity (page)

## What it means
A scorer pod refused the model artifact Git pins. Before it loads anything, the scorer checks, in this order:

| `reason` | Check that failed | Likely cause |
|---|---|---|
| `pin` | The manifest's SHA-256 is the one in `deploy/helm/orbitwatch-anomaly/values.yaml` | **The manifest in S3 was changed or replaced** |
| `signature` | The manifest has a valid Sigstore signature from `model-release.yml` on `main` | A manifest nobody released, or a signature from another workflow |
| `version` | The manifest names the pinned model version | Someone pinned a path of another version |
| `digest` | Every file has the SHA-256 the manifest lists | **The model file in S3 was changed** |
| `manifest` | The manifest is well formed and its features are known | A broken or hand-made manifest |
| `untrusted` | The model file has nothing but the allowed types (skops, no pickle) | A model file built to run code on load |

Treat it as a **security event** until shown otherwise: the bucket holds the model, and only MLflow and CI may write
to it. The pod that refused serves no model (its `/readyz` is 503); pods that loaded it earlier keep the verified copy
they have in memory.

## Check
```logql
{namespace="orbitwatch",app="orbitwatch-anomaly"} | json | result="refused"
```

The `detail` field names the file and the two hashes. Then who wrote it:

```bash
aws s3api list-object-versions --bucket "$ML_BUCKET" --prefix "<serving path from values.yaml>" \
  --query 'Versions[].{key:Key,version:VersionId,when:LastModified,latest:IsLatest}' --output table
```

CloudTrail data events are not enabled for the bucket (cost), so the S3 versions and the roles that may write
(`mlflow` and the CI role's `manifest.sigstore.json` only) are what there is. Look at
[OrbitWatchSecurityEvent](OrbitWatchSecurityEvent.md) for the role and session queries.

## Mitigate
1. **Don't restart the pods that still serve.** They hold the last verified model in memory.
2. Put the released version back: S3 keeps every version of every object.
   ```bash
   aws s3api copy-object --bucket "$ML_BUCKET" --key <key> \
     --copy-source "$ML_BUCKET/<key>?versionId=<the version before the change>"
   ```
   The refusing pods retry every 30 s and load it once it matches.
3. If the change came from a role that should not have written it, follow
   [OrbitWatchSecurityEvent](OrbitWatchSecurityEvent.md) before anything else.

Never "fix" it by changing the pin in Git to the new hash: the pin is what makes a changed file visible.

## Resolved when
`orbitwatch_anomaly_model_refused` is 0 for every reason on every pod, and you know who changed the file and why.

## Escalate
Always, to the security owner, with the S3 versions and the log lines. Practised in `bash scripts/p6.sh tamper`.
