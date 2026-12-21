#!/usr/bin/env bash
# Phase 5 step runner (game day): same structure, masking and logs as p2.sh to p4.sh.
#
# Usage (repo root):  bash scripts/p5.sh <step>
#   rebuild         plan the platform (stops for review)
#   rebuild-apply   apply the saved plan (~20 min)
#   connect         kubeconfig, Karpenter, all add-ons
#   gitops          policies, app and monitoring Applications
#   steady          the baseline every scenario starts from and has to return to
#   gd1             slow release: the fixed alert test of phase 4. Run it last
#   gd2             Spot interruption of one app node (AWS FIS)
#   gd3             loss of one Availability Zone (cordon and drain; GD3_ZONE=us-east-1a picks it)
#   gd4             CelesTrak unreachable for the refresh job
#   gd5             refused deployments and a shell in an app pod
#   exec-test       a shell in an app pod is refused, except for the break-glass group
#   ui / ui-stop    Argo CD and Rollouts port-forwards, Grafana's address
#   down            teardown (type yes at the prompt), then look for leftovers
# The rules, hypotheses and results are in docs/gameday/README.md.
# ALLOW_ALERTS=Name1,Name2 lets a scenario start although these alerts are active.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PHASE=5 STEP=${1:-}
. scripts/lib.sh

NODEPOOL=k8s/karpenter/nodepool.yaml
UNDO=() BG=()

# --- steady state -------------------------------------------------------------------------
# Pending and firing alerts as "Name:state", "none", or nothing if Prometheus doesn't answer
active_alerts() {
  in_cluster "$PROM_URL/api/v1/alerts" 2>/dev/null | python -c 'import json,sys
skip={"Watchdog","InfoInhibitor"}|set(sys.argv[1].split(","))
print(" ".join(sorted({a["labels"]["alertname"]+":"+a["state"] for a in json.load(sys.stdin)["data"]["alerts"]
  if a["labels"]["alertname"] not in skip})) or "none")' "${ALLOW_ALERTS:-}" 2>/dev/null | tr -d '\r'
}

# Deployments and StatefulSets with fewer ready pods than they want, or "none"
short_of_pods() {
  kubectl get deploy,sts -A -o json | python -c 'import json,sys
print(" ".join(i["metadata"]["namespace"]+"/"+i["metadata"]["name"] for i in json.load(sys.stdin)["items"]
  if i["status"].get("readyReplicas",0) < i["spec"].get("replicas",1)) or "none")' | tr -d '\r'
}

app_ready() { kubectl -n orbitwatch get rollout orbitwatch -o jsonpath='ok{.status.readyReplicas}' 2>/dev/null; } # "ok" alone is 0
app_is_whole() { [ "$(app_ready)" = "ok$(ro '{.spec.replicas}')" ] && [ "$(ro '{.status.phase}')" = Healthy ]; }

not_steady() {  # prints what is missing; nothing means steady
  local alerts short nodes
  app_is_whole || echo "the app is $(ro '{.status.phase}') with $(app_ready | sed 's/^ok$/0/; s/^ok//') ready pods"
  alerts=$(active_alerts); [ "$alerts" = none ] || echo "alerts: ${alerts:-Prometheus does not answer}"
  short=$(short_of_pods); [ "$short" = none ] || echo "short of pods: $short"
  nodes=$(kubectl get nodes --no-headers | awk '$2!="Ready"{print $1" "$2}'); [ -z "$nodes" ] || echo "nodes: $nodes"
}
wait_steady() {  # $1 = seconds
  local end=$(( $(date +%s) + $1 )) why
  while :; do
    why=$(not_steady); [ -z "$why" ] && return 0
    [ "$(date +%s)" -ge "$end" ] && { echo "$why"; return 1; }
    sleep 15
  done
}

# --- scenario frame -----------------------------------------------------------------------
# A mark goes on the screen and into the timeline. mark_at takes its own time (epoch)
mark_at() { printf '%s %s\n' "$1" "${*:2}" >> "$MARKS"; printf '%s  +%4ds  %s\n' "$(date -d "@$1" +%T)" "$(( $1 - T0 ))" "${*:2}"; }
mark() { mark_at "$(date +%s)" "$@"; }

# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {  # whatever happens, no fault stays behind
  local i
  trap - EXIT
  for (( i=${#UNDO[@]}-1; i>=0; i-- )); do ( ${UNDO[i]} ) || echo "COULD NOT UNDO: ${UNDO[i]}. Do it by hand now"; done
  stop_sampling
}
stop_sampling() { [ ${#BG[@]} = 0 ] || { kill "${BG[@]}" 2>/dev/null; wait "${BG[@]}" 2>/dev/null; }; BG=(); }

begin() {  # $1 = title  $2 = hypothesis. Checks the steady state and starts measuring
  hdr "$1"; login; sync_main
  printf 'Hypothesis: %s\n\n' "$2" | fold -s -w 110
  wait_steady 900 || die "not in steady state: see docs/gameday/README.md"
  HOST=$(tf platform output -raw app_host) || die "no app host"
  alb_setup || die "no ALB"
  MARKS="$LOGDIR/marks-$STEP.txt" SAMPLES="$LOGDIR/traffic-$STEP.txt" READY="$LOGDIR/ready-$STEP.txt"
  : > "$MARKS"
  trap cleanup EXIT
  python scripts/sample-traffic.py run "https://$HOST" "$SAMPLES" > /dev/null 2>&1 & BG+=($!)
  while :; do echo "$(date +%s) $(app_ready)"; sleep 3; done > "$READY" 2>/dev/null & BG+=($!)
  T0=$(date +%s); echo "Steady state confirmed. Measuring from outside and watching the pods."
}

took() { if [ -n "${1:-}" ]; then echo "$(( $1 - T0 )) s"; else echo "not reached"; fi; }

# Share of the 30-day error budget spent since T0, in percent. It assumes the usual traffic all
# month, so it does not depend on how much history this cluster has
budget_spent() {  # $1 = availability or latency
  local w=$(( $(date +%s) - T0 )) budget=0.005 good
  local total='orbitwatch_http_requests_total{namespace="orbitwatch"}' bad='orbitwatch_http_requests_total{namespace="orbitwatch",status=~"5.."}'
  if [ "$1" = availability ]; then
    prom "round(100 * (sum(increase(${bad}[${w}s])) or vector(0)) / sum(increase(${total}[${w}s])) * $w / 2592000 / $budget, 0.001)"
  else
    budget=0.01 total='orbitwatch_http_request_duration_seconds_count{namespace="orbitwatch",route=~"/satellites.*"}'
    good='orbitwatch_http_request_duration_seconds_bucket{namespace="orbitwatch",route=~"/satellites.*",le="0.3"}'
    prom "round(100 * (1 - sum(increase(${good}[${w}s])) / sum(increase(${total}[${w}s]))) * $w / 2592000 / $budget, 0.001)"
  fi
}

alb_5xx() {  # $1 = CloudWatch metric
  aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB --metric-name "$1" --statistics Sum --period 60 \
    --dimensions "Name=LoadBalancer,Value=${ALB#*loadbalancer/}" --start-time "$(date -u -d "@$T0" +%FT%TZ)" \
    --end-time "$(date -u -d "@$END" +%FT%TZ)" --query 'sum(Datapoints[].Sum)' --output text | tr -d '\r'
}

finish() {  # $1 = detected  $2 = mitigated  $3 = recovered (epoch, or empty if it never happened)
  END=$(date +%s)
  stop_sampling
  hdr "$STEP results"
  echo "Time to detect   (TTD): $(took "$1")"
  echo "Time to mitigate (TTM): $(took "$2")"
  echo "Time to recover  (TTR): $(took "$3")"
  echo "Fewest ready app pods:  $(awk -v a="$T0" -v b="$END" '$1>=a && $1<=b && $2~/^ok/{n=substr($2,3)+0; if(!s++||n<m)m=n} END{print s?m:"no data"}' "$READY") of $(ro '{.spec.replicas}')"
  echo "Budget spent, share of 30 days: availability $(budget_spent availability)%, latency $(budget_spent latency)%"
  python - "$SAMPLES" "$T0" "$END" <<'PY'
import collections, sys
rows = [r.split() for r in open(sys.argv[1], encoding="utf8")]
rows = [r for r in rows if len(r) == 3 and float(sys.argv[2]) <= float(r[0]) <= float(sys.argv[3])]
codes = collections.Counter(r[1] if r[1] != "ERR" else f"{r[2]} (no answer)" for r in rows)
bad = sum(n for code, n in codes.items() if code != "200")
print(f"Requests from outside:  {len(rows)}, not 200: {bad}  {dict(codes)}")
PY
  bash scripts/timeline.sh "$(date -u -d "@$((T0 - 60))" +%FT%TZ)" "$(date -u -d "@$END" +%FT%TZ)" "$STEP" || echo "No timeline: run scripts/timeline.sh by hand within the hour"
  # CloudWatch publishes minutes late, and a missing minute looks like "no errors". Wait for a
  # data point from after the end, and say so if it never comes
  echo; echo "Waiting for CloudWatch to publish the whole period..."
  local after; after=$(( (END / 60 + 1) * 60 ))
  for _ in $(seq 1 60); do
    [[ "$(aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB --metric-name RequestCount --statistics Sum --period 60 \
      --dimensions "Name=LoadBalancer,Value=${ALB#*loadbalancer/}" --start-time "$(date -u -d "@$after" +%FT%TZ)" \
      --end-time "$(date -u -d "@$((after + 600))" +%FT%TZ)" --query 'length(Datapoints)' --output text | tr -d '\r')" =~ ^[1-9] ]] && { after=""; break; }
    sleep 10
  done
  [ -z "$after" ] || echo "INCOMPLETE: CloudWatch is still behind, so the next line may be too low. The requests from outside are the safer number"
  echo "5xx at the load balancer (CloudWatch): its own $(alb_5xx HTTPCode_ELB_5XX_Count), from the app $(alb_5xx HTTPCode_Target_5XX_Count)"
}

# --- pieces of the scenarios ----------------------------------------------------------------
wait_synced() {  # Argo CD finished syncing the current commit, its PostSync job included
  local want end=$(( $(date +%s) + 420 )); want="Succeeded $(git rev-parse HEAD)"
  while [ "$(date +%s)" -lt "$end" ]; do
    [ "$(kubectl -n argocd get application orbitwatch -o jsonpath='{.status.operationState.phase} {.status.operationState.syncResult.revision}')" = "$want" ] && return 0
    sleep 3
  done
  return 1
}

wait_alert() {  # $1 = name  $2 = state  $3 = seconds
  local end=$(( $(date +%s) + $3 ))
  while [ "$(date +%s)" -lt "$end" ]; do [ "$(alert_state "$1")" = "$2" ] && return 0; sleep 5; done
  return 1
}

stop_experiment() {
  [ -n "${EXPERIMENT:-}" ] || return 0
  case "$(aws fis get-experiment --id "$EXPERIMENT" --query experiment.state.status --output text | tr -d '\r')" in
    pending|initiating|running) aws fis stop-experiment --id "$EXPERIMENT" --query experiment.state.status --output text ;;
  esac
}

restore_zone() {
  kubectl uncordon -l "topology.kubernetes.io/zone=$ZONE" || return 1
  revert_fault
  kubectl apply -f $NODEPOOL
}

audit_query() {  # $1 = heading in docs/runbooks/security-audit-queries.md  $2 = since (epoch). Prints the rows
  local q id status
  q=$(awk -v h="## $1" '{sub(/\r$/,"")} $0==h{f=1;next} f&&b&&/^```/{exit} f&&b{print} f&&/^```/{b=1}' docs/runbooks/security-audit-queries.md)
  [ -n "$q" ] || die "no query \"$1\""
  id=$(aws logs start-query --log-group-name /aws/eks/orbitwatch/cluster --start-time "$2" --end-time "$(date +%s)" \
    --query-string "$q" --query queryId --output text | tr -d '\r') || return 1
  for _ in $(seq 1 30); do
    status=$(aws logs get-query-results --query-id "$id" --query status --output text | tr -d '\r')
    [ "$status" = Complete ] && break; sleep 2
  done
  aws logs get-query-results --query-id "$id" --output json | python -c 'import json,sys
for row in json.load(sys.stdin)["results"]:
    print("  " + "  ".join("%s=%s" % (f["field"], f["value"][:200]) for f in row if f["field"] != "@ptr"))'
}
wait_audit() {  # $1 = heading  $2 = since  $3 = seconds. Sets AUDIT
  local end=$(( $(date +%s) + $3 ))
  while [ "$(date +%s)" -lt "$end" ]; do AUDIT=$(audit_query "$1" "$2"); [ -n "$AUDIT" ] && return 0; sleep 10; done
  return 1
}

run() {
case "$STEP" in
rebuild)
  bash scripts/p4.sh rebuild || die "plan failed"
  ok "STOP: review the Plan line (about 140 to add, 0 to change, 0 to destroy), then: bash scripts/p5.sh rebuild-apply"
  ;;

rebuild-apply|connect|gitops|ui|ui-stop)
  bash scripts/p4.sh "$STEP" || die "$STEP failed"
  ;;

steady)
  hdr "the baseline"; login
  HOST=$(tf platform output -raw app_host) || die "no app host"
  c "kubectl get nodes -L topology.kubernetes.io/zone,workload,karpenter.sh/capacity-type"
  c "kubectl -n orbitwatch get pods -o wide"
  c "kubectl -n orbitwatch get rollout,pdb,cronjob"
  c "kubectl -n argocd get applications"
  SCHEDULE=$(kubectl -n orbitwatch get cronjob orbitwatch-tle-refresh -o jsonpath='{.spec.schedule}')
  [ "$SCHEDULE" = "17 */2 * * *" ] || die "the refresh job's schedule is \"$SCHEDULE\""
  c "curl -s https://$HOST/readyz; echo"
  grep -q '"source":"celestrak-cache"' <<< "$(curl -s -m 10 "https://$HOST/readyz")" || die "not serving the live catalog"
  echo; echo "Good requests in the last hour: availability $(prom '1 - orbitwatch:slo_errors:ratio_rate1h{slo="availability"}'), latency $(prom '1 - orbitwatch:slo_errors:ratio_rate1h{slo="latency"}')"
  echo "Hours of history in Prometheus: $(prom 'round((time() - process_start_time_seconds{job="kps-prometheus"}) / 3600, 0.1)')"
  echo "Kyverno scraped: $(prom 'max(up{job="kyverno-svc-metrics"})')"
  echo "Waiting up to 15 minutes for every alert to be inactive..."
  wait_steady 900 || die "not in steady state"
  ok "Steady: 4 pods, every alert inactive, refresh job at 17 minutes past"
  ;;

gd1)
  begin "game day 1: slow release" "a release that is 800 ms slower passes the canary analysis, which only checks errors. OrbitWatchLatencyFastBurn pages within 10 minutes of the canary's start, and the fixed script reverts at once, so the latency budget spent stays far below phase 4's."
  : > "$LOGDIR/alert-test.env"
  bash scripts/p4.sh alert-test || die "the alert test failed (it reverts its own fault)"
  # shellcheck disable=SC1091 # written by p4.sh alert-test: six epochs
  . "$LOGDIR/alert-test.env"
  [ -n "${CLEARED:-}" ] || die "p4.sh alert-test left no times"
  T0=$SYNC # the fault has an effect from here on, not from the push
  mark_at "$SYNC" "slow canary gets its first traffic"
  mark_at "$FIRING" "OrbitWatchLatencyFastBurn firing"; mark_at "$MAILED" "page accepted by SNS"
  mark_at "$REVERT" "revert pushed"; mark_at "$FIXED" "good version has all traffic"; mark_at "$CLEARED" "alert resolved"
  finish "$FIRING" "$FIXED" "$CLEARED"
  ok "GD1 done. The latency SlowBurn ticket can stay active for up to 6 hours: that is its window"
  ;;

gd2)
  begin "game day 2: Spot interruption" "Karpenter reads AWS's 2-minute warning from its queue, drains the node and has a replacement Ready before the node is gone. The disruption budget keeps at least 3 pods ready, and the load balancer returns no 5xx."
  TEMPLATE=$(tf platform output -raw fis_spot_template) || die "no FIS template"
  SPOT=$(kubectl get nodes -l karpenter.sh/nodepool=apps,karpenter.sh/capacity-type=spot --no-headers 2>/dev/null | wc -l)
  [ "$SPOT" -ge 1 ] || die "no Spot node is running the app (on-demand fallback): nothing to interrupt"
  c "kubectl get nodes -l karpenter.sh/nodepool -L topology.kubernetes.io/zone,karpenter.sh/capacity-type,node.kubernetes.io/instance-type"
  c "kubectl -n orbitwatch get pods -l app=orbitwatch -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName"
  BEFORE=$(kubectl get nodes -o name)
  UNDO+=(stop_experiment)
  T0=$(date +%s)
  EXPERIMENT=$(aws fis start-experiment --experiment-template-id "$TEMPLATE" --query experiment.id --output text | tr -d '\r')
  [[ "$EXPERIMENT" == EXP* ]] || die "the experiment did not start"
  mark "FIS experiment started: 2-minute interruption warning for one Spot node"
  NODE="" CORDONED="" NEWREADY="" GONE="" WHOLE=""
  while [ $(( $(date +%s) - T0 )) -lt 600 ]; do # the duration cap
    if [ -z "$NODE" ]; then
      ID=$(aws fis list-experiment-resolved-targets --experiment-id "$EXPERIMENT" --query 'resolvedTargets[0].targetInformation.arn' --output text 2>/dev/null | grep -oE 'i-[0-9a-f]+')
      [ -n "$ID" ] && NODE=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.providerID}{"\n"}{end}' | awk -v id="$ID" 'index($2,id){print $1}')
      [ -n "$NODE" ] && mark "FIS chose $NODE"
    fi
    if [ -n "$NODE" ] && [ -z "$CORDONED" ] && grep -qE 'disrupted|true|20[0-9]{2}-' <<< "$(kubectl get node "$NODE" -o jsonpath='{.spec.taints[*].key} {.spec.unschedulable} {.metadata.deletionTimestamp}' 2>/dev/null)"; then
      CORDONED=$(date +%s); mark "Karpenter took $NODE out of service"
    fi
    if [ -z "$NEWREADY" ]; then
      NEW=$(kubectl get nodes --no-headers | awk '$2=="Ready"{print "node/"$1}' | grep -vxF "$BEFORE" | head -1)
      [ -n "$NEW" ] && { NEWREADY=$(date +%s); mark "replacement ${NEW#node/} is Ready"; }
    fi
    if [ -n "$NODE" ] && [ -z "$GONE" ] && grep -q NotFound <<< "$(kubectl get node "$NODE" 2>&1)"; then GONE=$(date +%s); mark "$NODE is gone"; fi
    if [ -n "$GONE" ] && app_is_whole; then WHOLE=$(date +%s); mark "all pods ready again"; break; fi
    sleep 3
  done
  stop_experiment
  c "aws fis get-experiment --id $EXPERIMENT --query 'experiment.{status:state.status,reason:state.reason}' --output table"
  [ -n "$GONE" ] || die "no node was interrupted within 10 minutes"
  [ -n "$NEWREADY" ] || echo "No replacement node appeared: the pods fitted on the nodes that were left"
  finish "$CORDONED" "${NEWREADY:-$WHOLE}" "$WHOLE"
  if [ -n "$NEWREADY" ]; then echo "Warning to replacement Ready: $((NEWREADY - T0)) s, $((GONE - NEWREADY)) s before the old node was gone"; fi
  ok "GD2 done"
  ;;

gd3)
  ZONE=${GD3_ZONE:-}
  begin "game day 3: loss of one Availability Zone" "the app's pods move to the other two zones and stay within the SLO, and Prometheus, Grafana and Argo CD come back by themselves. Expect a surprise: most add-ons have one replica, and their data is in emptyDir."
  if [ -z "$ZONE" ]; then # the zone with the most app pods
    ZONE=$(kubectl -n orbitwatch get pod -l app=orbitwatch -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' \
      | while read -r n; do kubectl get node "$n" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}'; done | sort | uniq -c | sort -rn | awk 'NR==1{print $2}')
  fi
  [[ "$ZONE" =~ ^us-east-1[a-f]$ ]] || die "could not pick a zone: set GD3_ZONE"
  NODES=$(kubectl get nodes -l "topology.kubernetes.io/zone=$ZONE" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
  [ -n "$NODES" ] || die "no nodes in $ZONE"
  echo "Losing $ZONE. Running there now, without the DaemonSets:"
  for n in $NODES; do
    kubectl get pods -A --field-selector "spec.nodeName=$n" -o json | python -c 'import json,sys
for p in json.load(sys.stdin)["items"]:
    if p["metadata"].get("ownerReferences",[{}])[0].get("kind")!="DaemonSet": print("  ",p["metadata"]["namespace"]+"/"+p["metadata"]["name"])'
  done
  # Karpenter must not answer the drain with new nodes in the lost zone
  sed -i "s|^      requirements:\$|&\n        - { key: topology.kubernetes.io/zone, operator: NotIn, values: [\"$ZONE\"] } # game day 3|" $NODEPOOL
  c "git --no-pager diff -U0 $NODEPOOL | tail -1"
  commit_push $NODEPOOL "Game day 3 on purpose: no app nodes in $ZONE"; BAD=$(git rev-parse HEAD)
  UNDO+=(restore_zone)
  c "kubectl apply -f $NODEPOOL" || die "could not apply the NodePool"
  T0=$(date +%s); mark "$ZONE is lost: cordoning and draining its nodes"
  kubectl cordon -l "topology.kubernetes.io/zone=$ZONE"
  DRAINS=()
  for n in $NODES; do
    kubectl drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout=600s > "$LOGDIR/gd3-drain-$n.log" 2>&1 & DRAINS+=($!)
  done
  DETECTED="" MOVED="" ZERO="" LEFT=""
  while [ $(( $(date +%s) - T0 )) -lt 900 ]; do
    if [ -z "$DETECTED" ]; then
      A=$(active_alerts | tr ' ' '\n' | grep ':firing' | head -1); [ -n "$A" ] && { DETECTED=$(date +%s); mark "first alert: ${A%:firing}"; }
    fi
    LEFT=0; for d in "${DRAINS[@]}"; do kill -0 "$d" 2>/dev/null && LEFT=$((LEFT + 1)); done
    if [ -z "$MOVED" ] && [ "$LEFT" = 0 ] && app_is_whole; then MOVED=$(date +%s); mark "the app has all its pods in the other zones"; fi
    # Abort criterion: no ready pod for a minute
    if [ "$(app_ready)" = ok ]; then ZERO=${ZERO:-$(date +%s)}; else ZERO=""; fi
    if [ -n "$ZERO" ] && [ $(( $(date +%s) - ZERO )) -gt 60 ]; then mark "ABORT: no ready app pod for a minute"; break; fi
    [ -n "$MOVED" ] && [ "$(short_of_pods)" = none ] && { mark "everything else is running again too"; break; }
    sleep 5
  done
  mark "without $ZONE, short of pods: $(short_of_pods)"
  c "kubectl get pods -A --field-selector=status.phase=Pending"
  for n in $NODES; do echo "drain of $n: $(tail -1 "$LOGDIR/gd3-drain-$n.log")"; done
  kill "${DRAINS[@]}" 2>/dev/null
  mark "bringing $ZONE back"; restore_zone || die "restore failed"
  wait_steady 1200 && { RECOVERED=$(date +%s); mark "steady state"; }
  finish "$DETECTED" "$MOVED" "${RECOVERED:-}"
  echo "Hours of history left in Prometheus: $(prom 'round((time() - process_start_time_seconds{job="kps-prometheus"}) / 3600, 0.1)')"
  ok "GD3 done"
  ;;

gd4)
  ALERT=OrbitWatchTleRefreshFailed
  begin "game day 4: CelesTrak unreachable" "the refresh job gives up after about 10 seconds with one log line that says stage=celestrak. $ALERT fires and is e-mailed after 10 minutes. The app keeps serving the cache with no 5xx, and OrbitWatchCatalogStale stays quiet, because the cache is younger than 6 hours."
  confirmed_subscription || die "confirm the SNS subscription e-mail first"
  OLDJOBS=$(kubectl -n orbitwatch get jobs -o name)
  # Only a run on the schedule can fire this alert, so move the schedule: a failed run started
  # by hand is invisible to it. Nothing reaches CelesTrak, so its 2-hour rule is kept
  AT=$(date -u -d '+5 minutes' '+%-M %-H * * *')
  sed -i -e "s|^  schedule: \"17 \*/2 \* \* \*\"|  schedule: \"$AT\"|" -e 's|^  blockCelesTrak: false|  blockCelesTrak: true|' $VALUES
  { grep -qF "schedule: \"$AT\"" $VALUES && grep -q 'blockCelesTrak: true' $VALUES; } || { git checkout -q -- $VALUES; die "could not edit $VALUES"; }
  c "git --no-pager diff -U0 $VALUES | grep '^[+-] '"
  commit_push $VALUES "Game day 4 on purpose: the refresh job can't reach CelesTrak"; BAD=$(git rev-parse HEAD)
  UNDO+=(revert_fault)
  wait_synced || die "Argo CD did not sync"
  c "kubectl -n orbitwatch get networkpolicy gameday-block-celestrak" || die "the block is not in place"
  mark "block in place, next scheduled run at $AT (UTC)"
  JOB=""
  for _ in $(seq 1 120); do
    JOB=$(kubectl -n orbitwatch get jobs -o name | grep -vxF "$OLDJOBS" | grep -E 'orbitwatch-tle-refresh-[0-9]+$' | head -1); [ -n "$JOB" ] && break; sleep 5
  done
  [ -n "$JOB" ] || die "the scheduled run did not start"
  kubectl -n orbitwatch wait --for=condition=Failed "$JOB" --timeout=330s > /dev/null || die "the job did not fail: did the block hold?"
  T0=$(date +%s); mark "scheduled refresh failed"
  c "kubectl -n orbitwatch logs $JOB"
  grep -q '"stage": "celestrak"' <<< "$(kubectl -n orbitwatch logs "$JOB")" || die "the log does not blame CelesTrak"
  SINCE=$(date -u +%FT%TZ)
  wait_alert $ALERT firing 900 || die "$ALERT did not fire"
  DETECTED=$(date +%s); mark "$ALERT firing"
  for _ in $(seq 1 24); do [ -n "$(sns_sent "$SINCE")" ] && { mark "e-mail accepted by SNS"; break; }; sleep 5; done
  STALE=$(alert_state OrbitWatchCatalogStale); echo "OrbitWatchCatalogStale is $STALE"
  c "curl -s https://$HOST/readyz; echo"
  revert_fault; mark "revert pushed"
  # Not wait_synced: Argo CD calls the CronJob unhealthy after a failed run, so the sync can't
  # finish before the run by hand below (found in the first run of this scenario)
  for _ in $(seq 1 84); do
    [ -z "$(kubectl -n orbitwatch get networkpolicy gameday-block-celestrak --ignore-not-found -o name)" ] \
      && [ "$(kubectl -n orbitwatch get cronjob orbitwatch-tle-refresh -o jsonpath='{.spec.schedule}')" = "17 */2 * * *" ] && break
    sleep 5
  done
  [ -z "$(kubectl -n orbitwatch get networkpolicy gameday-block-celestrak --ignore-not-found -o name)" ] || die "the block is still there"
  MITIGATED=$(date +%s); mark "CelesTrak reachable again, schedule back to normal"
  # Contacts CelesTrak only if the cache is older than 1 h 50 min
  MANUAL="tle-manual-$(date +%s)"
  c "kubectl -n orbitwatch create job --from=cronjob/orbitwatch-tle-refresh $MANUAL" || die "could not start the job"
  kubectl -n orbitwatch wait --for=condition=Complete "job/$MANUAL" --timeout=330s > /dev/null || die "the manual run did not succeed: do not repeat it, see the runbook"
  c "kubectl -n orbitwatch logs job/$MANUAL"
  wait_alert $ALERT inactive 300 && { RECOVERED=$(date +%s); mark "$ALERT resolved"; }
  wait_synced && mark "Argo CD finished the sync of the revert"
  finish "$DETECTED" "$MITIGATED" "${RECOVERED:-}"
  c "kubectl -n orbitwatch delete $JOB" # or KubeJobFailed keeps reporting it for 6 hours
  [ "$STALE" = inactive ] || die "OrbitWatchCatalogStale was $STALE"
  ok "GD4 done"
  ;;

gd5)
  ALERT=OrbitWatchPolicyDenied
  begin "game day 5: unauthorised change and shell access" "Kyverno refuses an unsigned image and a :latest image, and $ALERT shows it within 2 minutes. A shell in an app pod is not prevented, but the audit log names who, what, when and from where within 5 minutes."
  REPO_URL=$(tf platform output -raw ecr_repository_url) && D=$(running_digest) && [ -n "$D" ] || die "no running image found"
  GOOD='{ requests: { cpu: 10m, memory: 16Mi }, limits: { memory: 32Mi } }'
  TMP=$(mktemp -d) || die "no temporary directory"
  U=$(push_unsigned "$D" "$TMP" "unsigned-gd5-$(date +%s)") && [ -n "$U" ] || die "could not push the unsigned test image"
  # shellcheck disable=SC2329 # called through UNDO
  drop_unsigned() { aws ecr batch-delete-image --repository-name orbitwatch --image-ids "imageDigest=$U" > /dev/null && echo "(unsigned test image deleted)"; rm -rf "${TMP:?}"; }
  UNDO+=(drop_unsigned)
  T0=$(date +%s) SINCE=$(date -u +%FT%TZ)
  mark "the \"compromised\" operator deploys with kubectl, past the pipeline"
  expect_denied verify-orbitwatch-images gd5-unsigned "$REPO_URL@$U" "$GOOD"
  expect_denied disallow-latest-tag gd5-latest docker.io/curlimages/curl:latest "$GOOD"
  mark "both refused by Kyverno"
  DETECTED="" RECOVERED=""
  wait_alert $ALERT firing 300 && { DETECTED=$(date +%s); mark "$ALERT firing"; }
  [ -n "$DETECTED" ] || echo "FINDING: $ALERT did not fire within 5 minutes"
  for _ in $(seq 1 24); do [ -n "$(sns_sent "$SINCE")" ] && { mark "e-mail accepted by SNS"; break; }; sleep 5; done

  POD=$(kubectl -n orbitwatch get pod -l app=orbitwatch -o jsonpath='{.items[0].metadata.name}')
  TEXEC=$(date +%s); mark "shell in $POD, reading the admin key file"
  # Counts the bytes, so it proves the key can be read without showing it
  printf '\n\033[1;36m$ kubectl -n orbitwatch exec %s -c api -- sh -c "wc -c < /var/run/secrets/orbitwatch/admin-key"\033[0m\n' "$POD"
  OUT=$(kubectl -n orbitwatch exec "$POD" -c api -- sh -c 'wc -c < /var/run/secrets/orbitwatch/admin-key' 2>&1); RC=$?
  if [ $RC = 0 ]; then mark "FINDING: the exec worked and could read the key file (${OUT//[^0-9]/} bytes)"
  else printf '%s\n' "$OUT" | head -3; mark "the exec was refused"; fi

  echo; echo "Who did it? CloudWatch Logs Insights over the audit log (docs/runbooks/security-audit-queries.md)"
  if wait_audit "Shell access" "$TEXEC" 600; then mark "audit log answers: exec found $(( $(date +%s) - TEXEC )) s after it happened"; echo "$AUDIT"
  else echo "FINDING: the exec is not in the audit log after 10 minutes"; fi
  if wait_audit "Refused pods" "$T0" 300; then echo "$AUDIT"; else echo "FINDING: the refused pods are not in the audit log"; fi

  hdr "response: docs/runbooks/OrbitWatchSecurityEvent.md"
  bash scripts/p3.sh secret-rotate || die "the key was not rotated: do it by hand now"
  mark "admin key rotated, the old one is refused by every pod"
  c "kubectl -n orbitwatch delete pod $POD"
  for _ in $(seq 1 60); do kubectl -n orbitwatch get pod "$POD" > /dev/null 2>&1 || { app_is_whole && break; }; sleep 3; done
  MITIGATED=$(date +%s); mark "the pod is replaced"
  wait_alert $ALERT inactive 900 && { RECOVERED=$(date +%s); mark "$ALERT resolved"; }
  finish "$DETECTED" "$MITIGATED" "$RECOVERED"
  ok "GD5 done"
  ;;

exec-test)
  hdr "who gets a shell in an app pod"; login
  POD=$(kubectl -n orbitwatch get pod -l app=orbitwatch -o jsonpath='{.items[0].metadata.name}')
  KEY="sh -c 'wc -c < /var/run/secrets/orbitwatch/admin-key'"
  c "kubectl -n orbitwatch exec $POD -c api -- $KEY" && die "the shell was allowed"
  grep -q 'restrict-pod-exec' <<< "$(kubectl -n orbitwatch exec "$POD" -c api -- true 2>&1)" || die "refused, but not by the policy"
  # A harmless command: it proves the emergency way works
  c "kubectl -n orbitwatch exec $POD -c api --as=break-glass-test --as-group=system:masters --as-group=orbitwatch-break-glass -- echo break-glass works" || die "the break-glass group is locked out"
  c "kubectl -n orbitwatch exec deploy/loadgen -- echo the load generator still works" || die "the load generator's pod is closed, so the scripts can't measure"
  ok "A cluster admin is refused; the break-glass group is not"
  ;;

down)
  hdr "no experiment may be running"; login
  for EXPERIMENT in $(aws fis list-experiments --query "experiments[?state.status=='pending' || state.status=='initiating' || state.status=='running'].id" --output text | tr -d '\r'); do
    stop_experiment
  done
  bash scripts/p4.sh down || die "teardown did not finish"
  hdr "phase 5 leftovers (every list should be empty)"
  c "aws fis list-experiment-templates --query \"experimentTemplates[?tags.Project=='orbitwatch-eks-platform'].id\" --output text"
  c "aws fis list-experiments --query \"experiments[?state.status=='pending' || state.status=='initiating' || state.status=='running'].id\" --output text"
  c "aws iam list-roles --query \"Roles[?starts_with(RoleName,'orbitwatch-fis')].RoleName\" --output text"
  c "aws ec2 describe-network-interfaces --filters Name=tag:cluster.k8s.amazonaws.com/name,Values=orbitwatch --query 'NetworkInterfaces[].[NetworkInterfaceId,Status]' --output text"
  c "aws logs describe-log-groups --query \"logGroups[?contains(logGroupName,'orbitwatch')].logGroupName\" --output text"
  c "git grep -nE 'blockCelesTrak: true|FAULT_LATENCY_MS: \"[1-9]|# game day 3' -- deploy k8s || echo 'no fault left in Git'"
  ok "Done"
  ;;

*) sed -n '2,19p' "$0"; exit 1 ;;
esac
}

main "$@"
