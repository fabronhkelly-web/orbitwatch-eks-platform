#!/usr/bin/env bash
# Phase 2 step runner: same structure, masking and logs as p1.sh.
#
# Usage (repo root):  bash scripts/p2.sh <step>
#   setup             install cosign + the Rollouts plugin (pinned), mask the account ID in CI logs
#   rebuild           plan the platform with the add-ons (stops so the plan can be reviewed)
#   rebuild-apply     apply the saved plan (~20 min)
#   connect           kubeconfig, Karpenter NodePool/EC2NodeClass, add-on pods
#   gitops            build the first image if needed, apply the Argo CD Application
#   release-good      push an app change, follow it through CI, Argo CD and the canary
#   release-bad       push a config that returns 30% errors, record the automatic rollback, revert
#   verify-signature  cosign verify the running image; show that an unsigned one fails
#   ui                port-forward the Argo CD UI (8081) and the Rollouts dashboard (3100)
#   ui-stop           stop those port-forwards
#   down              teardown (type yes at the prompt)
set -uo pipefail

export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
export AWS_PROFILE=${AWS_PROFILE:-aws-lab} AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1
export PATH="$HOME/bin:$PATH"
cd "$(dirname "$0")/.." || exit 1

COSIGN_VERSION=v3.1.7
ROLLOUTS_VERSION=v1.11.0
VALUES=deploy/helm/orbitwatch/values.yaml
ISSUER=https://token.actions.githubusercontent.com

STEP=${1:-}
LOGDIR=../.ow-logs
mkdir -p "$LOGDIR"
LOG="$LOGDIR/p2-${STEP:-none}.log"

c() { printf '\n\033[1;36m$ %s\033[0m\n' "$*"; bash -o pipefail -c "$*"; }   # show, then run
hdr() { printf '\n\033[1;33m===== OrbitWatch Phase 2 | %s | %s =====\033[0m\n' "$1" "$(date '+%F %T')"; }
ok() { printf '\n\033[1;32m✔ %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m✘ %s\033[0m\n' "$*"; exit 1; }
tf() { terraform -chdir=terraform/"$1" "${@:2}"; }

login() {
  aws sts get-caller-identity >/dev/null 2>&1 || aws sso login --sso-session portfolio
  aws sts get-caller-identity --query Arn --output text >/dev/null || die "AWS sign-in failed"
}

# $1 = owner/repo  $2 = version  $3 = file  $4 = checksum file  $5 = name in ~/bin
install_tool() {
  [ -x "$HOME/bin/$5" ] && return
  local d; d=$(mktemp -d)
  gh release download "$2" -R "$1" -p "$3" -p "$4" -D "$(cygpath -m "$d")" || die "download of $5 failed"
  (cd "$d" && grep -E " \*?$3\$" "$4" | sha256sum -c -) || die "checksum of $5 does not match"
  mkdir -p "$HOME/bin" && cp "$d/$3" "$HOME/bin/$5" && rm -r "$d"
}

ro() { kubectl -n orbitwatch get rollout orbitwatch -o jsonpath="$1" 2>/dev/null; }

# A PromQL query from inside the pod: the node firewall blocks the API server proxy on port 9090
prom() {
  local q; q=$(python -c 'import sys,urllib.parse as u; print(u.quote(sys.argv[1], safe=""))' "$1")
  kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- wget -qO- "http://localhost:9090/api/v1/query?query=$q" \
    | python -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "no data")'
}

sync_main() { git pull -q --rebase --autostash origin main || die "could not update main"; }

commit_push() {  # $1 = file  $2 = message
  git commit -q -m "$2" ${COMMIT_TRAILER:+-m "$COMMIT_TRAILER"} -- "$1" || die "nothing to commit"
  git push -q origin HEAD:main || die "push failed"
  git --no-pager log --oneline -1
}

# $1 = event  $2 = commit: wait for that app-ci run and show its jobs
wait_ci() {
  local id=""
  for _ in $(seq 1 30); do
    id=$(gh run list --workflow app-ci --event "$1" --commit "$2" --limit 1 --json databaseId -q '.[0].databaseId')
    [ -n "$id" ] && break; sleep 3
  done
  [ -n "$id" ] || die "app-ci did not start for ${2:0:12}"
  c "gh run watch $id --exit-status --interval 10 > /dev/null; R=\$?; gh run view $id; exit \$R" || die "app-ci failed"
}

STEP_NAMES=("setWeight 20" "pause at 20%" "analysis at 20%" "setWeight 50" "pause at 50%" "analysis at 50%" "setWeight 100" "all steps done")

# Print each change of the rollout until it ends.
# $1 = good|bad  $2 = pod hash before the push  $3 = push time (epoch)
# Sets NEW_HASH, MIN_READY, CANARY_START and END. Returns 1 if it ended the wrong way.
watch_rollout() {
  local last="" phase idx hash stable abort updated ready line
  MIN_READY=999 CANARY_START=0 NEW_HASH="" END=0
  while [ $(( $(date +%s) - $3 )) -lt 1500 ]; do
    IFS='|' read -r phase idx hash stable abort updated ready < <(ro '{.status.phase}|{.status.currentStepIndex}|{.status.currentPodHash}|{.status.stableRS}|{.status.abort}|{.status.updatedReplicas}|{.status.readyReplicas}{"\n"}')
    if [ -z "$hash" ] || [ "$hash" = "$2" ]; then sleep 3; continue; fi
    [ "$CANARY_START" = 0 ] && { CANARY_START=$(date +%s); NEW_HASH=$hash; echo "Argo CD synced the commit $((CANARY_START - $3)) s after the push"; }
    [ "${ready:-0}" -lt "$MIN_READY" ] && MIN_READY=${ready:-0}
    line="$phase | ${STEP_NAMES[${idx:-0}]} | new-version pods ${updated:-0} | ready pods ${ready:-0}"
    [ "$abort" = true ] && line="$phase | ABORTED | new-version pods ${updated:-0} | ready pods ${ready:-0}"
    [ "$line" != "$last" ] && { printf '%s  +%4ds  %s\n' "$(date +%T)" "$(( $(date +%s) - $3 ))" "$line"; last=$line; }
    END=$(date +%s)
    if [ "$abort" = true ]; then
      [ "$1" = good ] && return 1
      [ "${updated:-0}" = 0 ] && return 0
    elif [ "$phase" = Healthy ] && [ "$stable" = "$hash" ]; then
      [ "$1" = good ]; return
    fi
    sleep 3
  done
  echo "timed out"; return 1
}

show_analysis() {  # $1 = pod hash
  c "kubectl -n orbitwatch get analysisrun -l rollouts-pod-template-hash=$1 -o jsonpath='{range .items[*]}{.metadata.name}{\": \"}{.status.phase}{range .status.metricResults[*].measurements[*]}{\"  \"}{.value}{\" \"}{.phase}{end}{\"\\n\"}{end}'"
}

# The running pod's image digest, from the cluster rather than from the manifest
running_digest() { kubectl -n orbitwatch get pod -l app=orbitwatch -o jsonpath='{.items[0].status.containerStatuses[0].imageID}' | grep -oE 'sha256:[0-9a-f]{64}'; }

run() {
case "$STEP" in
setup)
  hdr "tools and log masking"; login
  install_tool sigstore/cosign "$COSIGN_VERSION" cosign-windows-amd64.exe cosign_checksums.txt cosign.exe
  install_tool argoproj/argo-rollouts "$ROLLOUTS_VERSION" kubectl-argo-rollouts-windows-amd64 argo-rollouts-checksums.txt kubectl-argo-rollouts.exe
  c "cosign version 2>&1 | grep GitVersion; kubectl argo rollouts version | head -1"
  c "terraform -chdir=terraform/bootstrap output -raw github_ci_role_arn | gh secret set AWS_ROLE_ARN && gh secret list" || die "could not set the secret"
  ok "Tools installed; CI logs mask the account ID"
  ;;

rebuild)
  hdr "plan the platform with the add-ons"
  bash scripts/p1.sh plan || die "plan failed"
  c "grep -E '^  # helm_release.* will be created' $LOGDIR/platform-plan.txt"
  ok "Review the Plan line, then: bash scripts/p2.sh rebuild-apply"
  ;;

rebuild-apply)
  hdr "apply the platform"
  bash scripts/p1.sh apply || die "apply failed"
  ;;

connect)
  hdr "kubectl, Karpenter and the add-ons"
  bash scripts/p1.sh connect || die "connect failed"
  for ns in argocd argo-rollouts monitoring; do
    c "kubectl -n $ns wait --for=condition=Ready pod --all --field-selector=status.phase!=Succeeded --timeout=180s > /dev/null && kubectl -n $ns get pods" || die "$ns is not ready"
  done
  c "helm list -A | awk '{print \$1, \$2, \$(NF-1), \$NF}' | column -t"
  ok "Argo CD, Argo Rollouts and Prometheus are Running"
  ;;

gitops)
  hdr "Argo CD takes over the app"; login; sync_main
  TAG=$(sed -nE 's/^  tag: "(.*)"$/\1/p' $VALUES)
  if ! aws ecr describe-images --repository-name orbitwatch --image-ids imageTag="$TAG" >/dev/null 2>&1; then
    echo "image.tag \"$TAG\" is not in ECR (new registry): CI builds, signs and bumps the first image"
    SHA=$(git rev-parse origin/main)
    c "gh workflow run app-ci --ref main" || die "could not start app-ci"
    wait_ci workflow_dispatch "$SHA"; sync_main
    TAG=$(sed -nE 's/^  tag: "(.*)"$/\1/p' $VALUES)
    aws ecr describe-images --repository-name orbitwatch --image-ids imageTag="$TAG" >/dev/null || die "CI did not release an image: see the app-ci warnings"
  fi
  c "grep -n '^  tag:' $VALUES"
  REPO_URL=$(tf platform output -raw ecr_repository_url) || die "no ECR URL"
  T0=$(date +%s)
  printf '\n\033[1;36m$ sed "s#IMAGE_REPOSITORY_PLACEHOLDER#<ecr-url>#" deploy/argocd/orbitwatch-app.yaml | kubectl apply -f -\033[0m\n'
  sed "s#IMAGE_REPOSITORY_PLACEHOLDER.*#$REPO_URL#" deploy/argocd/orbitwatch-app.yaml | kubectl apply -f - || die "could not apply the Application"
  for _ in $(seq 1 120); do
    S=$(kubectl -n argocd get application orbitwatch -o jsonpath='{.status.sync.status}/{.status.health.status}')
    [ "$S" = Synced/Healthy ] && break; sleep 3
  done
  c "kubectl -n argocd get application orbitwatch"
  c "kubectl argo rollouts get rollout orbitwatch -n orbitwatch"
  c "kubectl get nodes -L workload,karpenter.sh/capacity-type,node.kubernetes.io/instance-type"
  [ "$S" = Synced/Healthy ] || die "Application is $S"
  ok "Synced and Healthy in $(( $(date +%s) - T0 )) s"
  ;;

release-good)
  hdr "a good release: 20% -> 50% -> 100%"; login; sync_main
  OLD=$(ro '{.status.stableRS}'); [ -n "$OLD" ] || die "run gitops first"
  F=app/orbitwatch/__init__.py
  V=$(sed -nE 's/^RELEASE = "([0-9.]+)".*/\1/p' $F); N="${V%.*}.$(( ${V##*.} + 1 ))"
  sed -i "s/^RELEASE = \"$V\"/RELEASE = \"$N\"/" $F
  c "git --no-pager diff -U0 $F | tail -2"
  T0=$(date +%s); commit_push $F "Release OrbitWatch $N"
  wait_ci push "$(git rev-parse HEAD)"; T1=$(date +%s); sync_main
  c "git --no-pager log --format='%h %an: %s' -2"
  echo; watch_rollout good "$OLD" "$T0" || { show_analysis "$NEW_HASH"; die "the canary did not succeed"; }
  show_analysis "$NEW_HASH"
  c "kubectl argo rollouts get rollout orbitwatch -n orbitwatch"
  c "kubectl -n orbitwatch exec deploy/loadgen -- curl -s -m 5 http://orbitwatch/; echo"
  echo "CI, signing and Git bump: $((T1 - T0)) s   canary: $((END - CANARY_START)) s   push to 100%: $((END - T0)) s   fewest ready pods: $MIN_READY"
  ok "Release $N is live; nobody ran kubectl"
  ;;

release-bad)
  hdr "a bad release: 30% errors, automatic rollback"; login; sync_main
  OLD=$(ro '{.status.stableRS}'); [ -n "$OLD" ] || die "run gitops first"
  sed -i 's/^  FAULT_ERROR_RATE: "0"$/  FAULT_ERROR_RATE: "0.3"/' $VALUES
  c "git --no-pager diff -U0 $VALUES | tail -2"
  T0=$(date +%s); commit_push $VALUES "Bad release on purpose: FAULT_ERROR_RATE 0.3"; BAD=$(git rev-parse HEAD)
  echo; watch_rollout bad "$OLD" "$T0"; RC=$?
  if [ -n "$NEW_HASH" ]; then
    show_analysis "$NEW_HASH"
    c "kubectl argo rollouts get rollout orbitwatch -n orbitwatch"
    SEL="orbitwatch_http_requests_total{rollouts_pod_template_hash=\"$OLD\""
    echo "stable version during the release: success rate $(prom "(sum(increase($SEL,status!~\"5..\"}[5m])) or vector(0)) / sum(increase($SEL}[5m]))"), fewest ready pods $MIN_READY"
    echo "push to rollback finished: $((END - T0)) s   canary start to rollback finished: $((END - CANARY_START)) s"
  fi
  # Always put Git back, even if the watch failed, so the bad config can't stay on main
  sync_main
  c "git revert --no-edit $BAD > /dev/null" || die "revert failed: FAULT_ERROR_RATE is still 0.3 on main"
  [ -n "${COMMIT_TRAILER:-}" ] && git commit -q --amend -m "$(git log -1 --format=%B)" -m "$COMMIT_TRAILER"
  git push -q origin HEAD:main || die "push of the revert failed: FAULT_ERROR_RATE is still 0.3 on main"
  for _ in $(seq 1 60); do
    [ "$(ro '{.status.phase}/{.status.currentPodHash}')" = "Healthy/$OLD" ] && break; sleep 3
  done
  c "git --no-pager log --format='%h %an: %s' -2"
  c "kubectl -n argocd get application orbitwatch"
  [ "$RC" = 0 ] || die "the bad release was not rolled back as expected"
  [ "$(ro '{.status.phase}/{.status.currentPodHash}')" = "Healthy/$OLD" ] || die "the rollout is not Healthy after the revert"
  ok "Rolled back with no human involved; Git matches the cluster again"
  ;;

verify-signature)
  hdr "cosign: the running image is signed, an unsigned one is refused"; login
  REPO_URL=$(tf platform output -raw ecr_repository_url) || die "no ECR URL"
  D=$(running_digest); [ -n "$D" ] || die "no running image found"
  # A throwaway registry config: the ECR token is too long for Windows Credential Manager
  TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
  DOCKER_CONFIG=$(cygpath -m "$TMP"); export DOCKER_CONFIG
  printf '{"auths":{"%s":{"auth":"%s"}}}' "${REPO_URL%%/*}" "$(printf 'AWS:%s' "$(aws ecr get-login-password)" | base64 -w0)" > "$TMP/config.json"
  SLUG=$(gh repo view --json nameWithOwner -q .nameWithOwner)
  ID="^https://github\\.com/$SLUG/\\.github/workflows/app-ci\\.yml@refs/heads/main\$"
  c "cosign verify $REPO_URL@$D --certificate-identity-regexp '$ID' --certificate-oidc-issuer $ISSUER 2>&1 | cut -c1-600" || die "the running image does not verify"
  ok "The running image was signed by this repository's app-ci workflow on main"

  # The same image with its manifest re-indented: identical layers, different digest, no signature
  aws ecr batch-get-image --repository-name orbitwatch --image-ids imageDigest="$D" --output json > "$TMP/image.json" || die "could not read the manifest"
  MT=$(python - "$DOCKER_CONFIG" <<'PY'
import json, sys
d = sys.argv[1]
image = json.load(open(d + "/image.json"))["images"][0]
open(d + "/unsigned.json", "w", newline="\n").write(json.dumps(json.loads(image["imageManifest"]), indent=1))
print(image["imageManifestMediaType"])
PY
)
  U=$(aws ecr put-image --repository-name orbitwatch --image-tag "unsigned-test-$(date +%s)" --image-manifest-media-type "${MT%$'\r'}" \
      --image-manifest "file://$DOCKER_CONFIG/unsigned.json" --query image.imageId.imageDigest --output text) || die "could not push the unsigned test image"
  c "cosign verify $REPO_URL@$U --certificate-identity-regexp '$ID' --certificate-oidc-issuer $ISSUER 2>&1 | cut -c1-600"; RC=$?
  aws ecr batch-delete-image --repository-name orbitwatch --image-ids imageDigest="$U" >/dev/null && echo "(unsigned test image deleted)"
  [ "$RC" != 0 ] || die "the unsigned image passed verification"
  ok "The unsigned image is refused"
  ;;

ui)
  hdr "Argo CD UI and Rollouts dashboard"
  : > "$LOGDIR/p2-ui.pids"
  for f in "argocd argocd-server 8081:443" "argo-rollouts argo-rollouts-dashboard 3100:3100"; do
    read -r ns svc ports <<< "$f"
    nohup kubectl -n "$ns" port-forward "svc/$svc" "$ports" > "$LOGDIR/p2-pf-$svc.txt" 2>&1 < /dev/null &
    echo $! >> "$LOGDIR/p2-ui.pids"
  done
  for url in https://localhost:8081 http://localhost:3100; do
    # Shell redirect, not -o: Windows curl can't open /dev/null with path conversion off
    curl -skf --retry 15 --retry-delay 1 --retry-connrefused "$url" > /dev/null || die "$url does not answer"
    echo "$url answers"
  done
  P=$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)
  echo "Argo CD user: admin   password: ${P:0:2}**************"
  echo 'Copy the password without showing it:'
  echo "  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d | clip.exe"
  echo "Black out the ECR URL in screenshots: the UIs show the account ID. Stop with: bash scripts/p2.sh ui-stop"
  ok "Both UIs are up"
  ;;

ui-stop)
  hdr "stop the port-forwards"
  while read -r p; do kill "$p" 2>/dev/null && echo "stopped $p"; done < "$LOGDIR/p2-ui.pids"
  ;;

down)
  hdr "teardown"; login
  ./scripts/teardown.sh
  ;;

*) sed -n '2,16p' "$0"; exit 1 ;;
esac
}

# Hide account IDs and IPs on screen (screenshots) and in the log; teardown stays raw so its prompt shows.
if [ "$STEP" = down ]; then run "$@"; exit $?; fi
run "$@" 2>&1 | sed -u -E 's/(^|[^0-9])[0-9]{12}([^0-9]|$)/\1<acct>\2/g; s/\b[0-9]{1,3}(\.[0-9]{1,3}){3}\/32/<your-ip>\/32/g' \
  | tee >(sed -E 's/\x1b\[[0-9;]*m//g' > "$LOG")
exit "${PIPESTATUS[0]}"
