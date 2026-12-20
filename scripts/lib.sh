#!/usr/bin/env bash
# Shared by p2.sh, p3.sh and p4.sh (sourced, not run). The caller sets PHASE and STEP.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
export AWS_PROFILE=${AWS_PROFILE:-aws-lab} AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1
export PATH="$HOME/bin:$PATH"

VALUES=deploy/helm/orbitwatch/values.yaml
ISSUER=https://token.actions.githubusercontent.com
LOGDIR=../.ow-logs
mkdir -p "$LOGDIR"
LOG="$LOGDIR/p$PHASE-${STEP:-none}.log"
WEIGHTS="$LOGDIR/alb-weights.txt" # "<epoch> <canary weight>" per change, written by watch_rollout

c() { printf '\n\033[1;36m$ %s\033[0m\n' "$*"; bash -o pipefail -c "$*"; }   # show, then run
hdr() { printf '\n\033[1;33m===== OrbitWatch Phase %s | %s | %s =====\033[0m\n' "$PHASE" "$1" "$(date '+%F %T')"; }
ok() { printf '\n\033[1;32m✔ %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m✘ %s\033[0m\n' "$*"; exit 1; }
tf() { terraform -chdir=terraform/"$1" "${@:2}"; }

login() {
  aws sts get-caller-identity >/dev/null 2>&1 || aws sso login --sso-session portfolio
  aws sts get-caller-identity --query Arn --output text >/dev/null || die "AWS sign-in failed"
}

ro() { kubectl -n orbitwatch get rollout orbitwatch -o jsonpath="$1" 2>/dev/null; }
sync_main() { git pull -q --rebase --autostash origin main || die "could not update main"; }

# The running pod's image digest, from the cluster rather than from the manifest
running_digest() { kubectl -n orbitwatch get pod -l app=orbitwatch -o jsonpath='{.items[0].status.containerStatuses[0].imageID}' | grep -oE 'sha256:[0-9a-f]{64}'; }

# Fill in what is not committed (account ID, host) and apply the app's Argo CD Application
apply_app() {
  local repo host cert
  repo=$(tf platform output -raw ecr_repository_url) && host=$(tf platform output -raw app_host) \
    && cert=$(tf platform output -raw certificate_arn) || die "missing Terraform outputs"
  printf '\n\033[1;36m$ sed "<fill in the ECR URL, host and certificate ARN>" deploy/argocd/orbitwatch-app.yaml | kubectl apply -f -\033[0m\n'
  sed -e "s#IMAGE_REPOSITORY_PLACEHOLDER.*#$repo#" -e "s#APP_HOST_PLACEHOLDER.*#$host#" -e "s#CERTIFICATE_ARN_PLACEHOLDER.*#$cert#" \
    deploy/argocd/orbitwatch-app.yaml | kubectl apply -f - || die "could not apply the Application"
}

# The same for the monitoring Application. Only the owner's IP address may open Grafana
apply_monitoring() {
  local host cert cidr
  host=$(tf platform output -raw grafana_host) && cert=$(tf platform output -raw certificate_arn) || die "missing Terraform outputs"
  cidr=$(sed -nE 's/^api_allowed_cidrs *= *\["([^"]+)".*/\1/p' terraform/platform/terraform.tfvars)
  [[ "$cidr" == */32 ]] || die "api_allowed_cidrs in terraform.tfvars must start with your own x.x.x.x/32"
  printf '\n\033[1;36m$ sed "<fill in the host, certificate ARN and your IP>" deploy/argocd/monitoring-app.yaml | kubectl apply -f -\033[0m\n'
  sed -e "s#GRAFANA_HOST_PLACEHOLDER.*#$host#" -e "s#CERTIFICATE_ARN_PLACEHOLDER.*#$cert#" -e "s#ALLOWED_CIDR_PLACEHOLDER.*#$cidr#" \
    deploy/argocd/monitoring-app.yaml | kubectl apply -f - || die "could not apply the monitoring Application"
}

wait_app() {  # $1 = Argo CD Application  $2 = seconds. Sets APP_STATE
  local end=$(( $(date +%s) + $2 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    APP_STATE=$(kubectl -n argocd get application "$1" -o jsonpath='{.status.sync.status}/{.status.health.status}')
    [ "$APP_STATE" = Synced/Healthy ] && return 0
    sleep 3
  done
  return 1
}

commit_push() {  # $1 = file  $2 = message
  git commit -q -m "$2" ${COMMIT_TRAILER:+-m "$COMMIT_TRAILER"} -- "$1" || die "nothing to commit"
  git push -q origin HEAD:main || die "push failed"
  git --no-pager log --oneline -1
}

# True if every pod of ServiceAccount $2 in namespace $1 got Pod Identity credentials
has_creds() {
  kubectl -n "$1" get pod -o json | python -c 'import json, sys
pods = [p for p in json.load(sys.stdin)["items"] if p["spec"].get("serviceAccountName") == sys.argv[1]
        and "deletionTimestamp" not in p["metadata"]]
sys.exit(not pods or any("AWS_CONTAINER_CREDENTIALS_FULL_URI" not in json.dumps(p["spec"]) for p in pods))' "$2"
}

# curl from the load generator's pod, for cluster-internal URLs. The node firewall blocks the
# API server's proxy on these ports, and the monitoring images have no shell to exec into
in_cluster() { kubectl -n orbitwatch exec deploy/loadgen -- curl -s -m 20 "$@"; }
# shellcheck disable=SC2034 # the last two are used by p4.sh
PROM_URL=http://kps-prometheus.monitoring:9090 AM_URL=http://kps-alertmanager.monitoring:9093 LOKI_URL=http://loki.monitoring:3100

# First value of a PromQL query
prom() {
  in_cluster -G --data-urlencode "query=$1" "$PROM_URL/api/v1/query" \
    | python -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "no data")' | tr -d '\r'
}

# Push the same image with its manifest re-indented: identical layers, different digest, no
# signature. $1 = signed digest  $2 = temp dir  $3 = tag. Prints the new digest
push_unsigned() {
  local w mt; w=$(cygpath -m "$2")
  aws ecr batch-get-image --repository-name orbitwatch --image-ids imageDigest="$1" --output json > "$2/image.json" || return 1
  mt=$(python - "$w" <<'PY'
import json, sys
d = sys.argv[1]
image = json.load(open(d + "/image.json"))["images"][0]
open(d + "/unsigned.json", "w", newline="\n").write(json.dumps(json.loads(image["imageManifest"]), indent=1))
print(image["imageManifestMediaType"])
PY
) || return 1
  aws ecr put-image --repository-name orbitwatch --image-tag "$3" --image-manifest-media-type "${mt%$'\r'}" \
    --image-manifest "file://$w/unsigned.json" --query image.imageId.imageDigest --output text | tr -d '\r'
}

# Find the app's ALB, its HTTPS listener and the canary target group. Returns 1 if there is none
alb_setup() {
  local host tgs canary=orbitwatch-ping
  host=$(kubectl -n orbitwatch get ingress orbitwatch -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)
  [ -n "$host" ] || return 1
  ALB=$(aws elbv2 describe-load-balancers --query "LoadBalancers[?DNSName=='$host'].LoadBalancerArn" --output text | tr -d '\r')
  [ -n "$ALB" ] || return 1
  LISTENER=$(aws elbv2 describe-listeners --load-balancer-arn "$ALB" --query 'Listeners[?Port==`443`].ListenerArn' --output text | tr -d '\r')
  tgs=$(aws elbv2 describe-target-groups --load-balancer-arn "$ALB" --query 'TargetGroups[].TargetGroupArn' --output text | tr -d '\r')
  # The two Services take turns: the next canary is the one that is not stable now
  [ "$(ro '{.status.canary.stablePingPong}')" = ping ] && canary=orbitwatch-pong
  # shellcheck disable=SC2086 # one argument per ARN
  TG_CANARY=$(aws elbv2 describe-tags --resource-arns $tgs --output text \
    --query "TagDescriptions[?Tags[?Key=='ingress.k8s.aws/resource' && contains(Value, '$canary')]].ResourceArn" | tr -d '\r')
  [ -n "$LISTENER" ] && [ -n "$TG_CANARY" ]
}

# The canary's share in the live ALB rule, 0-100, asked from AWS
alb_canary_weight() {
  aws elbv2 describe-rules --listener-arn "$LISTENER" --output text \
    --query 'Rules[].Actions[].ForwardConfig.TargetGroups[].[TargetGroupArn,Weight]' 2>/dev/null \
    | tr -d '\r' | awk -v t="$TG_CANARY" '$1==t{w=$2} END{print w+0}'
}

# Hide account IDs and IPs on screen (screenshots) and in the log; teardown stays raw so its prompt shows
main() {
  if [ "$STEP" = down ]; then run "$@"; exit $?; fi
  run "$@" 2>&1 | sed -u -E 's/(^|[^0-9])[0-9]{12}([^0-9]|$)/\1<acct>\2/g; s/\b[0-9]{1,3}(\.[0-9]{1,3}){3}\/32/<your-ip>\/32/g' \
    | tee >(sed -E 's/\x1b\[[0-9;]*m//g' > "$LOG")
  exit "${PIPESTATUS[0]}"
}
