#!/usr/bin/env bash
# Tear down the platform stack. ORDER MATTERS: nodes launched by Karpenter are not in
# Terraform state. If the cluster is destroyed first, those EC2 instances are orphaned
# and keep billing (and block the VPC from deleting).
# The bootstrap stack (state bucket, OIDC role) is kept: it costs ~nothing.
set -euo pipefail

echo "1/4 Removing the app"
kubectl delete namespace orbitwatch --ignore-not-found --wait=true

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
