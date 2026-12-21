#!/usr/bin/env bash
# Lint the charts and render them to plain YAML (one file per template) for Checkov.
# Checkov has no rules for Argo's Rollout kind and would skip it silently. Its pod spec is
# the same as a Deployment's, so the rendered copy is relabelled as one to get every check.
# Usage (repo root):  ./scripts/render-chart.sh <output-dir>
set -euo pipefail
OUT=${1:?output directory}
helm lint deploy/helm/orbitwatch
helm template orbitwatch deploy/helm/orbitwatch --namespace orbitwatch --output-dir "$OUT"
sed -i -z 's#apiVersion: argoproj.io/v1alpha1\nkind: Rollout#apiVersion: apps/v1\nkind: Deployment#' \
  "$OUT/orbitwatch/templates/rollout.yaml"
grep -q '^kind: Deployment' "$OUT/orbitwatch/templates/rollout.yaml"
# The ML charts, with the values Argo CD and the release workflow fill in, so that every
# template renders (the scorer's Rollout only exists once a model is pinned)
ML_SET=(--set bucket=orbitwatch-mlflow-111122223333)
MODEL_SET=(--set model.version=1 --set model.path=1/0123456789abcdef0123456789abcdef/artifacts/serving
  --set model.manifestSha256=0000000000000000000000000000000000000000000000000000000000000000)
helm lint deploy/helm/orbitwatch-ml "${ML_SET[@]}"
helm template orbitwatch-ml deploy/helm/orbitwatch-ml --namespace orbitwatch "${ML_SET[@]}" --output-dir "$OUT"
helm lint deploy/helm/orbitwatch-anomaly "${ML_SET[@]}" "${MODEL_SET[@]}"
helm template orbitwatch-anomaly deploy/helm/orbitwatch-anomaly --namespace orbitwatch "${ML_SET[@]}" "${MODEL_SET[@]}" --output-dir "$OUT"
sed -i -z 's#apiVersion: argoproj.io/v1alpha1\nkind: Rollout#apiVersion: apps/v1\nkind: Deployment#' \
  "$OUT/orbitwatch-anomaly/templates/rollout.yaml"
grep -q '^kind: Deployment' "$OUT/orbitwatch-anomaly/templates/rollout.yaml"
# Without a model the chart must still render (before the first release)
helm template orbitwatch-anomaly deploy/helm/orbitwatch-anomaly --namespace orbitwatch "${ML_SET[@]}" > /dev/null
helm lint deploy/helm/monitoring
helm template orbitwatch-monitoring deploy/helm/monitoring --namespace monitoring --output-dir "$OUT"
# The admission policy allows exactly one public image: the one the chart uses
IMAGE=$(sed -nE 's/^  image: (.*curl.*)$/\1/p' deploy/helm/orbitwatch/values.yaml)
grep -qF "'$IMAGE'" deploy/policies/restrict-image-sources.yaml || { echo "loadgen.image and restrict-image-sources.yaml differ"; exit 1; }
# ...and exactly one Velero image, the restore helper: the one Terraform installs (terraform/platform/backup.tf)
V=$(sed -nE '/variable "velero_version"/,/^}/s/^ *default *= *"(.*)"$/\1/p' terraform/platform/variables.tf)
D=$(sed -nE '/variable "velero_image_digest"/,/^}/s/^ *default *= *"(.*)"$/\1/p' terraform/platform/variables.tf)
[ -n "$V" ] && [ -n "$D" ] || { echo "velero_version or velero_image_digest not found in variables.tf"; exit 1; }
grep -qF "'docker.io/velero/velero:$V@$D'" deploy/policies/restrict-image-sources.yaml || { echo "the Velero image in variables.tf and restrict-image-sources.yaml differ"; exit 1; }
grep -qF "docker.io/velero/velero:$V@$D" deploy/policy-tests/pods.yaml || { echo "the policy tests don't use the Velero image Terraform installs"; exit 1; }
