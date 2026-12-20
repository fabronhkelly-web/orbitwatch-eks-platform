#!/usr/bin/env bash
# Tear down the platform stack. ORDER MATTERS: nodes launched by Karpenter are not in
# Terraform state. If the cluster is destroyed first, those EC2 instances are orphaned
# and keep billing (and block the VPC from deleting).
# The bootstrap stack (state bucket, OIDC role) is kept: it costs ~nothing.
set -euo pipefail

echo "1/4 Removing the app"
# The Argo CD Application goes first (cascade), or selfHeal would re-create what we delete
if kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
  kubectl -n argocd delete application orbitwatch-monitoring --ignore-not-found --wait=true --timeout=180s
  kubectl -n argocd delete application orbitwatch --ignore-not-found --wait=true --timeout=300s
fi
# The app and Grafana share one ALB, which goes when both Ingresses are gone.
# Deleting an Ingress makes the load balancer controller remove the ALB and ExternalDNS remove
# the DNS record. Both controllers must still be running for that, so wait here: an ALB left
# behind keeps billing and blocks the VPC from deleting.
APP_HOST=$(terraform -chdir=terraform/platform output -raw app_host 2>/dev/null || true)
GRAFANA_HOST=$(terraform -chdir=terraform/platform output -raw grafana_host 2>/dev/null || true)
ZONE_ID=$(terraform -chdir=terraform/platform output -raw hosted_zone_id 2>/dev/null || true)
if [ -n "$APP_HOST" ] && [ -n "$ZONE_ID" ]; then
  for i in $(seq 1 61); do
    albs=$(aws elbv2 describe-load-balancers --query "length(LoadBalancers[?starts_with(LoadBalancerName, 'k8s-orbitwat')])" --output text | tr -d '\r')
    # ExternalDNS's records (A, AAAA, TXT); the certificate's CNAME belongs to Terraform
    records=$(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
      --query "length(ResourceRecordSets[?(contains(Name, '$APP_HOST') || contains(Name, '${GRAFANA_HOST:-$APP_HOST}')) && Type != 'CNAME'])" --output text | tr -d '\r')
    [ "$albs" = 0 ] && [ "$records" = 0 ] && break
    [ "$i" = 61 ] && { echo "The ALB or its DNS record is still there after 10 minutes: check the controllers' logs"; exit 1; }
    echo "   waiting for ${albs} ALB(s) and ${records} DNS record(s)..."; sleep 10
  done
fi
if kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
  kubectl -n argocd delete application orbitwatch-policies --ignore-not-found --wait=true --timeout=120s
fi
if kubectl get crd rollouts.argoproj.io >/dev/null 2>&1; then
  kubectl -n orbitwatch delete rollouts.argoproj.io --all --ignore-not-found --wait=true --timeout=300s
fi
kubectl delete namespace orbitwatch --ignore-not-found --wait=true
# Kyverno goes while the network is still up, without its pre-delete jobs (they need to pull an
# image). Terraform then finds the release gone and drops it from the state. Its webhooks are not
# part of the release; wait for the pods first, or the controller would write them again.
helm uninstall kyverno -n kyverno --no-hooks --ignore-not-found
kubectl -n kyverno wait --for=delete pod --all --timeout=120s || true
webhooks=$(kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | tr -d '\r' | grep '/kyverno-' || true)
# shellcheck disable=SC2086 # one word per webhook
[ -z "$webhooks" ] || kubectl delete $webhooks --ignore-not-found

echo "2/4 Removing NodePools so Karpenter drains and terminates its nodes"
kubectl delete nodepools --all --ignore-not-found
for _ in $(seq 1 60); do
  n=$(kubectl get nodes -l karpenter.sh/nodepool --no-headers 2>/dev/null | wc -l)
  [ "$n" -eq 0 ] && break
  echo "   waiting for ${n} Karpenter node(s)..."; sleep 10
done
kubectl delete ec2nodeclasses --all --ignore-not-found

echo "3/4 terraform destroy (about 15 minutes)"
terraform -chdir=terraform/platform destroy

echo "4/4 Checking for orphaned instances"
aws ec2 describe-instances \
  --filters "Name=tag:eks:eks-cluster-name,Values=orbitwatch" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query "Reservations[].Instances[].[InstanceId,InstanceType,State.Name]" --output text
echo "Done. If anything printed above, terminate it: aws ec2 terminate-instances --instance-ids <id>"
