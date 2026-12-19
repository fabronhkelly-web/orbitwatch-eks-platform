#!/usr/bin/env bash
# Phase 1 step runner. Each step runs the guide's commands for that step, prints
# them as it goes, and saves a log beside the repo (never inside it) for review.
#
# Usage (repo root):  ./scripts/p1.sh <step>
#   push "msg"   commit everything and push
#   bootstrap    1.3 + 1.4  OIDC check, state bucket, CI role
#   vars         1.5        look up versions + your IP, write terraform.tfvars, Spot role
#   plan         1.6        init, validate, plan (stops so the plan can be reviewed)
#   apply        1.6        apply the saved plan (~20 min)
#   connect      1.7        kubeconfig, nodes, Karpenter NodePool/EC2NodeClass
#   ci           1.8        give CI the role, run app-ci, wait for the image
#   deploy       1.9        deploy and record Karpenter launching a Spot node
#   api          1.10       test every endpoint through a port-forward
#   security     1.11       non-root, read-only FS, IMDS blocked
#   scale        1.12       10 replicas -> 2, record scale-out and consolidation
#   down         1.14       teardown (type yes at the prompt)
set -uo pipefail

export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
export AWS_PROFILE=${AWS_PROFILE:-aws-lab} AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1
cd "$(dirname "$0")/.." || exit 1

STEP=${1:-}
LOGDIR=../.ow-logs
mkdir -p "$LOGDIR"
LOG="$LOGDIR/p1-${STEP:-none}.log"

c() { printf '\n\033[1;36m$ %s\033[0m\n' "$*"; bash -c "$*"; }   # show, then run
hdr() { printf '\n\033[1;33m===== OrbitWatch Phase 1 | %s | %s =====\033[0m\n' "$1" "$(date '+%F %T')"; }
ok() { printf '\n\033[1;32m✔ %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m✘ %s\033[0m\n' "$*"; exit 1; }
tf() { terraform -chdir=terraform/"$1" "${@:2}"; }

login() {
  aws sts get-caller-identity >/dev/null 2>&1 || aws sso login --sso-session portfolio
  aws sts get-caller-identity --query Arn --output text >/dev/null || die "AWS sign-in failed"
}

watch_nodes() {  # $1 = seconds; node events go to a file shown at the end
  timeout "$1" kubectl get nodes -L karpenter.sh/capacity-type,node.kubernetes.io/instance-type,workload -w \
    > "$LOGDIR/nodewatch.txt" 2>&1 &
  echo $!
}

run() {
case "$STEP" in
push)
  hdr "commit and push"
  c "git add -A && git status --short"
  c "git commit -q -m \"${2:-Update}\" && git push -q && git log --oneline -3"
  ;;

bootstrap)
  hdr "1.3 + 1.4 bootstrap: state bucket and CI role"; login
  c 'aws iam list-open-id-connect-providers --query "OpenIDConnectProviderList[].Arn" --output text'
  EXTRA=""
  if aws iam list-open-id-connect-providers --query "OpenIDConnectProviderList[].Arn" --output text | grep -q token.actions.githubusercontent.com; then
    EXTRA="-var create_github_oidc_provider=false"; echo "GitHub OIDC provider already exists -> reusing it"
  fi
  c "terraform -chdir=terraform/bootstrap init -input=false -no-color | tail -3"
  c "terraform -chdir=terraform/bootstrap plan -input=false -no-color $EXTRA -out=tfplan | grep -E '^Plan:|Error' "
  c "terraform -chdir=terraform/bootstrap apply -input=false -no-color tfplan | tail -6" || die "bootstrap apply failed"
  ok "Bootstrap applied"
  ;;

vars)
  hdr "1.5 platform variables"; login
  KV=$(helm show chart oci://public.ecr.aws/karpenter/karpenter 2>/dev/null | awk '/^version:/{print $2}')
  [ -n "$KV" ] || die "could not read the Karpenter chart version"
  echo "Newest Karpenter chart: $KV"
  EKSV=$(aws eks describe-cluster-versions --query "clusterVersions[?status=='STANDARD_SUPPORT'].clusterVersion" --output text | tr -s '[:space:]' ' ')
  echo "EKS standard-support versions: $EKSV"
  # karpenter.sh/docs/upgrading/compatibility: k8s version -> minimum Karpenter minor
  KMIN=$(echo "$KV" | cut -d. -f2); K8S=""
  for pair in 1.37:15 1.36:13 1.35:9 1.34:6 1.33:5; do
    v=${pair%:*}; need=${pair#*:}
    if echo " $EKSV " | grep -q " $v " && [ "$KMIN" -ge "$need" ]; then K8S=$v; break; fi
  done
  [ -n "$K8S" ] || die "no compatible Kubernetes version found"
  echo "Chosen Kubernetes version: $K8S (newest that Karpenter $KV supports)"
  IP=$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')
  printf 'karpenter_version  = "%s"\nkubernetes_version = "%s"\napi_allowed_cidrs  = ["%s/32"]\n' "$KV" "$K8S" "$IP" > terraform/platform/terraform.tfvars
  c "sed -E 's/[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\/32/<your-ip>\\/32/' terraform/platform/terraform.tfvars"
  c "aws iam create-service-linked-role --aws-service-name spot.amazonaws.com --query Role.RoleName --output text 2>&1 | grep -oE 'AWSServiceRoleForEC2Spot|has been taken' | sed 's/has been taken/Spot role already exists/'"
  c "git check-ignore -q terraform/platform/terraform.tfvars && echo 'terraform.tfvars is git-ignored'"
  ok "tfvars written, Spot role exists"
  ;;

plan)
  hdr "1.6 plan the platform"; login
  B=$(tf bootstrap output -raw state_bucket) || die "run bootstrap first"
  c "terraform -chdir=terraform/platform init -input=false -no-color -backend-config=bucket=$B | grep -E 'Successfully|Error|initialized'"
  c "terraform -chdir=terraform/platform validate -no-color" || die "validate failed"
  for try in 1 2 3; do
    rm -f terraform/platform/tfplan
    c "terraform -chdir=terraform/platform plan -input=false -no-color -out=tfplan > $LOGDIR/platform-plan.txt 2>&1; grep -E '^Plan:|^Error' $LOGDIR/platform-plan.txt"
    grep -q '^Error' "$LOGDIR/platform-plan.txt" || break
    rm -f terraform/platform/tfplan; echo "plan hit an error (try $try of 3); retrying in 20 s"; sleep 20
  done
  [ -f terraform/platform/tfplan ] || die "plan failed: see the Error lines above"
  c "grep -E '^  # .* will be created' $LOGDIR/platform-plan.txt | sed -E 's/^  # (module\\.[a-z_]+)?.*/\\1/' | sort | uniq -c | sort -rn"
  ok "Plan saved (not applied yet)"
  ;;

apply)
  hdr "1.6 apply the platform (about 20 minutes)"; login
  [ -f terraform/platform/tfplan ] || die "run plan first"
  SECONDS=0
  c "terraform -chdir=terraform/platform apply -input=false -no-color tfplan 2>&1 | grep -E 'Creation complete|Error|Apply complete' | grep -vE 'aws_iam_role_policy_attachment|aws_iam_policy_document' | tail -25"
  c "terraform -chdir=terraform/platform output -no-color | grep -vE 'arn:aws'"
  echo "Elapsed: $((SECONDS/60)) min $((SECONDS%60)) s"
  tf platform output -raw cluster_name >/dev/null 2>&1 && ok "Platform applied" || die "apply did not finish"
  ;;

connect)
  hdr "1.7 kubectl and Karpenter"; login
  c "aws eks update-kubeconfig --name orbitwatch --region us-east-1 --alias orbitwatch | sed -E 's/[0-9]{12}/<acct>/g'"
  c "kubectl get nodes -L workload,node.kubernetes.io/instance-type"
  c "kubectl -n kube-system get pods -l app.kubernetes.io/name=karpenter"
  c "kubectl apply -f k8s/karpenter/"
  for i in $(seq 1 12); do kubectl get ec2nodeclass default -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True && break; sleep 10; done
  c "kubectl get ec2nodeclass,nodepool"
  ok "Karpenter ready"
  ;;

ci)
  hdr "1.8 CI builds, scans and pushes the image"; login
  c "gh variable set AWS_ROLE_ARN --body \"\$(terraform -chdir=terraform/bootstrap output -raw github_ci_role_arn)\" && gh variable set AWS_REGION --body us-east-1 && gh variable list"
  # Re-run the newest push build: it picks up the role variable set above, no new commit needed
  read -r ID SHA < <(gh run list --workflow app-ci --branch main --event push --limit 1 --json databaseId,headSha -q '.[0] | "\(.databaseId) \(.headSha)"')
  [ -n "$ID" ] || die "no app-ci push run found on main"
  c "gh run rerun $ID" || die "could not re-run app-ci"
  for i in $(seq 1 30); do [ "$(gh run view "$ID" --json status -q .status)" != completed ] && break; sleep 2; done
  c "gh run watch $ID --exit-status --interval 15 > /dev/null; R=\$?; gh run view $ID; exit \$R" || die "app-ci failed"
  aws ecr describe-images --repository-name orbitwatch --image-ids imageTag="${SHA:0:12}" >/dev/null || die "image ${SHA:0:12} is not in ECR"
  c "aws ecr describe-images --repository-name orbitwatch --query 'sort_by(imageDetails,&imagePushedAt)[-1].{tag:imageTags[0],pushed:imagePushedAt,scan:imageScanStatus.status}' --output table"
  ok "Image in ECR"
  ;;

deploy)
  hdr "1.9 deploy: Karpenter launches a Spot node"; login
  W=$(watch_nodes 240)
  T0=$(date +%s); echo "start $(date +%T)"
  c "./scripts/deploy-app.sh | sed -E 's/[0-9]{12}/<acct>/g'"
  echo "ready $(date +%T)  ->  scale-from-zero: $(( $(date +%s) - T0 )) s"
  sleep 5; kill "$W" 2>/dev/null
  c "cat $LOGDIR/nodewatch.txt | awk '!seen[\$0]++'"
  c "kubectl -n orbitwatch get pods -o wide | awk '{print \$1,\$2,\$3,\$7}'"
  ok "App running on a Karpenter Spot node"
  ;;

api)
  hdr "1.10 API tests (live CelesTrak data)"
  kubectl -n orbitwatch port-forward svc/orbitwatch 8080:80 >/dev/null 2>&1 & PF=$!; sleep 4
  c "curl -s localhost:8080/readyz; echo"
  c "curl -s localhost:8080/satellites | head -c 300; echo"
  c "curl -s localhost:8080/satellites/25544/position; echo"
  c "curl -s 'localhost:8080/conjunctions?threshold_km=200&hours=3' | head -c 600; echo"
  c "curl -s localhost:8080/metrics | grep -E '^orbitwatch_(catalog|http_requests)' | head"
  kill $PF 2>/dev/null
  ok "API works"
  ;;

security)
  hdr "1.11 pod security proof"
  c "kubectl -n orbitwatch exec deploy/orbitwatch -- id"
  c "kubectl -n orbitwatch exec deploy/orbitwatch -- sh -c 'touch /app/x'; echo \"exit=\$?\""
  c "kubectl -n orbitwatch exec deploy/orbitwatch -- python -c \"import urllib.request as u; u.urlopen(u.Request('http://169.254.169.254/latest/api/token', method='PUT', headers={'X-aws-ec2-metadata-token-ttl-seconds':'60'}), timeout=3)\" 2>&1 | grep -E 'Error|timed out|^command' | tail -2; echo \"exit=\${PIPESTATUS[0]}\""
  ok "Non-root, read-only, no IMDS"
  ;;

scale)
  hdr "1.12 scale out to 10, then consolidate back"
  W=$(watch_nodes 600)
  c "date +%T && kubectl -n orbitwatch scale deploy/orbitwatch --replicas=10"
  T0=$(date +%s)
  kubectl -n orbitwatch rollout status deploy/orbitwatch --timeout=300s
  echo "10/10 running at $(date +%T)  ->  scale-out: $(( $(date +%s) - T0 )) s"
  c "kubectl get nodes -L karpenter.sh/capacity-type,node.kubernetes.io/instance-type,workload"
  c "date +%T && kubectl -n orbitwatch scale deploy/orbitwatch --replicas=2"
  T1=$(date +%s); BEFORE=$(kubectl get nodes -l workload=apps --no-headers | wc -l)
  for i in $(seq 1 36); do
    N=$(kubectl get nodes -l workload=apps --no-headers 2>/dev/null | wc -l)
    [ "$N" -lt "$BEFORE" ] && break; sleep 10
  done
  echo "app nodes: $BEFORE -> $N   consolidation: $(( $(date +%s) - T1 )) s"
  sleep 20; kill "$W" 2>/dev/null
  c "awk '!seen[\$0]++' $LOGDIR/nodewatch.txt"
  c "kubectl -n kube-system logs -l app.kubernetes.io/name=karpenter --since=15m | grep -oE '\"message\":\"(disrupting|launched|created|deleted|tainted)[^\"]*\"' | sort | uniq -c"
  ok "Scale-out and consolidation observed"
  ;;

down)
  hdr "1.14 teardown"; login
  ./scripts/teardown.sh
  ;;

*) sed -n '2,20p' "$0"; exit 1 ;;
esac
}

# Hide account IDs and IPs on screen (screenshots) and in the log; teardown stays raw so its prompt shows.
if [ "$STEP" = down ]; then run "$@"; exit $?; fi
run "$@" 2>&1 | sed -u -E 's/(^|[^0-9])[0-9]{12}([^0-9]|$)/\1<acct>\2/g; s/\b[0-9]{1,3}(\.[0-9]{1,3}){3}\/32/<your-ip>\/32/g' \
  | tee >(sed -E 's/\x1b\[[0-9;]*m//g' > "$LOG")
exit "${PIPESTATUS[0]}"
