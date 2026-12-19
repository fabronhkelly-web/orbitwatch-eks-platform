#!/usr/bin/env bash
# Phase 1 deploy: newest image in ECR (or the tag you pass) -> the orbitwatch namespace.
# Usage (repo root):  ./scripts/deploy-app.sh            # newest image
#                     ./scripts/deploy-app.sh 1a2b3c4d5e6f   # a specific tag
set -euo pipefail

REPO_URL=$(terraform -chdir=terraform/platform output -raw ecr_repository_url)
TAG=${1:-$(aws ecr describe-images --repository-name orbitwatch \
  --query 'sort_by(imageDetails,&imagePushedAt)[-1].imageTags[0]' --output text)}

if [ -z "$TAG" ] || [ "$TAG" = "None" ]; then
  echo "No image in ECR yet. Push to main and let app-ci finish first." >&2
  exit 1
fi
echo "Deploying ${REPO_URL}:${TAG}"

kubectl apply -f k8s/app/namespace.yaml
sed -e "s#IMAGE_PLACEHOLDER#${REPO_URL}:${TAG}#" -e "s#IMAGE_TAG_PLACEHOLDER#${TAG}#" k8s/app/deployment.yaml \
  | kubectl apply -f -
kubectl apply -f k8s/app/service.yaml
kubectl -n orbitwatch rollout status deploy/orbitwatch --timeout=300s
