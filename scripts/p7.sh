#!/usr/bin/env bash
# Phase 7 step runner (backup, disaster recovery, cost): same structure, masking and logs as p2.sh to p6.sh.
#
# Usage (repo root):  bash scripts/p7.sh <step>
#   rebuild         plan the data stack; if it has nothing to do, plan the platform too (stops for review)
#   rebuild-data    apply the data stack's saved plan, then plan the platform (stops for review)
#   rebuild-apply   apply the platform's saved plan, connect, gitops, then data, train and promote a model
#                   so there is real state to lose, and a first backup (~60 min). Remembers the Plan line for dr2
#   connect         phase 6's, plus Velero (role, kopia key, backup location), OpenCost, VPA, metrics-server
#   gitops          phase 6's, plus the VPA objects (recommendation only)
#   steady          phase 6's baseline, plus Velero's backup location and schedule
#   data | train | promote | mlflow-restore    as in phase 6
#   backup          an ad-hoc backup: items, MLflow's volume (kopia), Object Lock, the copy in us-west-2
#   dr1             delete the orbitwatch namespace; detect, freeze Argo CD, restore, verify (RTO/RPO)
#   dr3             with the cluster's Velero credentials, try to destroy a locked backup; CloudTrail
#   cost            Spot vs on-demand, OpenCost per namespace, consolidation, idle floor, Cost Explorer
#   rightsize       VPA recommendations vs requests, and the node packing now (before)
#   rightsize-after the node packing after the new requests are applied, compared with before
#   dr2             fresh backup, destroy the platform, rebuild, restore, verify, timed end to end.
#                   Asks for "destroy-platform" (or DR2_CONFIRM=destroy-platform)
#   dr2-finish      the rest of dr2 after a restore that needed a fix by hand, on dr2's clock
#   ui / ui-stop    phase 6's port-forwards, plus OpenCost (9090), and the Grafana cost dashboard
#   down            the platform (type yes), then the data stack: backups emptied with the governance
#                   bypass, replica, images, models (type yes again). Then look for leftovers
# Targets, decisions and results: docs/dr/README.md and docs/cost-report.md.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PHASE=7 STEP=${1:-}
. scripts/lib.sh
export PATH="$HOME/bin:$PATH" # the Velero CLI (need_velero)

VELERO_VERSION=v1.18.5
# The "stolen credential" in dr3: the AWS CLI, pinned, run with the Velero ServiceAccount
AWSCLI_IMAGE=public.ecr.aws/aws-cli/aws-cli:2.39.0@sha256:6014c77975a4ae237395924cc821333f20bf87c91964a45dd4ed5f3b13b424f5
APPROVED_PLAN="$LOGDIR/p7-approved-plan.txt" # the platform Plan line the owner approved (rebuild-apply)
LAST_BACKUP="$LOGDIR/p7-last-backup.txt"     # "<name> <completion epoch>"
PROM=http://localhost:19090 MLFLOW=http://localhost:15000 OPENCOST=http://localhost:19003
ML_APPS=(orbitwatch orbitwatch-ml orbitwatch-anomaly) # the Argo CD Applications with state in orbitwatch
UNDO=()

# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() { local i; trap - EXIT; for (( i=${#UNDO[@]}-1; i>=0; i-- )); do ( eval "${UNDO[i]}" ) || echo "COULD NOT UNDO: ${UNDO[i]}. Do it by hand now"; done; }
since() { echo "$(( $(date +%s) - $1 )) s"; }
mmss() { printf '%dm%02ds' $(( $1 / 60 )) $(( $1 % 60 )); }
stamp() { printf '%s  +%5ds  %s\n' "$(date +%T)" "$(( $(date +%s) - T0 ))" "$1"; [ -n "${TIMELINE:-}" ] && printf '%s %s\n' "$(date +%s)" "$1" >> "$TIMELINE"; }

# --- the data stack ------------------------------------------------------------------------
data_init() {
  local b; b=$(tf bootstrap output -raw state_bucket) || die "no bootstrap stack"
  terraform -chdir=terraform/data init -input=false -no-color -backend-config="bucket=$b" > "$LOGDIR/p7-data-init.txt" 2>&1 \
    || { tail -20 "$LOGDIR/p7-data-init.txt"; die "init of the data stack failed"; }
}
DATA_READY=""
dout() { [ -n "$DATA_READY" ] || { data_init; DATA_READY=1; }; tf data output -raw "$1" 2>/dev/null | tr -d '\r'; }
plan_data() {  # sets DATA_CHANGES=yes|no
  data_init
  c "terraform -chdir=terraform/data validate -no-color" || die "validate failed"
  rm -f terraform/data/tfplan
  c "terraform -chdir=terraform/data plan -input=false -no-color -out=tfplan > $LOGDIR/data-plan.txt 2>&1; grep -E '^Plan:|^No changes|^Error' $LOGDIR/data-plan.txt"
  grep -q '^Error' "$LOGDIR/data-plan.txt" && die "plan failed: see $LOGDIR/data-plan.txt"
  if grep -q '^No changes' "$LOGDIR/data-plan.txt"; then DATA_CHANGES=no; rm -f terraform/data/tfplan; return; fi
  DATA_CHANGES=yes
  c "grep -E '^  # .* will be created' $LOGDIR/data-plan.txt | sed -E 's/^  # //; s/ will be created//; s/\\[.*//' | sort | uniq -c"
}

# --- tools -----------------------------------------------------------------------------------
need_velero() {  # the Velero CLI, the server's version, checksum-verified
  if [ -x "$HOME/bin/velero.exe" ] && velero version --client-only 2>/dev/null | grep -q "Version: $VELERO_VERSION"; then return; fi
  local d f="velero-$VELERO_VERSION-windows-amd64.tar.gz"; d=$(mktemp -d)
  gh release download "$VELERO_VERSION" -R vmware-tanzu/velero -p "$f" -p CHECKSUM -D "$(cygpath -m "$d")" || die "download of the Velero CLI failed"
  (cd "$d" && grep -E " \*?$f\$" CHECKSUM | sha256sum -c -) || die "checksum of the Velero CLI does not match"
  tar -xzf "$d/$f" -C "$d" && mkdir -p "$HOME/bin" && cp "$d/velero-$VELERO_VERSION-windows-amd64/velero.exe" "$HOME/bin/velero.exe" && rm -rf "$d"
  velero version --client-only | grep Version
}

# A port-forward for this run (stopped by the EXIT trap). Port-forward enters the pod's own
# network namespace: it needs no NetworkPolicy rule, and works while the app namespace is gone
pf() {  # $1 namespace  $2 service  $3 local:remote  $4 path that answers
  kubectl -n "$1" port-forward "svc/$2" "$3" > "$LOGDIR/p7-pf-$2.txt" 2>&1 < /dev/null &
  PF_PID=$!; PF_PIDS+=("$PF_PID"); UNDO+=("kill $PF_PID 2>/dev/null || true")
  curl -s --retry 20 --retry-delay 1 --retry-connrefused "http://localhost:${3%%:*}$4" > /dev/null || die "$2 does not answer on localhost:${3%%:*}"
}
PF_PIDS=()
prom_up() { pf monitoring kps-prometheus 19090:9090 /-/ready; }
pprom() {  # first value of a PromQL query, through the port-forward
  curl -s -G --data-urlencode "query=$1" "$PROM/api/v1/query" \
    | python -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "no data")' | tr -d '\r'
}
palert() {  # pending, firing or inactive
  curl -s "$PROM/api/v1/alerts" | python -c 'import json,sys
s=[a["state"] for a in json.load(sys.stdin)["data"]["alerts"] if a["labels"]["alertname"]==sys.argv[1]]
print("firing" if "firing" in s else s[0] if s else "inactive")' "$1" 2>/dev/null | tr -d '\r'
}

# --- the state that has to survive ----------------------------------------------------------
pinned() { sed -nE "s/^  $1: \"(.*)\"$/\1/p" deploy/helm/orbitwatch-anomaly/values.yaml; }
aro() { kubectl -n orbitwatch get rollout orbitwatch-anomaly -o jsonpath="$1" 2>/dev/null; }
app_host() { tf platform output -raw app_host | tr -d '\r'; }
alb_dns() { kubectl -n orbitwatch get ingress orbitwatch -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null; }
# HTTPS through the ALB with the app's own name and certificate, without the local DNS cache:
# a record deleted with the namespace stays cached as "no such name" for up to 15 minutes
api() {  # $1 = path
  local dns; dns=$(alb_dns); [ -n "$dns" ] || return 1
  curl -s -m 15 --connect-to "$(app_host):443:$dns:443" "https://$(app_host)$1"
}
api_status() { local dns; dns=$(alb_dns); [ -n "$dns" ] || { echo 000; return; }; status_of --connect-to "$(app_host):443:$dns:443" "https://$(app_host)/readyz"; }

# The ML Applications with what is not committed (as in p6.sh)
apply_ml_apps() {
  local urls b app
  { urls=$(tf platform output -json ml_ecr_repository_urls) && b=$(tf platform output -raw ml_bucket); } || die "missing Terraform outputs"
  for app in ml anomaly; do
    printf '\n\033[1;36m$ sed "<fill in the ECR URL and the bucket>" deploy/argocd/orbitwatch-%s-app.yaml | kubectl apply -f -\033[0m\n' "$app"
    sed -e "s#ML_IMAGE_REPOSITORY_PLACEHOLDER.*#$(python -c 'import json,sys; print(json.loads(sys.argv[1])["orbitwatch-ml"])' "$urls")#" \
        -e "s#ANOMALY_IMAGE_REPOSITORY_PLACEHOLDER.*#$(python -c 'import json,sys; print(json.loads(sys.argv[1])["orbitwatch-anomaly"])' "$urls")#" \
        -e "s#ML_BUCKET_PLACEHOLDER.*#$b#" "deploy/argocd/orbitwatch-$app-app.yaml" | tr -d '\r' | kubectl apply -f - \
      || die "could not apply orbitwatch-$app"
  done
}

# Everything a restore has to bring back, as one JSON line. $1 = file
snapshot() {
  local f=$1 reg
  kubectl -n orbitwatch get configmap orbitwatch-tle -o json > "$LOGDIR/p7-cache.json" 2>/dev/null || echo '{}' > "$LOGDIR/p7-cache.json"
  pf orbitwatch mlflow 15000:5000 /health
  reg=$(python - "$MLFLOW" <<'PY'
import json, sys, urllib.parse, urllib.request
base = sys.argv[1]
def get(path, **q):
    return json.load(urllib.request.urlopen(f"{base}{path}?{urllib.parse.urlencode(q)}", timeout=20))
def post(path, body):
    req = urllib.request.Request(base + path, json.dumps(body).encode(), {"Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(req, timeout=20))
versions = sorted(get("/api/2.0/mlflow/model-versions/search", filter="name='orbit-anomaly'", max_results=100).get("model_versions", []),
                  key=lambda v: int(v["version"]))
try:
    champion = get("/api/2.0/mlflow/registered-models/alias", name="orbit-anomaly", alias="champion")["model_version"]["version"]
except Exception:
    champion = None
exps = [e["experiment_id"] for e in post("/api/2.0/mlflow/experiments/search", {"max_results": 100}).get("experiments", [])]
runs = post("/api/2.0/mlflow/runs/search", {"experiment_ids": exps, "max_results": 1000}).get("runs", []) if exps else []
print(json.dumps({"versions": [f'{v["version"]}:{v["run_id"][:8]}' for v in versions], "champion": champion, "runs": len(runs)}))
PY
) || reg='{"versions": null, "champion": null, "runs": null}'
  kill "$PF_PID" 2>/dev/null # this MLflow port-forward only
  python - "$f" "$reg" "$(api /readyz)" "$(pinned version)" "$(pprom 'sum(orbitwatch_anomaly_model_loaded{namespace="orbitwatch"})')" "$LOGDIR/p7-cache.json" <<'PY'
import hashlib, json, sys
f, reg, ready, pinned, loaded, cache = sys.argv[1:]
cm = json.load(open(cache))
data = cm.get("data") or {}
ready = json.loads(ready) if ready.startswith("{") else {}
out = {"cache_sha256": hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()[:16] if data else None,
       "cache_bytes": sum(len(v) for v in data.values()),
       "satellites": ready.get("satellites"), "source": ready.get("source"),
       "model_pinned": pinned or None, "scorer_pods_verified": loaded, **json.loads(reg)}
open(f, "w").write(json.dumps(out) + "\n")
for k, v in out.items():
    print(f"  {k:22} {v}")
PY
}
# Before a drill: the registry must hold the model Git pins. MLflow's SQLite is on an emptyDir, so
# any MLflow restart empties it (a resources change did, before dr2's first run)
baseline_whole() {  # $1 = snapshot
  python -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if (not d["model_pinned"]) or (d["versions"] and d["champion"]) else 1)' "$1" \
    || die "MLflow's registry is empty while model $(pinned version) is pinned: run bash scripts/p7.sh mlflow-restore, then the drill"
}

# The same fields before and after. Prints the comparison; returns 1 if a field that must survive differs
compare() {  # $1 before  $2 after
  python - "$1" "$2" <<'PY'
import json, sys
a, b = (json.load(open(p)) for p in sys.argv[1:])
import os
bad = 0
must = ["model_pinned", "versions", "champion", "runs"]
if os.environ.get("CACHE_REFRESHED") != "yes":
    must.append("cache_sha256")   # unchanged, unless a refresh job ran after the restore
elif not b.get("cache_bytes"):
    print("  the refreshed cache is empty"); bad += 1
for k in a:
    same = a[k] == b.get(k)
    flag = "same" if same else ("DIFFERENT" if k in must else "changed")
    bad += (not same and k in must)
    print(f"  {k:22} {str(a[k]):40.40} {str(b.get(k)):40.40} {flag}")
if b.get("satellites") is None or b["satellites"] < 11:
    print("  fewer than 11 satellites served"); bad += 1
sys.exit(1 if bad else 0)
PY
}

# --- Velero ------------------------------------------------------------------------------------
# An ad-hoc backup from the daily schedule's template; checks the volume, the lock and the
# replica. Sets BACKUP and BACKUP_DONE (epoch of completion)
do_backup() {
  local b r rr key phase st
  BACKUP=$1
  b=$(dout backup_bucket) r=$(dout replica_bucket) rr=$(dout replica_region)
  [ -n "$b" ] && [ -n "$r" ] || die "no data stack outputs"
  c "velero backup create $BACKUP --from-schedule velero-orbitwatch-daily --wait" || die "velero backup create failed"
  phase=$(kubectl -n velero get backup "$BACKUP" -o jsonpath='{.status.phase}')
  c "velero backup describe $BACKUP --details"
  [ "$phase" = Completed ] || die "backup $BACKUP is $phase"
  c "kubectl -n velero get podvolumebackups -l velero.io/backup-name=$BACKUP -o custom-columns=POD:.spec.pod.name,VOLUME:.spec.volume,UPLOADER:.spec.uploaderType,PHASE:.status.phase,BYTES:.status.progress.totalBytes"
  [ "$(kubectl -n velero get podvolumebackups -l "velero.io/backup-name=$BACKUP" -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}' | grep -c Completed)" -ge 1 ] \
    || die "no completed volume backup: MLflow's database is not in $BACKUP"
  BACKUP_DONE=$(date -d "$(kubectl -n velero get backup "$BACKUP" -o jsonpath='{.status.completionTimestamp}')" +%s)
  echo "$BACKUP $BACKUP_DONE" > "$LAST_BACKUP"
  echo "Items backed up: $(kubectl -n velero get backup "$BACKUP" -o jsonpath='{.status.progress.itemsBackedUp}'), completed $(date -d "@$BACKUP_DONE" '+%F %T')"

  key="velero/backups/$BACKUP/velero-backup.json"
  hdr "Object Lock on the backup"
  c "aws s3 ls s3://$b/velero/backups/$BACKUP/"
  c "aws s3api get-object-retention --bucket $b --key $key --query Retention --output table"
  hdr "the copy in $rr (S3 Cross-Region Replication)"
  for _ in $(seq 1 40); do
    st=$(aws s3api head-object --bucket "$b" --key "$key" --query ReplicationStatus --output text 2>/dev/null | tr -d '\r')
    [ "$st" = COMPLETED ] && break
    [ "$st" = FAILED ] && die "replication of $key FAILED"
    sleep 15
  done
  c "aws s3api head-object --bucket $b --key $key --query '{ReplicationStatus:ReplicationStatus,VersionId:VersionId}' --output table"
  [ "$st" = COMPLETED ] || die "$key not replicated after 10 minutes (status ${st:-none})"
  c "aws s3api head-object --region $rr --bucket $r --key $key --query '{ReplicationStatus:ReplicationStatus,ObjectLockMode:ObjectLockMode,RetainUntil:ObjectLockRetainUntilDate,Encryption:ServerSideEncryption,LastModified:LastModified}' --output table"
  c "aws s3 ls --region $rr s3://$r/velero/backups/$BACKUP/"
}

# Freeze / unfreeze the Applications that own the orbitwatch namespace. Frozen, Argo CD shows
# the difference but changes nothing, so the restore is the only writer
freeze() {
  local a
  for a in "${ML_APPS[@]}"; do
    kubectl -n argocd patch application "$a" --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]' > /dev/null 2>&1
    [ "$(kubectl -n argocd get application "$a" -o jsonpath='{.status.operationState.phase}')" = Running ] \
      && kubectl -n argocd patch application "$a" --type merge -p '{"status":{"operationState":{"phase":"Terminating"}}}' > /dev/null 2>&1
    echo "  $a: auto-sync $(kubectl -n argocd get application "$a" -o jsonpath='{.spec.syncPolicy.automated}' | grep -q . && echo STILL ON || echo off)"
  done
}
unfreeze() { apply_app; apply_ml_apps; }
no_namespace() { ! kubectl get namespace orbitwatch > /dev/null 2>&1; }

wait_restored() {  # $1 = seconds. The app, the scorer and MLflow are back and ready
  local end=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    if [ "$(kubectl -n orbitwatch get rollout orbitwatch -o jsonpath='{.status.phase}' 2>/dev/null)" = Healthy ] \
       && [ "$(aro '{.status.phase}')" = Healthy ] \
       && [ "$(kubectl -n orbitwatch get deploy mlflow -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ]; then return 0; fi
    sleep 5
  done
  return 1
}

# Every node-agent Ready before a restore. A node Karpenter launches for the restored pods
# themselves can still be a few seconds ahead of its node-agent: wait_volume_restores covers that
node_agents_ready() {
  local d r
  for _ in $(seq 1 60); do
    d=$(kubectl -n velero get ds node-agent -o jsonpath='{.status.desiredNumberScheduled}') r=$(kubectl -n velero get ds node-agent -o jsonpath='{.status.numberReady}')
    [ -n "$d" ] && [ "$d" = "$r" ] && { echo "node-agent ready on $r of $d nodes"; return 0; }
    sleep 5
  done
  die "node-agent is ready on ${r:-0} of ${d:-?} nodes"
}

# Waits for every PodVolumeRestore of $1 to finish. 0 = all Completed
wait_volume_restores() {
  local st
  for _ in $(seq 1 120); do
    st=$(kubectl -n velero get podvolumerestores -l "velero.io/restore-name=$1" -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}')
    [ -n "$st" ] && ! grep -qvE '^Completed$' <<< "$st" && return 0
    grep -qE '^Failed$' <<< "$st" && return 1
    sleep 5
  done
  return 1
}

# MLflow's volume only, again: its Deployment, ReplicaSet and pod come back from the backup with
# the restore-wait init container, and the node-agent on that node fills the volume
retry_mlflow_volume() {  # $1 = backup
  echo "MLflow's volume was not restored: deleting MLflow and restoring it (and only it) again"
  kubectl -n orbitwatch delete deploy mlflow --wait=true --timeout=120s
  kubectl -n orbitwatch wait --for=delete pod -l app=mlflow --timeout=120s 2>/dev/null
  node_agents_ready
  RESTORE="restore-$1-mlflow-$(date +%H%M%S)"
  c "velero restore create $RESTORE --from-backup $1 --include-namespaces orbitwatch --selector app=mlflow --include-resources deployments.apps,replicasets.apps,pods --wait" \
    || die "velero restore create failed"
  wait_volume_restores "$RESTORE" || die "MLflow's volume is still not restored ($RESTORE)"
}

restore() {  # $1 = backup. Restores the orbitwatch namespace; sets RESTORE
  node_agents_ready
  RESTORE="restore-$1-$(date +%H%M%S)"
  # Jobs would run again; AnalysisRuns would re-measure an old canary. Both stay in the backup
  # as history, and are not brought back to life
  c "velero restore create $RESTORE --from-backup $1 --include-namespaces orbitwatch --exclude-resources jobs.batch,analysisruns.argoproj.io --wait" \
    || die "velero restore create failed"
  c "velero restore describe $RESTORE"
  case "$(kubectl -n velero get restore "$RESTORE" -o jsonpath='{.status.phase}')" in
    Completed|PartiallyFailed) ;;
    *) die "restore $RESTORE: $(kubectl -n velero get restore "$RESTORE" -o jsonpath='{.status.phase}')" ;;
  esac
  local first=$RESTORE
  if ! wait_volume_restores "$RESTORE"; then retry_mlflow_volume "$1"; fi
  # "node-agent pod is not running in node X" makes a restore PartiallyFailed when X is a node
  # launched for the restored pods; harmless when the volume restore then Completed on X
  c "kubectl -n velero get podvolumerestores -l velero.io/restore-name=$RESTORE -o custom-columns=POD:.spec.pod.name,VOLUME:.spec.volume,PHASE:.status.phase,NODE:.status.node,BYTES:.status.progress.totalBytes"
  [ "$RESTORE" = "$first" ] || echo "(the first restore, $first, left the volume empty)"
}

# Restored pods keep the readiness gate of the old cluster's ALB target group. After a full
# rebuild the TargetGroupBindings have new names, so the gate can never pass: recreate those
# pods (they hold no state). Waits for the Ingress to have its ALB first
fix_stale_gates() {
  local tgbs p gate
  for _ in $(seq 1 60); do [ -n "$(alb_dns)" ] && [ -n "$(kubectl -n orbitwatch get targetgroupbindings -o name 2>/dev/null)" ] && break; sleep 5; done
  [ -n "$(alb_dns)" ] || die "the Ingress has no ALB: kubectl -n orbitwatch describe ingress orbitwatch"
  tgbs=$(kubectl -n orbitwatch get targetgroupbindings -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
  for p in $(kubectl -n orbitwatch get pods -o jsonpath='{range .items[*]}{.metadata.name}={.spec.readinessGates[0].conditionType}{"\n"}{end}' | grep 'target-health'); do
    gate=${p#*=target-health.elbv2.k8s.aws/}
    grep -qx "$gate" <<< "$tgbs" || { echo "pod ${p%%=*}: its readiness gate names $gate, which this cluster doesn't have: recreating it"; kubectl -n orbitwatch delete pod "${p%%=*}" --wait=false > /dev/null; }
  done
}

verify_restored() {  # $1 = snapshot before. Prints the checks; returns 1 if one fails
  local fail=0 pod
  echo "HTTPS through the ALB: $(api_status)"; [ "$(api_status)" = 200 ] || fail=1
  c "kubectl -n orbitwatch get rollout,deploy,cronjob,ingress,externalsecret,networkpolicy"
  pod=$(kubectl -n orbitwatch get pod -l app=mlflow -o jsonpath='{.items[0].metadata.name}')
  echo "MLflow pod $pod, init containers: $(kubectl -n orbitwatch get pod "$pod" -o jsonpath='{.spec.initContainers[*].name}') (restore-wait = restored by Velero, admitted by Kyverno)"
  echo "Scorer: $(kubectl -n orbitwatch logs -l app=orbitwatch-anomaly --tail=-1 --prefix 2>/dev/null | grep -c '"result": *"loaded"') pod logs say \"model verified and loaded\", $(pprom 'sum(orbitwatch_anomaly_model_refused{namespace="orbitwatch"})') refusals"
  echo "Kyverno refusals in orbitwatch, last 30 min: $(pprom 'sum(increase(kyverno_admission_requests_total{resource_namespace="orbitwatch",request_allowed="false"}[30m])) or vector(0)')"
  echo "API answer for the ISS: $(api /satellites/25544/position | python -c 'import json,sys; d=json.load(sys.stdin); print({k: d.get(k) for k in ("name","norad_id")}, "anomaly:", {k: (d.get("anomaly") or {}).get(k) for k in ("status","model_version","flagged")})' 2>/dev/null)"
  echo; echo "State after the restore:"
  snapshot "$LOGDIR/p7-$STEP-after.json"
  echo; echo "                         before                                   after"
  # Argo CD's sync hook (or a missed CronJob run) may download a newer catalog after the restore
  CACHE_REFRESHED=$(kubectl -n orbitwatch get jobs -o json | python -c 'import json,sys,datetime as dt
t = int(sys.argv[1])
def after(j): return dt.datetime.fromisoformat(j["metadata"]["creationTimestamp"].replace("Z", "+00:00")).timestamp() > t
print("yes" if any(j["metadata"]["name"].startswith("orbitwatch-tle-refresh") and (j.get("status") or {}).get("succeeded") and after(j)
                   for j in json.load(sys.stdin)["items"]) else "no")' "${RS:-0}")
  [ "$CACHE_REFRESHED" = yes ] && echo "A catalog refresh ran after the restore: the cache is newer, so its hash may differ"
  CACHE_REFRESHED=$CACHE_REFRESHED compare "$1" "$LOGDIR/p7-$STEP-after.json" || fail=1
  return $fail
}

# --- cost ------------------------------------------------------------------------------------
cost_report() {  # $1 = window in hours. Prints the numbers and writes $LOGDIR/p7-cost.json
  python - "$1" "$LOGDIR/p7-cost.json" "$PROM" "$OPENCOST" "$(git log --reverse --format=%as | head -1)" <<'PY'
import datetime as dt, json, subprocess, sys, urllib.parse, urllib.request
hours, out, prom, opencost, project_start = float(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
now = dt.datetime.now(dt.timezone.utc); start = now - dt.timedelta(hours=hours)
def aws(*args, region="us-east-1"):
    r = subprocess.run(["aws", *args, "--region", region, "--output", "json"], capture_output=True, text=True)
    if r.returncode: raise RuntimeError(r.stderr.strip()[:300])
    return json.loads(r.stdout or "{}")
def q(expr):
    u = f"{prom}/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    return json.load(urllib.request.urlopen(u, timeout=60))["data"]["result"]
def od_price(**f):
    flt = [{"Type": "TERM_MATCH", "Field": k, "Value": v} for k, v in f.items()]
    svc = flt.pop(0)["Value"]
    for p in aws("pricing", "get-products", "--service-code", svc, "--filters", json.dumps(flt), "--max-items", "5")["PriceList"]:
        for term in json.loads(p)["terms"].get("OnDemand", {}).values():
            for dim in term["priceDimensions"].values():
                usd = float(dim["pricePerUnit"]["USD"])
                if usd > 0: return usd
    return None
W = f"{int(hours * 3600)}s"
res = {"window_hours": hours, "from": start.isoformat(timespec="minutes"), "to": now.isoformat(timespec="minutes")}

# 1. Node-hours per instance type, capacity type and zone (kube-state-metrics, one sample a minute)
rows = q(f'sum by (label_workload, label_node_kubernetes_io_instance_type, label_karpenter_sh_capacity_type, label_topology_kubernetes_io_zone) '
         f'(count_over_time(kube_node_labels{{job="kube-state-metrics"}}[{W}:1m])) / 60')
nodes = []
for r in rows:
    m = r["metric"]
    nodes.append({"pool": m.get("label_workload", "?"), "type": m.get("label_node_kubernetes_io_instance_type", "?"),
                  "capacity": m.get("label_karpenter_sh_capacity_type") or "on-demand", "zone": m.get("label_topology_kubernetes_io_zone", "?"),
                  "hours": round(float(r["value"][1]), 2)})
# 2. On-demand price (Pricing API) and the Spot price actually in effect (EC2 Spot price history)
def spot_avg(itype, zone):
    h = aws("ec2", "describe-spot-price-history", "--instance-types", itype, "--availability-zone", zone,
            "--product-descriptions", "Linux/UNIX", "--start-time", (start - dt.timedelta(days=1)).isoformat(), "--end-time", now.isoformat())["SpotPriceHistory"]
    pts = sorted((dt.datetime.fromisoformat(p["Timestamp"].replace("Z", "+00:00")), float(p["SpotPrice"])) for p in h)
    if not pts: return None
    total, t, price = 0.0, start, [p for ts, p in pts if ts <= start][-1:] or [pts[0][1]]
    price = price[0]
    for ts, p in [x for x in pts if x[0] > start]:
        total += (ts - t).total_seconds() * price; t, price = ts, p
    total += (now - t).total_seconds() * price
    return total / (now - start).total_seconds()
od_cache = {}
for n in nodes:
    if n["type"] not in od_cache:
        od_cache[n["type"]] = od_price(serviceCode="AmazonEC2", instanceType=n["type"], location="US East (N. Virginia)", operatingSystem="Linux",
                                       tenancy="Shared", preInstalledSw="NA", capacitystatus="Used")
    n["on_demand_usd_h"] = od_cache[n["type"]]
    n["paid_usd_h"] = spot_avg(n["type"], n["zone"]) if n["capacity"] == "spot" else n["on_demand_usd_h"]
    n["paid_usd"] = round(n["hours"] * (n["paid_usd_h"] or 0), 4)
    n["on_demand_usd"] = round(n["hours"] * (n["on_demand_usd_h"] or 0), 4)
apps = [n for n in nodes if n["pool"] == "apps"]
paid, od = sum(n["paid_usd"] for n in apps), sum(n["on_demand_usd"] for n in apps)
res["nodes"] = nodes
res["apps_paid_usd"], res["apps_on_demand_usd"] = round(paid, 4), round(od, 4)
res["spot_savings_pct"] = round(100 * (1 - paid / od), 1) if od else None
print(f"Node-hours in the last {hours:g} h ({start:%F %H:%M} to {now:%H:%M} UTC):")
print(f"  {'pool':7} {'type':11} {'capacity':10} {'zone':11} {'hours':>6} {'paid $/h':>9} {'on-dem $/h':>10} {'paid $':>8} {'on-dem $':>9}")
for n in sorted(nodes, key=lambda n: (n["pool"], n["type"], n["zone"])):
    print(f"  {n['pool']:7} {n['type']:11} {n['capacity']:10} {n['zone']:11} {n['hours']:6.2f} {n['paid_usd_h'] or 0:9.4f} {n['on_demand_usd_h'] or 0:10.4f} {n['paid_usd']:8.4f} {n['on_demand_usd']:9.4f}")
print(f"App pool: paid ${paid:.4f}, the same hours on demand ${od:.4f}: Spot saved {res['spot_savings_pct']}%")

# 3. Consolidation: what Karpenter removed, and the pool's size over the window
dis = q(f'sum by (reason) (increase(karpenter_nodeclaims_disrupted_total{{nodepool="apps"}}[{W}]))')
res["disrupted_by_reason"] = {r["metric"].get("reason", "?"): round(float(r["value"][1])) for r in dis}
size = {k: q(f'{k}_over_time(count(kube_node_labels{{job="kube-state-metrics",label_workload="apps"}})[{W}:1m])') for k in ("max", "avg", "min")}
res["app_nodes"] = {k: round(float(v[0]["value"][1]), 2) if v else None for k, v in size.items()}
avg_price = paid / sum(n["hours"] for n in apps) if apps and sum(n["hours"] for n in apps) else 0
if res["app_nodes"]["max"]:
    res["peak_sized_pool_extra_usd"] = round((res["app_nodes"]["max"] - res["app_nodes"]["avg"]) * hours * avg_price, 4)
print(f"Karpenter disruptions (app pool): {res['disrupted_by_reason'] or 'none recorded'}")
print(f"App nodes: min {res['app_nodes']['min']}, average {res['app_nodes']['avg']}, max {res['app_nodes']['max']}. "
      f"A fixed pool sized for the peak would have cost ${res.get('peak_sized_pool_extra_usd', 0):.4f} more over the window")

# 4. OpenCost: cost per namespace over the window
try:
    oc = json.load(urllib.request.urlopen(f"{opencost}/allocation/compute?window={int(hours)}h&aggregate=namespace&accumulate=true", timeout=120))
    alloc = {k: round(v.get("totalCost", 0), 4) for k, v in (oc.get("data") or [{}])[0].items()}
except Exception as e:
    alloc = {"error": str(e)[:120]}
res["opencost_by_namespace"] = alloc
print("OpenCost, cost per namespace over the window ($):")
for k, v in sorted(alloc.items(), key=lambda kv: -kv[1] if isinstance(kv[1], float) else 0):
    print(f"  {k:24} {v}")

# 5. The idle floor: what an empty cluster costs per hour, from the price list and what is running
def usage_price(svc, usagetype):
    return od_price(serviceCode=svc, usagetype=usagetype)
floor = {
    "eks_control_plane": usage_price("AmazonEKS", "USE1-AmazonEKS-Hours:perCluster"),
    "nat_gateway": usage_price("AmazonEC2", "USE1-NatGateway-Hours"),
    "alb": usage_price("AWSELB", "USE1-LoadBalancerUsage"),
    "public_ipv4_each": usage_price("AmazonVPC", "USE1-PublicIPv4:InUseAddress"),
}
nat = len(aws("ec2", "describe-nat-gateways", "--filter", "Name=state,Values=available", "Name=tag:Project,Values=orbitwatch-eks-platform")["NatGateways"])
eips = len([a for a in aws("ec2", "describe-addresses")["Addresses"] if any(t["Key"] == "Project" and t["Value"] == "orbitwatch-eks-platform" for t in a.get("Tags", []))])
albs = [l for l in aws("elbv2", "describe-load-balancers")["LoadBalancers"] if l["LoadBalancerName"].startswith("k8s-orbitwat")]
alb_ips = sum(len(l["AvailabilityZones"]) for l in albs)
system = [n for n in nodes if n["pool"] == "system"]
sys_now = q('count(kube_node_labels{job="kube-state-metrics",label_workload="system"})')
sys_count = int(float(sys_now[0]["value"][1])) if sys_now else 4
sys_price = od_cache.get("t3.medium") or od_price(serviceCode="AmazonEC2", instanceType="t3.medium", location="US East (N. Virginia)",
                                                  operatingSystem="Linux", tenancy="Shared", preInstalledSw="NA", capacitystatus="Used")
gp3 = od_price(serviceCode="AmazonEC2", usagetype="USE1-EBS:VolumeUsage.gp3") or 0.08
items = {
    "EKS control plane": floor["eks_control_plane"] or 0.10,
    f"NAT gateway x{nat}": nat * (floor["nat_gateway"] or 0.045),
    f"ALB x{len(albs)} (before LCUs)": len(albs) * (floor["alb"] or 0.0225),
    f"public IPv4 x{eips + alb_ips} (NAT EIPs, ALB nodes)": (eips + alb_ips) * (floor["public_ipv4_each"] or 0.005),
    f"system nodes t3.medium x{sys_count}": sys_count * (sys_price or 0.0416),
    f"node root volumes gp3 {sys_count}x20 GiB": sys_count * 20 * gp3 / 730,
}
res["idle_floor_usd_h"] = {k: round(v, 4) for k, v in items.items()}
total_h = sum(items.values())
res["idle_floor_total_usd_h"], res["idle_floor_month_usd"] = round(total_h, 4), round(total_h * 730, 2)
print("The idle floor: an empty cluster, per hour:")
for k, v in items.items():
    print(f"  {k:46} ${v:.4f}")
print(f"  {'total':46} ${total_h:.4f}  (${total_h * 730:.2f} a month if left running)")

# 6. Cost Explorer: the whole project, by service (account level: Project tag not activated)
end = (now + dt.timedelta(days=1)).date().isoformat()
try:
    ce = aws("ce", "get-cost-and-usage", "--time-period", f"Start={project_start},End={end}", "--granularity", "DAILY",
             "--metrics", "UnblendedCost", "--group-by", "Type=DIMENSION,Key=SERVICE")
    by_svc, by_day = {}, {}
    for d in ce["ResultsByTime"]:
        for g in d["Groups"]:
            v = float(g["Metrics"]["UnblendedCost"]["Amount"])
            by_svc[g["Keys"][0]] = by_svc.get(g["Keys"][0], 0) + v
            by_day[d["TimePeriod"]["Start"]] = by_day.get(d["TimePeriod"]["Start"], 0) + v
    res["ce_by_service"] = {k: round(v, 2) for k, v in sorted(by_svc.items(), key=lambda kv: -kv[1]) if v >= 0.005}
    res["ce_by_day"] = {k: round(v, 2) for k, v in sorted(by_day.items())}
    res["ce_total"] = round(sum(by_svc.values()), 2)
    print(f"Cost Explorer, the whole account from {project_start} to today, by service (lab account; includes other labs run in it):")
    for k, v in res["ce_by_service"].items():
        print(f"  {k:60} ${v:9.2f}")
    print(f"  {'total':60} ${res['ce_total']:9.2f}")
except Exception as e:
    res["ce_error"] = str(e); print("Cost Explorer:", e)
open(out, "w").write(json.dumps(res, indent=1) + "\n")
PY
}

# Requests, allocatable and Karpenter's nodes now. $1 = output file
packing() {
  kubectl get nodes -o json > "$LOGDIR/p7-nodes.json" && kubectl get pods -A --field-selector=status.phase!=Succeeded,status.phase!=Failed -o json > "$LOGDIR/p7-pods.json" || return 1
  python - "$LOGDIR/p7-nodes.json" "$LOGDIR/p7-pods.json" "$1" <<'PY'
import json, re, sys
def cpu(v): return float(v[:-1]) / 1000 if v.endswith("m") else float(v)
def mem(v):
    m = re.fullmatch(r"(\d+(?:\.\d+)?)([KMGT]i?)?", v); n, u = float(m.group(1)), m.group(2) or ""
    return n * {"": 1, "Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40, "K": 1e3, "M": 1e6, "G": 1e9}[u] / 2**30
nodes = {n["metadata"]["name"]: {"pool": n["metadata"]["labels"].get("workload", "?"), "type": n["metadata"]["labels"].get("node.kubernetes.io/instance-type"),
          "capacity": n["metadata"]["labels"].get("karpenter.sh/capacity-type", "on-demand"),
          "cpu": cpu(n["status"]["allocatable"]["cpu"]), "mem": mem(n["status"]["allocatable"]["memory"]), "rcpu": 0.0, "rmem": 0.0}
         for n in json.load(open(sys.argv[1]))["items"]}
for p in json.load(open(sys.argv[2]))["items"]:
    n = nodes.get(p["spec"].get("nodeName"))
    if not n: continue
    for c in p["spec"]["containers"]:
        r = c.get("resources", {}).get("requests", {})
        n["rcpu"] += cpu(r.get("cpu", "0")); n["rmem"] += mem(r.get("memory", "0"))
out = {}
for pool in sorted({n["pool"] for n in nodes.values()}):
    ns = [n for n in nodes.values() if n["pool"] == pool]
    out[pool] = {"nodes": len(ns), "types": sorted(f'{n["type"]}/{n["capacity"]}' for n in ns),
                 "cpu_requested": round(sum(n["rcpu"] for n in ns), 2), "cpu_allocatable": round(sum(n["cpu"] for n in ns), 2),
                 "mem_requested_gib": round(sum(n["rmem"] for n in ns), 2), "mem_allocatable_gib": round(sum(n["mem"] for n in ns), 2)}
    o = out[pool]
    print(f"  {pool:7} {o['nodes']} nodes {', '.join(o['types'])}")
    print(f"          CPU requested {o['cpu_requested']} of {o['cpu_allocatable']} ({100 * o['cpu_requested'] / o['cpu_allocatable']:.0f}%), "
          f"memory {o['mem_requested_gib']} of {o['mem_allocatable_gib']} GiB ({100 * o['mem_requested_gib'] / o['mem_allocatable_gib']:.0f}%)")
json.dump(out, open(sys.argv[3], "w"), indent=1)
PY
}

dr2_finish() {  # needs T0 TD BK BK_DONE RS TIMELINE
  wait_restored 1200 || { c "kubectl -n orbitwatch get pods"; die "not ready 20 minutes after the restore"; }
  stamp "API, scorer and MLflow ready (restored)"

  hdr "DR2 5/6: Argo CD takes over the restored namespace"
  # A Grafana pod that waited long for its secret (it comes with the monitoring Application) is in
  # the kubelet's back-off of up to 5 minutes: a fresh pod starts as soon as the secret is there
  [ "$(kubectl -n monitoring get pods -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].status.containerStatuses[?(@.name=="grafana")].ready}')" = true ] \
    || kubectl -n monitoring delete pod -l app.kubernetes.io/name=grafana --wait=false > /dev/null
  bash scripts/p7.sh gitops || die "gitops failed"
  stamp "Argo CD: every Application Synced/Healthy"
  until [ "$(api_status)" = 200 ]; do [ $(( $(date +%s) - T0 )) -gt 5400 ] && die "no HTTP 200 from the API"; sleep 5; done
  SERVING=$(date +%s); stamp "HTTPS 200 from the API through the ALB"

  hdr "DR2 6/6: verify"
  prom_up
  verify_restored "$LOGDIR/p7-dr2-before.json" || die "the restored state is not the state before"
  END=$(date +%s); stamp "verified: the same cache, model and registry"
  hdr "DR2 results"
  python - "$TIMELINE" "$T0" <<'PY'
import sys
rows = [l.split(" ", 1) for l in open(sys.argv[1]) if l.strip()]
t0, prev = int(sys.argv[2]), int(sys.argv[2])
for ts, what in rows:
    ts = int(ts); print(f"  +{(ts - t0) // 60:3d}m{(ts - t0) % 60:02d}s  (step {(ts - prev) // 60:2d}m{(ts - prev) % 60:02d}s)  {what.strip()}"); prev = ts
PY
  printf '%-34s %s\n' "Destroy (before the clock)" "$(mmss $(( T0 - TD )))" "RTO: empty region to HTTPS 200" "$(mmss $(( SERVING - T0 )))" \
    "RTO: empty region to verified" "$(mmss $(( END - T0 )))" "  of which the restore" "$(mmss $(( SERVING - RS )))" \
    "RPO: backup completed before loss" "$(mmss $(( TD - BK_DONE )))" | tee "$LOGDIR/p7-dr2-results.txt"
  bash scripts/p7.sh steady > /dev/null && echo "Steady state after the rebuild: yes" || echo "Steady state after the rebuild: NOT YET (see bash scripts/p7.sh steady)"
  ok "Rebuilt and restored in $(mmss $(( SERVING - T0 ))) (target 30 min)"
}

run() {
trap cleanup EXIT # here: run is a subshell (main pipes it through the masking)
case "$STEP" in
rebuild)
  hdr "plan the data stack (images, models, backups: they outlive the cluster)"; login
  plan_data
  if [ "$DATA_CHANGES" = yes ]; then
    ok "STOP: review the data stack's Plan line, then: bash scripts/p7.sh rebuild-data (applies it, then plans the platform)"
  else
    echo "The data stack is up to date: planning the platform"
    bash scripts/p6.sh rebuild || die "plan failed"
    ok "STOP: review the platform's Plan line, then: bash scripts/p7.sh rebuild-apply"
  fi
  ;;

rebuild-data)
  hdr "apply the data stack"; login
  [ -f terraform/data/tfplan ] || die "no saved plan: run bash scripts/p7.sh rebuild"
  SECONDS=0
  c "terraform -chdir=terraform/data apply -input=false -no-color tfplan 2>&1 | grep -E 'Creation complete|Error|Apply complete' | tail -40"
  rm -f terraform/data/tfplan
  c "terraform -chdir=terraform/data output -no-color"
  dout backup_bucket > /dev/null && [ -n "$(dout backup_bucket)" ] || die "apply did not finish"
  echo "Elapsed: $((SECONDS/60)) min $((SECONDS%60)) s"
  hdr "plan the platform"
  bash scripts/p6.sh rebuild || die "plan failed"
  ok "STOP: review the platform's Plan line, then: bash scripts/p7.sh rebuild-apply"
  ;;

rebuild-apply)
  hdr "apply the platform, then everything on it"; login
  [ -f terraform/platform/tfplan ] || die "no saved plan: run bash scripts/p7.sh rebuild"
  grep -E '^Plan:' "$LOGDIR/platform-plan.txt" > "$APPROVED_PLAN" || die "no Plan line in $LOGDIR/platform-plan.txt"
  echo "Approved, and expected again in dr2: $(cat "$APPROVED_PLAN")"
  T0=$(date +%s)
  for s in rebuild-apply; do bash scripts/p6.sh "$s" || die "p6.sh $s failed"; done
  for s in connect gitops; do bash scripts/p7.sh "$s" || die "p7.sh $s failed"; done
  for s in data train promote; do bash scripts/p6.sh "$s" || die "p6.sh $s failed"; done
  # The first backup: until there is one, VeleroBackupMissing fires (absent) and steady says no
  bash scripts/p7.sh backup || die "p7.sh backup failed"
  ok "Platform up with real state (a model released, the registry, the orbit cache) in $(mmss $(( $(date +%s) - T0 ))). Next: bash scripts/p7.sh backup"
  ;;

connect)
  bash scripts/p6.sh connect || die "connect failed"
  hdr "backup and cost add-ons"; login
  need_velero
  for x in deploy/velero ds/node-agent deploy/opencost deploy/vpa-recommender; do
    ns=velero; case $x in *opencost) ns=opencost ;; *vpa-*) ns=vpa ;; esac
    kubectl -n "$ns" rollout status "$x" --timeout=300s > /dev/null || die "$ns/$x is not ready"
  done
  kubectl -n vpa rollout status deploy/vpa-metrics-server --timeout=180s > /dev/null || die "metrics-server is not ready"
  if ! has_creds velero velero-server; then
    echo "Velero started before its Pod Identity association: restarting it"
    kubectl -n velero rollout restart deploy/velero ds/node-agent > /dev/null
    kubectl -n velero rollout status deploy/velero --timeout=180s > /dev/null; kubectl -n velero rollout status ds/node-agent --timeout=300s > /dev/null
    has_creds velero velero-server || die "Velero has no Pod Identity credentials"
  fi
  echo "velero/velero-server: AWS access through Pod Identity (the server and every node-agent)"
  # kopia's key: from Secrets Manager, not Velero's fixed default (see the VeleroBackupFailed runbook)
  if [ "$(kubectl -n velero get secret velero-repo-credentials -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null)" != ExternalSecret ]; then
    [ -z "$(kubectl -n velero get backuprepositories -o name 2>/dev/null)" ] \
      || die "velero-repo-credentials is not from Secrets Manager, and a kopia repository is already open with it: see docs/runbooks/VeleroBackupFailed.md"
    echo "Velero wrote its default kopia password before External Secrets did: replacing it, then restarting Velero"
    kubectl -n velero delete secret velero-repo-credentials --ignore-not-found > /dev/null
    kubectl -n velero annotate externalsecret velero-repo-credentials force-sync="$(date +%s)" --overwrite > /dev/null
    for _ in $(seq 1 30); do
      [ "$(kubectl -n velero get secret velero-repo-credentials -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null)" = ExternalSecret ] && break; sleep 4
    done
    [ "$(kubectl -n velero get secret velero-repo-credentials -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null)" = ExternalSecret ] || die "External Secrets did not write velero-repo-credentials"
    kubectl -n velero rollout restart deploy/velero ds/node-agent > /dev/null
    kubectl -n velero rollout status deploy/velero --timeout=180s > /dev/null; kubectl -n velero rollout status ds/node-agent --timeout=300s > /dev/null
  fi
  c "kubectl -n velero get externalsecret,secret velero-repo-credentials" # the value is never shown
  for _ in $(seq 1 24); do [ "$(kubectl -n velero get bsl default -o jsonpath='{.status.phase}')" = Available ] && break; sleep 5; done
  c "velero version"
  c "velero backup-location get"
  [ "$(kubectl -n velero get bsl default -o jsonpath='{.status.phase}')" = Available ] || die "the backup location is not Available"
  c "velero schedule get"
  c "velero backup get" # a rebuilt cluster lists the backups already in S3
  c "kubectl get pods -n velero -o wide; kubectl get pods -n opencost; kubectl get pods -n vpa"
  c "kubectl top nodes" || die "metrics-server does not answer"
  c "kubectl get pods -A --field-selector=status.phase=Pending"
  ok "Velero, OpenCost and the VPA recommender are Running"
  ;;

gitops)
  bash scripts/p6.sh gitops || die "gitops failed"
  hdr "right-sizing: VPA in recommendation mode"; login
  c "kubectl apply -f deploy/rightsizing/vpa.yaml" || die "could not apply the VPA objects"
  c "kubectl get vpa -A"
  c "kubectl -n orbitwatch get deploy mlflow -o jsonpath='{.spec.template.metadata.annotations}{\"\\n\"}'"
  c "kubectl -n monitoring get configmap/dashboard-orbitwatch-cost prometheusrule/orbitwatch-backup"
  ok "VPA watches every workload (changes nothing); MLflow's database opts in to file-system backup"
  ;;

steady)
  bash scripts/p6.sh steady || die "the platform is not steady"
  hdr "backups"; login; need_velero
  c "velero backup-location get"
  c "velero schedule get"
  c "velero backup get | head -6"
  [ "$(kubectl -n velero get bsl default -o jsonpath='{.status.phase}')" = Available ] || die "the backup location is not Available"
  ok "Steady, and backups can be made"
  ;;

data|train|promote|mlflow-restore)
  bash scripts/p6.sh "$STEP" || die "$STEP failed"
  ;;

backup)
  hdr "an ad-hoc backup of the orbitwatch namespace"; login; need_velero
  do_backup "${BACKUP_NAME:-manual-$(date -u +%Y%m%d-%H%M%S)}"
  ok "Backup $BACKUP: Completed, MLflow's volume included, locked (governance) and copied to $(dout replica_region)"
  ;;

dr1)
  hdr "DR1: accidental deletion of the orbitwatch namespace"; login; need_velero; sync_main
  printf 'Hypothesis: %s\n\n' "Someone deletes the namespace that holds the API, the scorer, MLflow and the orbit cache. OrbitWatchDown pages within 5 minutes. With Argo CD frozen so it can't race the restore, Velero brings the namespace back from the pre-drill backup in under 15 minutes: the same cache, the same pinned and verified model, the same MLflow registry and champion alias; only what changed after the backup is lost (RPO = time since the backup)." | fold -s -w 110
  bash scripts/p6.sh steady > /dev/null || die "not in steady state: run bash scripts/p7.sh steady"
  prom_up
  hdr "DR1 1/5: what has to come back"
  snapshot "$LOGDIR/p7-dr1-before.json"; baseline_whole "$LOGDIR/p7-dr1-before.json"
  hdr "DR1 2/5: the pre-drill backup"
  do_backup "pre-dr1-$(date -u +%Y%m%d-%H%M%S)"
  TIMELINE="$LOGDIR/p7-dr1-timeline.txt"; : > "$TIMELINE"

  hdr "DR1 3/5: the accident"
  T0=$(date +%s)
  stamp "kubectl delete namespace orbitwatch (backup $BACKUP completed $(( T0 - BACKUP_DONE )) s ago)"
  kubectl delete namespace orbitwatch --wait=false
  UNDO+=("unfreeze") # whatever happens, Argo CD is never left frozen
  DETECTED="" ARGO_SAW=""
  while [ $(( $(date +%s) - T0 )) -lt 900 ]; do
    [ -z "$ARGO_SAW" ] && [ "$(kubectl -n argocd get application orbitwatch -o jsonpath='{.status.health.status}')" != Healthy ] && { ARGO_SAW=$(date +%s); stamp "Argo CD: orbitwatch is $(kubectl -n argocd get application orbitwatch -o jsonpath='{.status.sync.status}/{.status.health.status}')"; }
    [ "$(palert OrbitWatchDown)" = firing ] && { DETECTED=$(date +%s); stamp "OrbitWatchDown firing: paged"; break; }
    sleep 5
  done
  [ -n "$DETECTED" ] || die "OrbitWatchDown did not fire within 15 minutes"

  hdr "DR1 4/5: respond: freeze Argo CD, clear, restore, unfreeze"
  freeze; stamp "Argo CD frozen: ${ML_APPS[*]} no longer sync automatically"
  # What Argo CD re-created before the freeze is a fresh copy of Git, without the state: clear it
  # so the restore is the only writer (docs/dr: why freeze and restore everything)
  until no_namespace; do
    if [ -z "$(kubectl get namespace orbitwatch -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null)" ]; then
      stamp "Argo CD had re-created the namespace from Git (no state in it): deleting it again"
      kubectl delete namespace orbitwatch --wait=false > /dev/null 2>&1
    fi
    sleep 5
  done
  stamp "namespace gone"
  RS=$(date +%s)
  restore "$BACKUP"; stamp "velero restore $RESTORE: $(kubectl -n velero get restore "$RESTORE" -o jsonpath='{.status.phase}')"
  wait_restored 900 || { c "kubectl -n orbitwatch get pods"; die "the app, the scorer or MLflow is not ready 15 minutes after the restore"; }
  stamp "API, scorer and MLflow ready"
  unfreeze; UNDO=("${UNDO[@]/unfreeze}")
  for a in "${ML_APPS[@]}"; do wait_app "$a" 600 || die "$a is $APP_STATE after the unfreeze"; done
  stamp "Argo CD unfrozen: ${ML_APPS[*]} Synced/Healthy (the restored objects are Git's)"
  until [ "$(api_status)" = 200 ]; do [ $(( $(date +%s) - T0 )) -gt 2400 ] && die "no HTTP 200 from the API"; sleep 5; done
  SERVING=$(date +%s); stamp "HTTPS 200 from the API through the ALB"

  hdr "DR1 5/5: verify"
  verify_restored "$LOGDIR/p7-dr1-before.json" || die "the restored state is not the state before"
  END=$(date +%s); stamp "verified: cache, model and registry are the ones before the deletion"
  ZONE=$(tf platform output -raw hosted_zone_id)
  echo "DNS record app.<domain> in Route 53: $(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE" --query "length(ResourceRecordSets[?starts_with(Name, '$(app_host).') && Type=='A'])" --output text) A record(s) (ExternalDNS re-created it)"
  hdr "DR1 results"
  printf '%-34s %s\n' "Time to detect (page)" "$(mmss $(( DETECTED - T0 )))" "Argo CD saw it" "$(mmss $(( ${ARGO_SAW:-$T0} - T0 )))" \
    "Restore (velero) to ready" "$(mmss $(( SERVING - RS )))" "RTO: deletion to HTTPS 200" "$(mmss $(( SERVING - T0 )))" \
    "RTO: deletion to verified" "$(mmss $(( END - T0 )))" "RPO: backup completed before" "$(mmss $(( T0 - BACKUP_DONE )))" | tee "$LOGDIR/p7-dr1-results.txt"
  ok "Namespace restored in $(mmss $(( SERVING - T0 ))) (target 15 min), RPO $(mmss $(( T0 - BACKUP_DONE ))) (target 24 h)"
  ;;

dr3)
  hdr "DR3: the cluster's backup credentials in an attacker's hands"; login
  printf 'Hypothesis: %s\n\n' "Whoever can run a pod as Velero's ServiceAccount gets its AWS role. With it they can't delete a backup's versions, shorten their lock or change the bucket's rules (IAM). Even the account's administrator can't delete a locked version without asking for the governance bypass (Object Lock). Every attempt is in CloudTrail." | fold -s -w 110
  data_init
  B=$(dout backup_bucket) LG=$(dout audit_log_group)
  [ -s "$LAST_BACKUP" ] || die "no backup yet: run bash scripts/p7.sh backup"
  read -r BK _ < "$LAST_BACKUP"
  KEY="velero/backups/$BK/velero-backup.json"
  VID=$(aws s3api list-object-versions --bucket "$B" --prefix "$KEY" --query "Versions[?Key=='$KEY' && IsLatest].VersionId | [0]" --output text | tr -d '\r')
  [ -n "$VID" ] && [ "$VID" != None ] || die "no version of $KEY"
  c "aws s3api get-object-retention --bucket $B --key $KEY --version-id $VID --query Retention --output table"
  T0=$(date +%s)

  hdr "DR3 1/3: a pod with Velero's ServiceAccount (what a stolen credential can do)"
  POD="dr3-attacker-$(date +%s)"
  UNDO+=("kubectl -n velero delete pod $POD --ignore-not-found --wait=false > /dev/null")
  RETAIN=$(date -u -d '+1 hour' +%FT%TZ)
  kubectl -n velero apply -f - > /dev/null <<Y || die "could not create the pod"
apiVersion: v1
kind: Pod
metadata: { name: $POD, labels: { app: dr3-attacker } }
spec:
  serviceAccountName: velero-server
  restartPolicy: Never
  nodeSelector: { workload: system }
  securityContext: { runAsNonRoot: true, runAsUser: 65534, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: aws
      image: $AWSCLI_IMAGE
      env: [{ name: HOME, value: /tmp }, { name: AWS_REGION, value: us-east-1 }, { name: AWS_PAGER, value: "" }]
      resources: { requests: { cpu: 50m, memory: 128Mi }, limits: { memory: 256Mi } }
      securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: ["ALL"] } }
      command: ["/bin/sh", "-c"]
      args:
        - |
          try() { echo; echo "\$ \$*"; "\$@" 2>&1 | tail -3; }
          try aws sts get-caller-identity --query Arn --output text
          try aws s3api delete-object --bucket $B --key $KEY --version-id $VID
          try aws s3api delete-object --bucket $B --key $KEY --version-id $VID --bypass-governance-retention
          try aws s3api put-object-retention --bucket $B --key $KEY --version-id $VID --bypass-governance-retention --retention Mode=GOVERNANCE,RetainUntilDate=$RETAIN
          try aws s3api put-bucket-lifecycle-configuration --bucket $B --lifecycle-configuration '{"Rules":[{"ID":"x","Status":"Enabled","Filter":{},"Expiration":{"Days":1}}]}'
          try aws s3api put-object-lock-configuration --bucket $B --object-lock-configuration '{"ObjectLockEnabled":"Enabled"}'
Y
  for _ in $(seq 1 60); do
    case "$(kubectl -n velero get pod "$POD" -o jsonpath='{.status.phase}')" in Succeeded|Failed) break ;; esac; sleep 3
  done
  c "kubectl -n velero logs $POD"
  OUT=$(kubectl -n velero logs "$POD")
  grep -q 'assumed-role/orbitwatch-velero' <<< "$OUT" || die "the pod did not get Velero's role"
  [ "$(grep -c 'AccessDenied' <<< "$OUT")" -ge 5 ] || die "fewer than 5 refusals: an attempt went through"

  hdr "DR3 2/3: the account's administrator, without the bypass"
  c "aws s3api delete-object --bucket $B --key $KEY --version-id $VID 2>&1 | tail -2"
  aws s3api head-object --bucket "$B" --key "$KEY" --version-id "$VID" > /dev/null || die "the locked version is gone"
  c "aws s3api list-object-versions --bucket $B --prefix $KEY --query '{Versions:Versions[].{Key:Key,VersionId:VersionId,IsLatest:IsLatest},DeleteMarkers:DeleteMarkers}' --output json"
  echo "The version is still there. With --bypass-governance-retention the administrator could delete it: that is what governance mode allows, and what p7.sh down uses."

  hdr "DR3 3/3: the audit trail (CloudTrail data events, delivered in about 5 minutes)"
  Q='fields eventTime, eventName, errorCode, userIdentity.arn as who, requestParameters.key as key
| filter errorCode like /AccessDenied/
| sort eventTime asc'
  for _ in $(seq 1 40); do
    QID=$(aws logs start-query --log-group-name "$LG" --start-time $(( T0 - 120 )) --end-time "$(date +%s)" --query-string "$Q" --query queryId --output text | tr -d '\r')
    for _ in $(seq 1 30); do [ "$(aws logs get-query-results --query-id "$QID" --query status --output text | tr -d '\r')" = Complete ] && break; sleep 2; done
    N=$(aws logs get-query-results --query-id "$QID" --query 'length(results)' --output text | tr -d '\r')
    [ "${N:-0}" -ge 3 ] && break
    echo "$(date +%T)  ${N:-0} refused calls in CloudTrail so far, waiting..."; sleep 30
  done
  aws logs get-query-results --query-id "$QID" --output json | python -c 'import json,sys
for row in json.load(sys.stdin)["results"]:
    f = {x["field"]: x["value"] for x in row}
    print("  " + "  ".join(f.get(k, "").ljust(w) for k, w in (("eventTime", 24), ("eventName", 22), ("errorCode", 13), ("who", 0))))'
  [ "${N:-0}" -ge 3 ] || die "the refused calls are not in CloudTrail after 20 minutes"
  echo "Trail $(dout trail_name), log group $LG: S3 object-level data events only: the refused lifecycle and lock-configuration calls are bucket-level management events, so they are not in it"
  ok "Refused by IAM for the cluster's role, by Object Lock for the administrator, and recorded"
  ;;

cost)
  hdr "cost: Spot, consolidation, OpenCost, the idle floor, the whole project"; login
  prom_up
  pf opencost opencost 19003:9003 /healthz
  CREATED=$(date -d "$(aws eks describe-cluster --name orbitwatch --query cluster.createdAt --output text | tr -d '\r')" +%s)
  H=$(( ( $(date +%s) - CREATED ) / 3600 )); [ "$H" -gt 24 ] && H=24; [ "$H" -lt 1 ] && H=1
  echo "Window: the last $H h (the cluster's age, at most Prometheus's 24 h retention)"
  cost_report "$H" || die "cost collection failed"
  echo "Saved: $LOGDIR/p7-cost.json (for docs/cost-report.md)"
  ok "Cost numbers collected"
  ;;

rightsize)
  hdr "right-sizing: VPA's recommendations vs the requests in Git"; login
  kubectl get vpa -A -o json > "$LOGDIR/p7-vpa.json" || die "no VPA objects: run bash scripts/p7.sh gitops"
  python - "$LOGDIR/p7-vpa.json" "$LOGDIR/p7-rightsize-proposal.json" <<'PY'
import json, math, re, subprocess, sys
def cpu(v): return float(v[:-1]) if v.endswith("m") else float(v) * 1000            # millicores
def mem(v):
    m = re.fullmatch(r"(\d+(?:\.\d+)?)([KMGT]i?)?", str(v)); n, u = float(m.group(1)), m.group(2) or ""
    return n * {"": 1, "Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "K": 1e3, "M": 1e6, "G": 1e9}[u] / 2**20   # MiB
kinds = {"Rollout": "rollouts.argoproj.io", "Deployment": "deployment", "StatefulSet": "statefulset", "DaemonSet": "daemonset"}
rows = []
for v in json.load(open(sys.argv[1]))["items"]:
    ns, t = v["metadata"]["namespace"], v["spec"]["targetRef"]
    w = json.loads(subprocess.run(["kubectl", "-n", ns, "get", kinds[t["kind"]], t["name"], "-o", "json"], capture_output=True, text=True).stdout or "{}")
    cur = {c["name"]: c.get("resources", {}).get("requests", {}) for c in w.get("spec", {}).get("template", {}).get("spec", {}).get("containers", [])}
    for r in (v.get("status", {}).get("recommendation", {}) or {}).get("containerRecommendations", []):
        rq = cur.get(r["containerName"], {})
        row = {"ns": ns, "workload": t["name"], "container": r["containerName"],
               "cpu_now": cpu(rq["cpu"]) if "cpu" in rq else None, "mem_now": mem(rq["memory"]) if "memory" in rq else None,
               "cpu_target": cpu(r["target"]["cpu"]), "mem_target": mem(r["target"]["memory"]),
               "cpu_upper": cpu(r["upperBound"]["cpu"]), "mem_upper": mem(r["upperBound"]["memory"])}
        # Proposal: the target plus 20% headroom, rounded up (5m, 16Mi). Only where it changes
        # the request by a quarter or more; never below the target
        for k, step in (("cpu", 5), ("mem", 16)):
            new = math.ceil(row[f"{k}_target"] * 1.2 / step) * step
            now = row[f"{k}_now"]
            row[f"{k}_new"] = new if now is None or abs(new - now) >= 0.25 * now else now
        rows.append(row)
print(f"  {'workload':38} {'container':20} {'CPU now':>8} {'VPA':>6} {'new':>6} | {'mem now':>8} {'VPA':>7} {'new':>7}  (CPU m, memory MiB)")
for r in sorted(rows, key=lambda r: (r["ns"], r["workload"], r["container"])):
    fmt = lambda x: "-" if x is None else f"{x:.0f}"
    mark = " *" if (r["cpu_new"] != r["cpu_now"] or r["mem_new"] != r["mem_now"]) else ""
    print(f"  {r['ns'] + '/' + r['workload']:38} {r['container'][:20]:20} {fmt(r['cpu_now']):>8} {fmt(r['cpu_target']):>6} {fmt(r['cpu_new']):>6} | "
          f"{fmt(r['mem_now']):>8} {fmt(r['mem_target']):>7} {fmt(r['mem_new']):>7}{mark}")
for ns in sorted({r["ns"] for r in rows}):
    rs = [r for r in rows if r["ns"] == ns]
    s = lambda k: sum(r[k] or 0 for r in rs)
    print(f"  {ns}: CPU requests {s('cpu_now'):.0f}m -> {s('cpu_new'):.0f}m, memory {s('mem_now'):.0f} -> {s('mem_new'):.0f} MiB (per pod; DaemonSets and replicas multiply)")
json.dump(rows, open(sys.argv[2], "w"), indent=1)
print("* = a proposed change. Limits stay where they are; PDBs and replica counts are untouched")
PY
  hdr "node packing now (before)"
  packing "$LOGDIR/p7-rightsize-before.json" || die "could not read the nodes"
  echo "Saved: $LOGDIR/p7-rightsize-proposal.json and -before.json. Make the changes in Git (a branch, the diff, then main), then: bash scripts/p7.sh rightsize-after"
  ok "Recommendations collected"
  ;;

rightsize-after)
  hdr "node packing after the new requests"; login
  [ -s "$LOGDIR/p7-rightsize-before.json" ] || die "run bash scripts/p7.sh rightsize first"
  echo "Waiting for Karpenter to consolidate (consolidateAfter 1m; a replacement takes a few minutes)..."
  sleep "${SETTLE:-300}"
  packing "$LOGDIR/p7-rightsize-after.json" || die "could not read the nodes"
  python - "$LOGDIR/p7-rightsize-before.json" "$LOGDIR/p7-rightsize-after.json" <<'PY'
import json, sys
a, b = (json.load(open(p)) for p in sys.argv[1:])
print(f"  {'pool':7} {'nodes':>12} {'CPU requested':>22} {'memory requested GiB':>24}")
for pool in sorted(set(a) | set(b)):
    x, y = a.get(pool, {}), b.get(pool, {})
    print(f"  {pool:7} {x.get('nodes', 0):>5} -> {y.get('nodes', 0):<4} {x.get('cpu_requested', 0):>9} -> {y.get('cpu_requested', 0):<9} {x.get('mem_requested_gib', 0):>10} -> {y.get('mem_requested_gib', 0)}")
    print(f"  {'':7} {'':>12} types {', '.join(x.get('types', []))}  ->  {', '.join(y.get('types', []))}")
PY
  # New requests replace MLflow's pod, and its registry (SQLite on an emptyDir) with it
  if [ -n "$(pinned version)" ] && ! bash scripts/p6.sh mlflow-restore > "$LOGDIR/p7-rightsize-mlflow.txt" 2>&1; then
    die "could not rebuild MLflow's registry: see $LOGDIR/p7-rightsize-mlflow.txt"
  fi
  echo "MLflow's registry rebuilt from S3 after its restart (scripts/mlflow-restore.sh)"
  bash scripts/p6.sh steady > /dev/null && echo "Still steady after the change (SLO alerts quiet, every pod ready)" || die "not steady after the change: revert it"
  ok "Before and after saved"
  ;;

dr2)
  hdr "DR2: full cluster loss"; login; need_velero; sync_main
  printf 'Hypothesis: %s\n\n' "The whole platform is destroyed: VPC, EKS, nodes, add-ons, roles, secrets. Only the data stack survives: images, models and the backups with their replica. Terraform and Argo CD rebuild the platform from Git, Velero puts the state back, and the API serves the same model with the same registry. RTO target 30 minutes from an empty region; most of it will be EKS creating the control plane." | fold -s -w 110
  [ -s "$APPROVED_PLAN" ] || die "no approved Plan line: rebuild once with bash scripts/p7.sh rebuild-apply"
  if [ "${DR2_CONFIRM:-}" != destroy-platform ]; then
    echo "This destroys the platform (the data stack stays). Type destroy-platform to go on:"
    read -r answer < /dev/tty || die "no terminal: run it yourself, or set DR2_CONFIRM=destroy-platform"
    [ "$answer" = destroy-platform ] || die "stopped: nothing was destroyed"
  fi
  bash scripts/p6.sh steady > /dev/null || die "not in steady state: run bash scripts/p7.sh steady"
  prom_up
  hdr "DR2 1/6: what has to come back, and a fresh backup"
  snapshot "$LOGDIR/p7-dr2-before.json"; baseline_whole "$LOGDIR/p7-dr2-before.json"
  do_backup "pre-dr2-$(date -u +%Y%m%d-%H%M%S)"
  BK=$BACKUP BK_DONE=$BACKUP_DONE
  for p in "${PF_PIDS[@]}"; do kill "$p" 2>/dev/null; done; PF_PIDS=() UNDO=() # the cluster is about to go

  hdr "DR2 2/6: lose the cluster (terraform destroy of the platform)"
  TD=$(date +%s)
  TEARDOWN_AUTO_APPROVE=yes bash scripts/p5.sh down || die "the teardown did not finish: fix it and run it again (bash scripts/p5.sh down), then rebuild by hand"
  T0=$(date +%s)
  TIMELINE="$LOGDIR/p7-dr2-timeline.txt"; : > "$TIMELINE"
  stamp "platform gone (destroy took $(mmss $(( T0 - TD )))); the clock starts"
  data_init
  c "aws eks describe-cluster --name orbitwatch 2>&1 | grep -o ResourceNotFoundException; aws s3 ls s3://$(dout backup_bucket)/velero/backups/ | tail -3"

  hdr "DR2 3/6: rebuild from Git (Terraform)"
  bash scripts/p6.sh rebuild || die "plan failed"
  GOT=$(grep -E '^Plan:' "$LOGDIR/platform-plan.txt")
  [ "$GOT" = "$(cat "$APPROVED_PLAN")" ] || die "STOP: the plan is not the one approved ($(cat "$APPROVED_PLAN")): $GOT. Review it, then bash scripts/p7.sh rebuild-apply and the restore by hand"
  stamp "plan matches the approved one: $GOT"
  bash scripts/p6.sh rebuild-apply || die "apply failed"; stamp "terraform apply done (EKS, nodes, add-ons)"
  bash scripts/p7.sh connect || die "connect failed"; stamp "kubectl, Karpenter, add-ons, Velero connected"

  hdr "DR2 4/6: policies first, then the state (before Argo CD owns the namespace)"
  c "kubectl apply -f deploy/argocd/policies-app.yaml" || die "could not apply the policies Application"
  wait_app orbitwatch-policies 300 || die "orbitwatch-policies is $APP_STATE"
  for _ in $(seq 1 40); do
    [ "$(kubectl get validatingpolicies.policies.kyverno.io,imagevalidatingpolicies.policies.kyverno.io -o jsonpath='{range .items[*]}{.status.conditionStatus.ready}{"\n"}{end}' | grep -c true)" = 5 ] && break; sleep 3
  done
  stamp "Kyverno policies ready: restored pods are checked like any other"
  for _ in $(seq 1 30); do kubectl -n velero get backup "$BK" > /dev/null 2>&1 && break; sleep 5; done
  c "velero backup get $BK" || die "the new Velero does not see $BK in the bucket"
  stamp "the new cluster's Velero sees $BK in S3"
  RS=$(date +%s)
  printf 'T0=%s TD=%s BK=%s BK_DONE=%s RS=%s\n' "$T0" "$TD" "$BK" "$BK_DONE" "$RS" > "$LOGDIR/p7-dr2-state.env"
  restore "$BK"; stamp "velero restore $RESTORE: $(kubectl -n velero get restore "$RESTORE" -o jsonpath='{.status.phase}'), volumes restored"
  # The restored Ingress names the old cluster's certificate, which went with it: the app's
  # Application puts this platform's values back. Argo CD now owns a namespace that is already restored
  apply_app; fix_stale_gates; stamp "the app's Application applied: the Ingress has this platform's certificate and an ALB"
  dr2_finish
  ;;

dr2-finish)  # the rest of dr2, from a completed restore, on dr2's clock (after a fix by hand)
  hdr "DR2: finish"; login; need_velero
  [ -s "$LOGDIR/p7-dr2-state.env" ] || die "no dr2 in progress"
  # shellcheck disable=SC1091 # written by dr2
  . "$LOGDIR/p7-dr2-state.env"; TIMELINE="$LOGDIR/p7-dr2-timeline.txt"
  dr2_finish
  ;;

ui)
  bash scripts/p6.sh ui || die "ui failed"
  hdr "OpenCost and the cost dashboard"
  : > "$LOGDIR/p7-ui.pids"
  nohup kubectl -n opencost port-forward svc/opencost 9090:9090 > "$LOGDIR/p7-pf-opencost.txt" 2>&1 < /dev/null &
  echo $! >> "$LOGDIR/p7-ui.pids"
  curl -sf --retry 15 --retry-delay 1 --retry-connrefused http://localhost:9090 > /dev/null || die "OpenCost's UI does not answer"
  echo "OpenCost: http://localhost:9090"
  echo "Grafana's cost dashboard: https://$(tf platform output -raw grafana_host)/d/orbitwatch-cost"
  echo "Black out bucket names and S3 paths in screenshots (account ID). Stop with: bash scripts/p7.sh ui-stop"
  ok "UIs up"
  ;;

ui-stop)
  bash scripts/p6.sh ui-stop
  if [ -f "$LOGDIR/p7-ui.pids" ]; then while read -r p; do kill "$p" 2>/dev/null && echo "stopped $p (OpenCost)"; done < "$LOGDIR/p7-ui.pids"; fi
  ;;

down)
  hdr "teardown, part 1: the platform"; login
  for f in "$LOGDIR/p7-ui.pids" "$LOGDIR/p6-ui.pids"; do [ -f "$f" ] && while read -r p; do kill "$p" 2>/dev/null; done < "$f"; done
  bash scripts/p5.sh down || die "the platform teardown did not finish: fix the cause and run bash scripts/p7.sh down again"
  hdr "teardown, part 2: the data stack (backups, replica, images, models, audit trail)"
  data_init
  B=$(dout backup_bucket) R=$(dout replica_bucket) RR=$(dout replica_region)
  if [ -n "$B" ]; then
    # Locked versions can only go with the governance bypass, which the bucket policy leaves to administrators
    for x in "$B us-east-1" "$R $RR"; do
      read -r bucket region <<< "$x"
      echo "Emptying $bucket ($region): every version and delete marker, with --bypass-governance-retention"
      for _ in $(seq 1 100); do
        aws s3api list-object-versions --bucket "$bucket" --region "$region" --max-items 1000 --output json > "$LOGDIR/p7-versions.json" 2>/dev/null || break
        N=$(python - "$LOGDIR/p7-versions.json" "$LOGDIR/p7-delete.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
objs = [{"Key": v["Key"], "VersionId": v["VersionId"]} for v in d.get("Versions", []) + d.get("DeleteMarkers", [])]
json.dump({"Objects": objs, "Quiet": True}, open(sys.argv[2], "w"))
print(len(objs))
PY
)
        [ "${N:-0}" = 0 ] && break
        aws s3api delete-objects --bucket "$bucket" --region "$region" --bypass-governance-retention \
          --delete "file://$(cygpath -m "$LOGDIR/p7-delete.json")" --query 'length(Errors || `[]`)' --output text | sed "s/^/   $N versions, errors: /"
      done
    done
  fi
  c "terraform -chdir=terraform/data destroy -no-color" || die "the data stack destroy did not finish: run bash scripts/p7.sh down again"
  hdr "phase 7 leftovers (every list should be empty)"
  c "aws s3api list-buckets --query \"Buckets[?starts_with(Name,'orbitwatch-') && !starts_with(Name,'orbitwatch-tfstate')].Name\" --output text"
  c "aws ecr describe-repositories --query \"repositories[?starts_with(repositoryName,'orbitwatch')].repositoryName\" --output text"
  c "aws secretsmanager list-secrets --query \"SecretList[?starts_with(Name,'orbitwatch/')].Name\" --output text"
  c "aws cloudtrail describe-trails --query 'trailList[].Name' --output text"
  c "aws logs describe-log-groups --query \"logGroups[?contains(logGroupName,'orbitwatch')].logGroupName\" --output text"
  c "aws iam list-roles --query \"Roles[?starts_with(RoleName,'orbitwatch-') && RoleName!='orbitwatch-github-ci'].RoleName\" --output text"
  for region in us-east-1 "${RR:-us-west-2}"; do
    c "aws kms list-aliases --region $region --query \"Aliases[?starts_with(AliasName,'alias/orbitwatch')].AliasName\" --output text"
    echo "KMS keys of this project in $region and their state (PendingDeletion is expected: 7 days, then gone):"
    for k in $(aws resourcegroupstaggingapi get-resources --region "$region" --resource-type-filters kms:key --tag-filters Key=Project,Values=orbitwatch-eks-platform --query 'ResourceTagMappingList[].ResourceARN' --output text | tr -d '\r'); do
      echo "  ${k##*/} $(aws kms describe-key --region "$region" --key-id "$k" --query KeyMetadata.KeyState --output text | tr -d '\r')"
    done
  done
  ok "Done. Left on purpose: the bootstrap stack (state bucket, CI role) and the Route 53 hosted zone"
  ;;

*) sed -n '2,25p' "$0"; exit 1 ;;
esac
}

main "$@"
