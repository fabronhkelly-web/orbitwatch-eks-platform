#!/usr/bin/env bash
# Phase 6 step runner (the orbit-anomaly model): same structure, masking and logs as p2.sh to p5.sh.
#
# Usage (repo root):  bash scripts/p6.sh <step>
#   rebuild         plan the platform with the ML bucket, key, registries and roles (stops for review)
#   rebuild-apply   apply the saved plan (~20 min)
#   connect         kubeconfig, Karpenter, all add-ons
#   gitops          policies, app, monitoring, then the ML Applications (MLflow, jobs, scorer)
#   steady          the baseline: phase 5's, plus the scorer serving a verified model
#   data            catalog snapshots in S3: run the data job, show sizes and ages
#   train           run a training Job: MLflow run, metrics, the gate's decision
#   promote         release the last trained model: request, signature, pin, canary, champion alias
#   bad-model       train on shuffled columns: the gate refuses it; forced past the gate, the canary
#                   analysis aborts it on the flagged share; then roll back
#   tamper          change the model, then forge the manifest, in S3: the scorer refuses both, alerts,
#                   and loads the restored version
#   drift           replay a shifted sample through POST /score: PSI and OrbitWatchModelDrift
#   ui / ui-stop    MLflow (15000), Argo CD (8081), Rollouts (3100) port-forwards, Grafana's address
#   mlflow-restore  register every model in S3 again after MLflow lost its SQLite database (restart)
#   down            teardown (type yes at the prompt), then look for leftovers, ML ones included
# The MLflow registry lives in SQLite on an emptyDir: after an MLflow restart run scripts/mlflow-restore.sh.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PHASE=6 STEP=${1:-}
. scripts/lib.sh

ML_VALUES=deploy/helm/orbitwatch-ml/values.yaml
SC_VALUES=deploy/helm/orbitwatch-anomaly/values.yaml
REQUEST=deploy/model-release/request.json
TRAINED="$LOGDIR/p6-trained.json" # the last training run's result line
MLFLOW=http://localhost:15000
UNDO=()

# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() { local i; trap - EXIT; for (( i=${#UNDO[@]}-1; i>=0; i-- )); do ( eval "${UNDO[i]}" ) || echo "COULD NOT UNDO: ${UNDO[i]}. Do it by hand now"; done; }

aro() { kubectl -n orbitwatch get rollout orbitwatch-anomaly -o jsonpath="$1" 2>/dev/null; }
pinned() { sed -nE "s/^  $1: \"(.*)\"$/\1/p" "$SC_VALUES"; } # version, path or manifestSha256
bucket() { tf platform output -raw ml_bucket; }
since() { echo "$(( $(date +%s) - $1 )) s"; }

# The ML Applications, with what is not committed: the ECR URLs and the bucket (account ID)
apply_ml_apps() {
  local urls b app
  { urls=$(tf platform output -json ml_ecr_repository_urls) && b=$(bucket); } || die "missing Terraform outputs"
  for app in ml anomaly; do
    printf '\n\033[1;36m$ sed "<fill in the ECR URL and the bucket>" deploy/argocd/orbitwatch-%s-app.yaml | kubectl apply -f -\033[0m\n' "$app"
    sed -e "s#ML_IMAGE_REPOSITORY_PLACEHOLDER.*#$(python -c 'import json,sys; print(json.loads(sys.argv[1])["orbitwatch-ml"])' "$urls")#" \
        -e "s#ANOMALY_IMAGE_REPOSITORY_PLACEHOLDER.*#$(python -c 'import json,sys; print(json.loads(sys.argv[1])["orbitwatch-anomaly"])' "$urls")#" \
        -e "s#ML_BUCKET_PLACEHOLDER.*#$b#" "deploy/argocd/orbitwatch-$app-app.yaml" | tr -d '\r' | kubectl apply -f - \
      || die "could not apply orbitwatch-$app"
  done
}
refresh_app() { kubectl -n argocd annotate application "$1" argocd.argoproj.io/refresh=normal --overwrite > /dev/null; }

# $1 = workflow  $2 = event  $3 = commit: wait for that run and show its jobs
wait_run() {
  local id=""
  for _ in $(seq 1 40); do
    id=$(gh run list --workflow "$1" --event "$2" --commit "$3" --limit 1 --json databaseId -q '.[0].databaseId')
    [ -n "$id" ] && break; sleep 3
  done
  [ -n "$id" ] || die "$1 did not start for ${3:0:12}"
  c "gh run watch $id --exit-status --interval 10 > /dev/null; R=\$?; gh run view $id; exit \$R" || die "$1 failed"
}

# A Job from one of the chart's CronJobs. $1 = CronJob  $2 = Job name  rest = NAME=value env vars
start_job() {
  local cron=$1 name=$2; shift 2
  printf '\n\033[1;36m$ kubectl -n orbitwatch create job %s --from=cronjob/%s %s\033[0m\n' "$name" "$cron" "${*:+(env: $*)}"
  kubectl -n orbitwatch create job "$name" --from="cronjob/$cron" --dry-run=client -o json \
    | python -c 'import json, sys
job = json.load(sys.stdin)
c = job["spec"]["template"]["spec"]["containers"][0]
for kv in sys.argv[1:]:
    k, v = kv.split("=", 1)
    c["env"] = [e for e in c.get("env", []) if e["name"] != k] + [{"name": k, "value": v}]
print(json.dumps(job))' "$@" | kubectl create -f - > /dev/null || die "could not create job $name"
}
wait_job() {  # $1 = Job  $2 = seconds. Returns 0 if it succeeded
  local end=$(( $(date +%s) + $2 )) s f
  while [ "$(date +%s)" -lt "$end" ]; do
    s=$(kubectl -n orbitwatch get job "$1" -o jsonpath='{.status.succeeded}' 2>/dev/null)
    f=$(kubectl -n orbitwatch get job "$1" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null)
    [ "${s:-0}" -ge 1 ] && return 0
    [ "$f" = True ] && return 1
    sleep 5
  done
  return 1
}

# Train once; the result line goes to $TRAINED. Rest = env vars for the Job
train() {
  local job; job="orbitwatch-ml-train-manual-$(date +%s)"
  start_job orbitwatch-ml-train "$job" "$@"
  echo "Training on Spot (about 2 minutes, at most 20)..."
  local t0; t0=$(date +%s)
  wait_job "$job" 1500 || { kubectl -n orbitwatch logs "job/$job" --tail=30; die "training job $job failed"; }
  echo "Finished in $(since "$t0")"
  c "kubectl -n orbitwatch logs job/$job | grep -v '^{\"time\"' | grep -v '^{\"model_version\"'"
  kubectl -n orbitwatch logs "job/$job" | grep '^{"model_version"' | tail -1 > "$TRAINED"
  [ -s "$TRAINED" ] || die "the job printed no result line"
  c "cat $TRAINED"
}
trained() { python -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$TRAINED" "$1" | tr -d '\r'; }

# A temporary port-forward to MLflow (it is ClusterIP only; port-forward bypasses no policy:
# it enters the pod's own network namespace). Stopped by the EXIT trap
mlflow_up() {
  kubectl -n orbitwatch port-forward svc/mlflow 15000:5000 > "$LOGDIR/p6-pf-mlflow-tmp.txt" 2>&1 < /dev/null &
  local pf=$!; UNDO+=("kill $pf 2>/dev/null")
  curl -sf --retry 15 --retry-delay 1 --retry-connrefused "$MLFLOW/health" > /dev/null || die "MLflow does not answer"
}
set_champion() {  # $1 = version
  local out
  printf '\n\033[1;36m$ curl -s -X POST %s/api/2.0/mlflow/registered-models/alias -d {"name":"orbit-anomaly","alias":"champion","version":"%s"}\033[0m\n' "$MLFLOW" "$1"
  out=$(curl -s -X POST "$MLFLOW/api/2.0/mlflow/registered-models/alias" -H 'Content-Type: application/json' \
    -d "{\"name\":\"orbit-anomaly\",\"alias\":\"champion\",\"version\":\"$1\"}")
  if grep -q error_code <<< "$out"; then
    echo "$out"
    die "MLflow does not know version $1 (restarted, empty registry?): run bash scripts/mlflow-restore.sh"
  fi
  c "curl -s '$MLFLOW/api/2.0/mlflow/registered-models/alias?name=orbit-anomaly&alias=champion' | python -c 'import json,sys; v=json.load(sys.stdin)[\"model_version\"]; print(\"champion -> version\", v[\"version\"], {t[\"key\"]: t[\"value\"] for t in v.get(\"tags\", []) if t[\"key\"] in (\"gate\", \"recall\", \"fpr\")})'"
}

# Commit a release request; wait for the workflow to sign and pin. $1 = version $2 = path $3 = sha
# $4 = override (true/false)  $5 = reason. Sets REQ_COMMIT and PIN_COMMIT
release() {
  sync_main
  python - "$REQUEST" "$1" "$2" "$3" "$4" "$5" <<'PY' || die "could not write the request"
import json, sys
path, version, serving, sha, override, reason = sys.argv[1:]
req = {"model_version": version, "serving_path": serving, "manifest_sha256": sha, "override_gate": override == "true"}
if reason:
    req["reason"] = reason
open(path, "w", newline="\n").write(json.dumps(req, indent=2) + "\n")
PY
  c "cat $REQUEST"
  if git diff --quiet -- "$REQUEST" && git ls-files --error-unmatch "$REQUEST" > /dev/null 2>&1; then
    # Already requested (a release run that failed half way): run the workflow again on it
    echo "This request is already on main: running model-release again"
    REQ_COMMIT=$(git log -1 --format=%H -- "$REQUEST")
    c "gh workflow run model-release --ref main" || die "could not start model-release"
    wait_run model-release workflow_dispatch "$(git rev-parse HEAD)"
  else
    git add "$REQUEST"
    commit_push "$REQUEST" "Request model release $1$([ "$4" = true ] && echo ' (gate overridden: bad-model drill)')"
    REQ_COMMIT=$(git rev-parse HEAD)
    wait_run model-release push "$REQ_COMMIT"
  fi
  sync_main
  PIN_COMMIT=$(git log -1 --format=%H --grep="^Release model $1 " -- "$SC_VALUES")
  [ "$(pinned version)" = "$1" ] || die "the workflow did not pin version $1"
  c "git --no-pager log --oneline -2; grep -A3 '^model:' $SC_VALUES"
}

# Follow the scorer's rollout until it is Healthy (0) or Degraded (1). $1 = seconds
watch_scorer() {
  local end=$(( $(date +%s) + $1 )) last="" now
  refresh_app orbitwatch-anomaly
  while [ "$(date +%s)" -lt "$end" ]; do
    now="$(aro '{.status.phase}') step $(aro '{.status.currentStepIndex}') weight $(aro '{.status.canary.weights.canary.weight}') $(aro '{.status.message}')"
    [ "$now" != "$last" ] && { printf '%s  %s\n' "$(date +%T)" "$now"; last=$now; }
    if [ "$(aro '{.spec.template.metadata.annotations.orbitwatch\.io/model-version}')" = "$(pinned version)" ]; then
      case "$(aro '{.status.phase}')" in Healthy) return 0 ;; Degraded) return 1 ;; esac
    fi
    sleep 5
  done
  return 1
}

scorer_whole() {  # every scorer pod has a verified model
  [ -n "$(pinned version)" ] || return 1
  [ "$(aro '{.status.phase}')" = Healthy ] && [ "$(aro '{.status.readyReplicas}')" = "$(aro '{.spec.replicas}')" ] \
    && [ "$(prom 'sum(orbitwatch_anomaly_model_loaded{namespace="orbitwatch"})')" = "$(aro '{.spec.replicas}')" ]
}
# The scorer's latest AnalysisRun, one line per check: name, phase, last value
last_analysis() {
  local f="$LOGDIR/p6-analysis.json"
  kubectl -n orbitwatch get analysisrun -o json > "$f" || return 1
  python - "$f" <<'PY' | tr -d '\r'
import json, sys
runs = [r for r in json.load(open(sys.argv[1]))["items"]
        if any(o.get("name") == "orbitwatch-anomaly" for o in r["metadata"].get("ownerReferences", []))]
if not runs:
    sys.exit("no analysis run yet (a first release has no canary)")
r = max(runs, key=lambda r: r["metadata"]["creationTimestamp"])
print(r["metadata"]["name"], r["status"].get("phase"))
for m in r["status"].get("metricResults", []):
    last = (m.get("measurements") or [{}])[-1]
    name, phase, value = m["name"], m.get("phase", ""), last.get("value", "-")
    print(f"  {name:20} {phase:12} last value {value}")
PY
}
# Every registered version with its gate, recall, FPR and aliases (MLflow REST, GET)
list_versions() {
  printf '\n\033[1;36m$ curl -s -G %s/api/2.0/mlflow/model-versions/search --data-urlencode "filter=name='"'"'orbit-anomaly'"'"'"\033[0m\n' "$MLFLOW"
  curl -s -G "$MLFLOW/api/2.0/mlflow/model-versions/search" --data-urlencode "filter=name='orbit-anomaly'" \
    --data-urlencode max_results=50 | python -c 'import json, sys
for v in sorted(json.load(sys.stdin).get("model_versions", []), key=lambda v: int(v["version"])):
    tags = {t["key"]: t["value"] for t in v.get("tags", []) if t["key"] in ("gate", "recall", "fpr")}
    print("version", v["version"], tags)' | tr -d '\r'
  echo "champion -> version $(curl -s "$MLFLOW/api/2.0/mlflow/registered-models/alias?name=orbit-anomaly&alias=champion" \
    | python -c 'import json,sys; print(json.load(sys.stdin).get("model_version", {}).get("version", "none"))' | tr -d '\r')"
}
need_model() { [ -n "$(pinned version)" ] || die "no model is released yet: run train and promote first"; }

run() {
trap cleanup EXIT # here: run is a subshell (main pipes it through the masking)
case "$STEP" in
rebuild)
  bash scripts/p5.sh rebuild || die "plan failed"
  ok "STOP: review the Plan line (about 170 to add, 0 to change, 0 to destroy: phase 5's plus ml.tf), then: bash scripts/p6.sh rebuild-apply"
  ;;

rebuild-apply|connect|ui-stop)
  bash scripts/p5.sh "$STEP" || die "$STEP failed"
  if [ "$STEP" = ui-stop ] && [ -f "$LOGDIR/p6-ui.pids" ]; then
    while read -r p; do kill "$p" 2>/dev/null && echo "stopped $p (MLflow)"; done < "$LOGDIR/p6-ui.pids"
  fi
  ;;

gitops)
  bash scripts/p5.sh gitops || die "gitops failed"
  hdr "the ML Applications"; login; sync_main
  TAG=$(sed -nE 's/^  tag: "(.*)"$/\1/p' "$ML_VALUES")
  if ! aws ecr describe-images --repository-name orbitwatch-ml --image-ids imageTag="$TAG" > /dev/null 2>&1 \
     || ! aws ecr describe-images --repository-name orbitwatch-anomaly --image-ids imageTag="$TAG" > /dev/null 2>&1; then
    echo "image.tag \"$TAG\" is not in the new ML registries: ml-ci builds, scans, signs and bumps both images"
    SHA=$(git rev-parse origin/main)
    c "gh workflow run ml-ci --ref main" || die "could not start ml-ci"
    wait_run ml-ci workflow_dispatch "$SHA"; sync_main
    TAG=$(sed -nE 's/^  tag: "(.*)"$/\1/p' "$ML_VALUES")
    aws ecr describe-images --repository-name orbitwatch-ml --image-ids imageTag="$TAG" > /dev/null || die "ml-ci released no image: see its warnings"
  fi
  c "grep -n '^  tag:' $ML_VALUES $SC_VALUES"
  # A rebuild starts with an empty bucket: a model pinned in an earlier session is gone with it,
  # and its version number means nothing to the new registry. Unpin it; promote pins a new one
  if [ -n "$(pinned version)" ] && ! aws s3api head-object --bucket "$(bucket)" --key "mlflow/$(pinned path)/manifest.json" > /dev/null 2>&1; then
    echo "Git pins model $(pinned version), which is not in the new bucket: unpinning it (nothing to serve until promote)"
    sed -i -E 's/^  (version|path|manifestSha256): ".*"$/  \1: ""/' "$SC_VALUES"
    commit_push "$SC_VALUES" "Unpin model $(git show HEAD:"$SC_VALUES" | sed -nE 's/^  version: "(.*)"$/\1/p'): its artifact went with the last teardown"
  fi
  T0=$(date +%s)
  apply_ml_apps
  wait_app orbitwatch-ml 600 || die "orbitwatch-ml is $APP_STATE"
  # Argo CD can report Healthy before the Deployment has a status: wait for MLflow itself
  kubectl -n orbitwatch rollout status deploy/mlflow --timeout=300s || die "MLflow did not become ready"
  if ! has_creds orbitwatch mlflow; then
    echo "MLflow started before its Pod Identity association: restarting it"
    kubectl -n orbitwatch rollout restart deploy/mlflow > /dev/null
    kubectl -n orbitwatch rollout status deploy/mlflow --timeout=300s > /dev/null
    has_creds orbitwatch mlflow || die "MLflow has no Pod Identity credentials"
  fi
  wait_app orbitwatch-anomaly 600 || die "orbitwatch-anomaly is $APP_STATE"
  c "kubectl -n argocd get applications"
  c "kubectl -n orbitwatch get deploy,svc,cronjob,networkpolicy"
  c "kubectl get pvc -A" # expected: none (SQLite on an emptyDir)
  [ -n "$(pinned version)" ] || echo "No model pinned: the scorer is not deployed yet, and the API answers \"anomaly\": {\"status\": \"unavailable\"}. Next: data, train, promote"
  ok "MLflow and the jobs are Synced and Healthy in $(since "$T0")"
  ;;

steady)
  bash scripts/p5.sh steady || die "the platform is not steady"
  hdr "the scorer"; login
  need_model
  c "kubectl argo rollouts get rollout orbitwatch-anomaly -n orbitwatch | head -20"
  in_cluster http://orbitwatch-anomaly/readyz; echo
  echo "Verified models loaded: $(prom 'sum(orbitwatch_anomaly_model_loaded{namespace="orbitwatch"})') of $(aro '{.spec.replicas}'), refused: $(prom 'sum(orbitwatch_anomaly_model_refused{namespace="orbitwatch"})')"
  echo "Flagged share of model $(pinned version) (15 min): $(prom "round(orbitwatch_anomaly:flagged_share:ratio_rate15m{model_version=\"$(pinned version)\"}, 0.0001)"), largest PSI: $(prom 'round(max(orbitwatch_anomaly_feature_psi{namespace="orbitwatch"}), 0.001)')"
  scorer_whole || die "the scorer is not whole"
  ok "Steady, and model $(pinned version) serves on every scorer pod"
  ;;

data)
  hdr "catalog snapshots for training and scoring"; login
  B=$(bucket) || die "no bucket"
  JOB="orbitwatch-ml-data-manual-$(date +%s)"
  start_job orbitwatch-ml-data "$JOB"
  wait_job "$JOB" 300 || { kubectl -n orbitwatch logs "job/$JOB" --tail=20; die "the data job failed"; }
  c "kubectl -n orbitwatch logs job/$JOB"
  c "aws s3 ls s3://$B/data/ --recursive --human-readable"
  python - "$(aws s3api list-objects-v2 --bucket "$B" --prefix data/ --query 'Contents[].[Key,LastModified,Size]' --output json)" <<'PY'
import json, sys
from datetime import datetime, timezone
rows = json.loads(sys.argv[1]) or []
now = datetime.now(timezone.utc)
for kind in ("active", "stations"):
    snaps = [r for r in rows if r[0].startswith(f"data/{kind}/") and not r[0].endswith(".json")]
    if not snaps:
        print(f"{kind:9} none"); continue
    last = max(snaps, key=lambda r: r[1])
    age = (now - datetime.fromisoformat(last[1].replace("Z", "+00:00"))).total_seconds() / 3600
    print(f"{kind:9} {len(snaps)} snapshots, newest {last[0]} ({last[2] / 1e6:.1f} MB, {age:.1f} h old)")
PY
  echo "The 'active' group is downloaded at most once a day, with If-Modified-Since; the stations group comes from the API's cache."
  ok "Snapshots in S3"
  ;;

train)
  hdr "a training run"; login
  train
  echo
  echo "Gate: $(trained gate), version $(trained model_version). Release it with: bash scripts/p6.sh promote"
  ok "Trained, tracked and registered"
  ;;

promote)
  hdr "release the last trained model"; login
  [ -s "$TRAINED" ] || die "no training result: run bash scripts/p6.sh train"
  [ "$(trained gate)" = True ] || die "the gate refused version $(trained model_version): it can't be promoted"
  V=$(trained model_version) FIRST=""
  [ -n "$(pinned version)" ] || FIRST=yes
  [ "$(pinned version)" = "$V" ] && die "version $V is already pinned"
  T0=$(date +%s)
  release "$V" "$(trained serving_path)" "$(trained manifest_sha256)" false ""
  hdr "Argo CD rolls out model $V"
  if [ -n "$FIRST" ]; then echo "First model: there is no stable version to compare with, so no canary"; fi
  watch_scorer 1200 || { c "kubectl argo rollouts get rollout orbitwatch-anomaly -n orbitwatch"; die "the rollout of model $V did not become Healthy"; }
  c "kubectl argo rollouts get rollout orbitwatch-anomaly -n orbitwatch"
  [ -n "$FIRST" ] || last_analysis
  mlflow_up; set_champion "$V"
  HOST=$(tf platform output -raw app_host)
  c "curl -s https://$HOST/satellites/25544/position | python -m json.tool"
  ok "Model $V serves everywhere, $(since "$T0") after the request. MLflow: champion -> $V"
  ;;

bad-model)
  hdr "bad-model 1/3: train on shuffled feature columns"; login
  need_model
  GOOD=$(pinned version)
  train TRAIN_CORRUPT=shuffle-columns
  [ "$(trained gate)" = False ] || die "the gate passed the corrupted model"
  ok "The gate refused version $(trained model_version)"

  hdr "bad-model 2/3: force it past the gate; the canary has to stop it"
  T0=$(date +%s)
  release "$(trained model_version)" "$(trained serving_path)" "$(trained manifest_sha256)" true \
    "bad-model drill: a refused model forced into a canary, which must abort on the flagged share"
  BAD="$REQ_COMMIT $PIN_COMMIT"
  UNDO+=("rollback")
  T1=$(date +%s)
  if watch_scorer 900; then die "the corrupted model went to 100%: the canary analysis did not stop it"; fi
  ABORTED=$(date +%s)
  c "kubectl argo rollouts get rollout orbitwatch-anomaly -n orbitwatch"
  last_analysis
  grep -qE 'flagged-share-delta +Failed' <<< "$(last_analysis)" || echo "NOTE: the abort was not on flagged-share-delta: look at the checks above"
  echo "Aborted $(( ABORTED - T1 )) s after the pin was pushed (the request was $(( T1 - T0 )) s earlier). Stable kept serving model $GOOD."

  hdr "bad-model 3/3: roll back in Git"
  rollback
  UNDO=()
  ok "Refused by the gate, stopped by the canary, and model $GOOD is the only one serving"
  ;;

tamper)
  hdr "tamper: change the released model in S3"; login
  need_model
  B=$(bucket) || die "no bucket"
  BASE="mlflow/$(pinned path)"
  W="$LOGDIR/p6-tamper"; rm -rf "$W"; mkdir -p "$W"; WW=$(cygpath -m "$W")
  scorer_whole || die "the scorer is not whole: run bash scripts/p6.sh steady"
  for f in model.skops manifest.json; do
    VID=$(aws s3api list-object-versions --bucket "$B" --prefix "$BASE/$f" --query "Versions[?IsLatest && Key=='$BASE/$f'].VersionId | [0]" --output text | tr -d '\r')
    [ -n "$VID" ] && [ "$VID" != None ] || die "no versioned $BASE/$f"
    printf '%s %s\n' "$f" "$VID" >> "$W/versions.txt"
    aws s3 cp --only-show-errors "s3://$B/$BASE/$f" "$WW/$f" || die "could not download $f"
  done
  UNDO+=("restore_objects")

  for variant in A B; do
    if [ "$variant" = A ]; then
      hdr "tamper A: a payload appended to model.skops"
      cp "$W/model.skops" "$W/evil.skops"; printf 'payload' >> "$W/evil.skops"
      c "aws s3 cp --only-show-errors $WW/evil.skops s3://$B/$BASE/model.skops"
      WANT=digest
    else
      hdr "tamper B: a changed model and a manifest rewritten to match it"
      python - "$WW" <<'PY'
import hashlib, json, sys
d = sys.argv[1]
doc = json.load(open(f"{d}/manifest.json"))
doc["files"]["model.skops"]["sha256"] = hashlib.sha256(open(f"{d}/evil.skops", "rb").read()).hexdigest()
open(f"{d}/evil-manifest.json", "w", newline="\n").write(json.dumps(doc, sort_keys=True, separators=(",", ":")))
PY
      c "aws s3 cp --only-show-errors $WW/evil.skops s3://$B/$BASE/model.skops && aws s3 cp --only-show-errors $WW/evil-manifest.json s3://$B/$BASE/manifest.json"
      WANT=pin
    fi
    T0=$(date +%s)
    POD=$(kubectl -n orbitwatch get pod -l app=orbitwatch-anomaly -o jsonpath='{.items[0].metadata.name}')
    c "kubectl -n orbitwatch delete pod $POD --wait=false" # a new pod verifies before it loads
    DETECTED="" FIRING=""
    while [ $(( $(date +%s) - T0 )) -lt 600 ]; do
      NEW=$(kubectl -n orbitwatch get pod -l app=orbitwatch-anomaly --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}')
      if [ -z "$DETECTED" ] && kubectl -n orbitwatch logs "$NEW" 2>/dev/null | grep -q '"result": *"refused"'; then
        DETECTED=$(date +%s); echo "$(date +%T)  +$(( DETECTED - T0 ))s  $NEW refused the artifact"
      fi
      if [ -n "$DETECTED" ] && [ "$(alert_state OrbitWatchModelIntegrity)" = firing ]; then
        FIRING=$(date +%s); echo "$(date +%T)  +$(( FIRING - T0 ))s  OrbitWatchModelIntegrity firing"; break
      fi
      sleep 5
    done
    [ -n "$DETECTED" ] || die "no pod refused the tampered artifact within 10 minutes"
    c "kubectl -n orbitwatch logs $NEW | grep refused | python -c 'import json,sys; [print(json.dumps({k: d[k] for k in (\"msg\",\"model_version\",\"reasons\",\"detail\") if k in d}, indent=1)) for d in map(json.loads, sys.stdin)]' | head -30"
    grep -q "\"$WANT\"" <<< "$(kubectl -n orbitwatch logs "$NEW" | grep refused)" || die "refused, but not for $WANT"
    c "kubectl -n orbitwatch get pods -l app=orbitwatch-anomaly" # the other pods keep serving the verified model
    [ -n "$FIRING" ] || die "OrbitWatchModelIntegrity did not fire within 10 minutes"

    hdr "tamper $variant: put the released version back"
    restore_objects
    T2=$(date +%s)
    until scorer_whole && [ "$(alert_state OrbitWatchModelIntegrity)" = inactive ]; do
      [ $(( $(date +%s) - T2 )) -gt 600 ] && die "the scorer did not recover within 10 minutes"
      sleep 10
    done
    echo "Refused $(( DETECTED - T0 )) s after the new pod was asked for, alert firing at $(( FIRING - T0 )) s, healed $(since "$T2") after the restore"
  done
  UNDO=()
  ok "Both forgeries refused, alerted and healed from S3's versions"
  ;;

drift)
  hdr "drift: replay a shifted sample through POST /score"; login
  need_model
  B=$(bucket) || die "no bucket"
  W="$LOGDIR/p6-drift"; rm -rf "$W"; mkdir -p "$W"; WW=$(cygpath -m "$W")
  KEY=$(aws s3api list-objects-v2 --bucket "$B" --prefix data/active/ --query 'sort_by(Contents[?ends_with(Key, `.csv`)], &LastModified)[-1].Key' --output text | tr -d '\r')
  c "aws s3 cp --only-show-errors s3://$B/$KEY $WW/active.csv"
  # 3000 real objects with their inclination moved 25 degrees: plausible element sets, an
  # implausible population. 6 requests of 500 (the endpoint's limit)
  python - "$WW" <<'PY' || die "could not build the sample"
import csv, json, random, sys
d = sys.argv[1]
rows = [r for r in csv.DictReader(open(f"{d}/active.csv", encoding="utf-8")) if r.get("NORAD_CAT_ID")]
random.Random(6).shuffle(rows)
keep = ("NORAD_CAT_ID", "OBJECT_ID", "OBJECT_NAME", "EPOCH", "MEAN_MOTION", "ECCENTRICITY", "INCLINATION", "BSTAR")
sample = []
for r in rows[:3000]:
    e = {k: r[k] for k in keep}
    for k in ("MEAN_MOTION", "ECCENTRICITY", "INCLINATION", "BSTAR"):
        e[k] = float(e[k])
    e["NORAD_CAT_ID"] = int(e["NORAD_CAT_ID"])
    e["INCLINATION"] = min(180.0, e["INCLINATION"] + 25.0)
    sample.append(e)
for i in range(0, len(sample), 500):
    open(f"{d}/batch-{i // 500}.json", "w", newline="\n").write(json.dumps({"elements": sample[i:i + 500]}))
print(f"{len(sample)} shifted element sets in {len(sample) // 500} batches")
PY
  replay() {
    local f
    for f in "$W"/batch-*.json; do
      kubectl -n orbitwatch exec -i deploy/loadgen -- curl -s -m 20 -X POST -H 'Content-Type: application/json' \
        --data-binary @- http://orbitwatch-anomaly/score < "$f" \
        | python -c 'import json,sys; r=json.load(sys.stdin); print(len(r["results"]), "scored,", r["flagged"], "flagged")' | tr -d '\r'
    done
  }
  echo "PSI before: $(prom 'round(max by (feature) (orbitwatch_anomaly_feature_psi{namespace="orbitwatch",feature="inclination"}), 0.001)')"
  T0=$(date +%s) FIRING=""
  while [ $(( $(date +%s) - T0 )) -lt 1200 ]; do
    echo "$(date +%T)  +$(( $(date +%s) - T0 ))s  replay: $(replay | paste -sd' ' -)"
    echo "                 inclination PSI $(prom 'round(max(orbitwatch_anomaly_feature_psi{namespace="orbitwatch",feature="inclination"}), 0.001)'), window $(prom 'max(orbitwatch_anomaly_drift_window_objects{namespace="orbitwatch"})') objects, OrbitWatchModelDrift $(alert_state OrbitWatchModelDrift)"
    if [ "$(alert_state OrbitWatchModelDrift)" = firing ]; then FIRING=$(date +%s); break; fi
    sleep 45
  done
  [ -n "$FIRING" ] || die "OrbitWatchModelDrift did not fire within 20 minutes"
  echo "OrbitWatchModelDrift firing $(( FIRING - T0 )) s after the first replay"
  c "kubectl -n orbitwatch exec deploy/loadgen -- curl -s -m 10 'http://kps-prometheus.monitoring:9090/api/v1/alerts' | python -c 'import json,sys; [print(a[\"labels\"][\"alertname\"], a[\"labels\"].get(\"feature\"), a[\"state\"], a[\"annotations\"][\"summary\"]) for a in json.load(sys.stdin)[\"data\"][\"alerts\"] if a[\"labels\"][\"alertname\"]==\"OrbitWatchModelDrift\"]'"
  echo "Replay stopped. The shifted objects leave the 15-minute window; waiting for the alert to resolve..."
  T2=$(date +%s)
  until [ "$(alert_state OrbitWatchModelDrift)" = inactive ]; do
    [ $(( $(date +%s) - T2 )) -gt 1800 ] && die "OrbitWatchModelDrift still active after 30 minutes"
    sleep 30
  done
  ok "Drift detected in $(( FIRING - T0 )) s and resolved $(since "$T2") after the replay stopped"
  ;;

mlflow-restore)
  # MLflow's database is SQLite on an emptyDir: a restarted MLflow pod has an empty registry. The
  # models are safe in S3; this registers them again from their manifests, in version order,
  # and points the champion alias at the version Git pins. Started by scripts/mlflow-restore.sh
  hdr "rebuild the MLflow registry from the manifests in S3"; login
  V=$(pinned version)
  mlflow_up
  echo "Before: $(curl -s "$MLFLOW/api/2.0/mlflow/registered-models/get?name=orbit-anomaly" | python -c 'import json,sys; d=json.load(sys.stdin); print(len(d.get("registered_model", {}).get("latest_versions", [])), "versions") if "registered_model" in d else print("no registered model")' | tr -d '\r')"
  JOB="orbitwatch-ml-restore-manual-$(date +%s)"
  start_job orbitwatch-ml-restore "$JOB" "CHAMPION_VERSION=$V"
  wait_job "$JOB" 900 || { kubectl -n orbitwatch logs "job/$JOB" --tail=30; die "the restore job failed"; }
  c "kubectl -n orbitwatch logs job/$JOB | grep -v '^{\"time\"'"
  list_versions
  ok "Registry rebuilt$([ -n "$V" ] && echo ", champion -> $V (the version Git pins)")"
  ;;

ui)
  bash scripts/p5.sh ui || die "ui failed"
  hdr "MLflow"
  : > "$LOGDIR/p6-ui.pids"
  nohup kubectl -n orbitwatch port-forward svc/mlflow 15000:5000 > "$LOGDIR/p6-pf-mlflow.txt" 2>&1 < /dev/null &
  echo $! >> "$LOGDIR/p6-ui.pids"
  curl -sf --retry 15 --retry-delay 1 --retry-connrefused "$MLFLOW/health" > /dev/null || die "MLflow does not answer"
  echo "$MLFLOW answers (runs: $MLFLOW/#/experiments, registry: $MLFLOW/#/models/orbit-anomaly)"
  echo "Grafana's model dashboard: https://$(tf platform output -raw grafana_host)/d/orbitwatch-model"
  echo "Black out the bucket name and S3 paths in screenshots: they contain the account ID. Stop with: bash scripts/p6.sh ui-stop"
  ok "MLflow is up"
  ;;

down)
  hdr "teardown"; login
  if [ -f "$LOGDIR/p6-ui.pids" ]; then while read -r p; do kill "$p" 2>/dev/null; done < "$LOGDIR/p6-ui.pids"; fi
  B=$(bucket 2>/dev/null || true)
  bash scripts/p5.sh down || die "teardown did not finish"
  hdr "phase 6 leftovers (every list should be empty)"
  if [ -n "$B" ]; then
    if aws s3api head-bucket --bucket "$B" > /dev/null 2>&1; then echo "THE MODEL BUCKET STILL EXISTS: $B"; LEFT=1; else echo "model bucket: gone"; fi
  fi
  c "aws ecr describe-repositories --query \"repositories[?starts_with(repositoryName,'orbitwatch')].repositoryName\" --output text"
  c "aws kms list-aliases --query \"Aliases[?starts_with(AliasName,'alias/orbitwatch')].AliasName\" --output text"
  c "aws iam list-roles --query \"Roles[?starts_with(RoleName,'orbitwatch-') && RoleName!='orbitwatch-github-ci'].RoleName\" --output text"
  c "aws iam list-role-policies --role-name orbitwatch-github-ci --query 'PolicyNames' --output text" # only ecr-push-orbitwatch
  c "aws ec2 describe-network-interfaces --filters Name=tag:cluster.k8s.amazonaws.com/name,Values=orbitwatch --query 'NetworkInterfaces[].[NetworkInterfaceId,Status]' --output text"
  c "aws logs describe-log-groups --query \"logGroups[?contains(logGroupName,'orbitwatch')].logGroupName\" --output text"
  [ -z "${LEFT:-}" ] || die "the model bucket is left: empty and delete it (aws s3 rb --force does not remove old versions)"
  ok "Done"
  ;;

*) sed -n '2,23p' "$0"; exit 1 ;;
esac
}

# Put the released objects back from their S3 versions (tamper)
restore_objects() {
  local f vid
  while read -r f vid; do
    aws s3api copy-object --bucket "$B" --key "$BASE/$f" --copy-source "$B/$BASE/$f?versionId=$vid" > /dev/null \
      && echo "restored $BASE/$f from version ${vid:0:8}..." || return 1
  done < "$W/versions.txt"
}

# Revert the forced release (request and pin) in one commit. [skip ci]: re-signing the previous
# request would change nothing. Argo CD puts the stable spec back; the Rollout is Healthy again
rollback() {
  [ -n "${BAD:-}" ] || return 0
  sync_main
  # shellcheck disable=SC2086 # two commits
  git revert --no-commit $BAD || die "revert failed: the bad model is still pinned on main"
  git commit -q -m "Roll back the bad-model drill [skip ci]" ${COMMIT_TRAILER:+-m "$COMMIT_TRAILER"}
  git push -q origin HEAD:main || die "push of the rollback failed: the bad model is still pinned on main"
  BAD=""
  c "git --no-pager log --oneline -3; grep -A3 '^model:' $SC_VALUES"
  watch_scorer 600 || die "the scorer did not return to Healthy"
  c "kubectl argo rollouts get rollout orbitwatch-anomaly -n orbitwatch"
}

main "$@"
