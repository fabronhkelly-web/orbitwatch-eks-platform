#!/usr/bin/env bash
# Lint the two charts and render them to plain YAML (one file per template) for Checkov.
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
helm lint deploy/helm/monitoring
helm template orbitwatch-monitoring deploy/helm/monitoring --namespace monitoring --output-dir "$OUT"
# The admission policy allows exactly one public image: the one the chart uses
IMAGE=$(sed -nE 's/^  image: (.*curl.*)$/\1/p' deploy/helm/orbitwatch/values.yaml)
grep -qF "'$IMAGE'" deploy/policies/restrict-image-sources.yaml || { echo "loadgen.image and restrict-image-sources.yaml differ"; exit 1; }
