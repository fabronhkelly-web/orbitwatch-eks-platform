#!/usr/bin/env bash
# Tear down the platform stack. ORDER MATTERS: nodes launched by Karpenter are not in
# Terraform state. If the cluster is destroyed first, those EC2 instances are orphaned
# and keep billing (and block the VPC from deleting).
# The bootstrap stack (state bucket, OIDC role) is kept: it costs ~nothing.
# Since phase 7 so is the data stack (terraform/data: images, models, backups): a cluster loss
# must not take them with it. scripts/p7.sh down removes it after this script, at the very end.
# TEARDOWN_AUTO_APPROVE=yes skips terraform's own prompt: only scripts/p7.sh dr2 sets it, after
# the owner has typed the confirmation there.
set -euo pipefail
DESTROY_ARGS=()
[ "${TEARDOWN_AUTO_APPROVE:-}" = yes ] && DESTROY_ARGS=(-auto-approve)

# Network interfaces the VPC CNI attached to nodes can stay behind, detached ("available"), after
# their instance is terminated. Nothing deletes them, and they block the subnets and the node
# security group, so terraform destroy fails with DependencyViolation (phase 5 teardown: two,
# from Spot nodes Karpenter launched during game day 2). Only this cluster's CNI interfaces
# that are not attached to anything are deleted.
delete_leftover_enis() {
  local ids id
  ids=$(aws ec2 describe-network-interfaces \
    --filters Name=tag:cluster.k8s.amazonaws.com/name,Values=orbitwatch Name=tag:eks:eni:owner,Values=amazon-vpc-cni Name=status,Values=available \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text | tr -d '\r')
  for id in $ids; do
    echo "   deleting network interface $id, left by the VPC CNI on a terminated node"
    aws ec2 delete-network-interface --network-interface-id "$id"
  done
}

# A rerun after a destroy that stopped halfway finds no cluster: then kubectl has nothing to
# reach, and steps 1 and 2 are skipped. Any other error (an expired login) stops here, so a
# cluster that still exists is never skipped by mistake.
if STATUS=$(aws eks describe-cluster --name orbitwatch --query cluster.status --output text 2>&1); then
  STATUS=$(tr -d '\r' <<< "$STATUS")
elif grep -q ResourceNotFoundException <<< "$STATUS"; then
  STATUS=GONE
else
  echo "Can't tell whether the cluster exists: $STATUS"; exit 1
fi

if [ "$STATUS" != ACTIVE ]; then
  echo "1/4 and 2/4 skipped: the EKS cluster is ${STATUS}, so there is nothing for kubectl to remove."
  echo "   Load balancers, DNS records or Karpenter instances it left are reported by the checks at the end"
else
echo "1/4 Removing the app"
# The Argo CD Application goes first (cascade), or selfHeal would re-create what we delete
if kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
  # Phase 6: the scorer and the ML jobs live in the app's namespace; they go before it
  kubectl -n argocd delete application orbitwatch-anomaly --ignore-not-found --wait=true --timeout=300s
  kubectl -n argocd delete application orbitwatch-ml --ignore-not-found --wait=true --timeout=180s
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
fi
# The Node objects go before the instances finish terminating, and only then are the CNI's
# interfaces detached. Wait for the instances, then clean up.
for i in $(seq 1 31); do
  n=$(aws ec2 describe-instances \
    --filters Name=tag:eks:eks-cluster-name,Values=orbitwatch Name=tag-key,Values=karpenter.sh/nodepool Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down \
    --query 'length(Reservations[].Instances[])' --output text | tr -d '\r')
  [ "$n" = 0 ] && break
  [ "$i" = 31 ] && { echo "Karpenter instances still not terminated after 5 minutes: check EC2"; exit 1; }
  echo "   waiting for ${n} Karpenter instance(s) to terminate..."; sleep 10
done
delete_leftover_enis

echo "3/4 terraform destroy (about 15 minutes)"
# The system nodes are terminated during the destroy itself, so their interfaces can only be
# cleaned up after it fails on them: then clean up and try once more.
if ! terraform -chdir=terraform/platform destroy "${DESTROY_ARGS[@]}"; then
  echo "   destroy failed: removing leftover network interfaces, then trying once more"
  delete_leftover_enis
  terraform -chdir=terraform/platform destroy "${DESTROY_ARGS[@]}"
fi
# The model bucket, the images and the backups are in the data stack since phase 7, and stay
echo "   kept: the data stack (images, model bucket, backups and their replica)"

echo "4/4 Checking for orphaned instances"
aws ec2 describe-instances \
  --filters "Name=tag:eks:eks-cluster-name,Values=orbitwatch" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query "Reservations[].Instances[].[InstanceId,InstanceType,State.Name]" --output text
echo "Done. If anything printed above, terminate it: aws ec2 terminate-instances --instance-ids <id>"
