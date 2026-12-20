#!/usr/bin/env bash
# Phase 4 step runner: same structure, masking and logs as p2.sh and p3.sh.
#
# Usage (repo root):  bash scripts/p4.sh <step>
#   rebuild         plan the platform with the monitoring stack (stops for review)
#   rebuild-apply   apply the saved plan (~20 min)
#   connect         kubeconfig, Karpenter, all add-ons, Alertmanager's AWS access
#   gitops          policies, app and monitoring Applications; Grafana starts
#   catalog         one cached download feeds every pod; no pod contacts CelesTrak
#   observe         scrape targets, rules, alerts, logs, Grafana login and who may reach it
#   alert-test      slow release through Git: pending, firing, e-mail, revert, resolved
#   ui / ui-stop    Argo CD (8081) and Rollouts (3100) port-forwards, Grafana's address
#   down            teardown (type yes at the prompt), then look for leftovers
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PHASE=4 STEP=${1:-}
. scripts/lib.sh

ALERT=OrbitWatchLatencyFastBurn

# A LogQL metric query: prints its first value, or 0
loki_count() {
  in_cluster -G --data-urlencode "query=$1" "$LOKI_URL/loki/api/v1/query" \
    | python -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else 0)' | tr -d '\r'
}

alert_state() {  # $1 = alert name. Prints pending, firing or inactive; nothing if Prometheus didn't answer
  in_cluster "$PROM_URL/api/v1/alerts" | python -c 'import json,sys
s=[a["state"] for a in json.load(sys.stdin)["data"]["alerts"] if a["labels"]["alertname"]==sys.argv[1]]
print("firing" if "firing" in s else s[0] if s else "inactive")' "$1" 2>/dev/null | tr -d '\r'
}

# Alertmanager's log line for a delivered e-mail about $ALERT. $1 = since (RFC 3339). The line
# doesn't say if it was about firing or resolved, so ask only for the time that matters
sns_sent() {
  kubectl -n monitoring logs alertmanager-kps-alertmanager-0 -c alertmanager --since-time="$1" 2>/dev/null \
    | grep 'Notify success' | grep -F "alerts=\"$ALERT: " | head -1
}

confirmed_subscription() {
  local topic arn
  topic=$(tf platform output -raw alerts_topic) || return 1
  arn=$(aws sns list-topics --query "Topics[?ends_with(TopicArn, ':$topic')].TopicArn | [0]" --output text | tr -d '\r')
  grep -q 'arn:aws:sns' <<< "$(aws sns list-subscriptions-by-topic --topic-arn "$arn" --query 'Subscriptions[].SubscriptionArn' --output text)"
}

# Put Git back to normal. Safe to call twice
revert_fault() {
  [ -n "${BAD:-}" ] || return 0
  sync_main
  git revert --no-edit "$BAD" > /dev/null || die "revert failed: FAULT_LATENCY_MS is still set on main"
  [ -n "${COMMIT_TRAILER:-}" ] && git commit -q --amend -m "$(git log -1 --format=%B)" -m "$COMMIT_TRAILER"
  git push -q origin HEAD:main || die "push of the revert failed: FAULT_LATENCY_MS is still set on main"
  BAD=""
}

stamp() { printf '%s  +%4ds  %s\n' "$(date +%T)" "$(( $(date +%s) - T0 ))" "$1"; }

# HTTP status only. Not -o /dev/null: Windows curl can't open it with path conversion off
status_of() { curl -s -m 15 -w '%{http_code}' "$@" | tail -c 3; }

run() {
case "$STEP" in
rebuild)
  bash scripts/p3.sh rebuild || die "plan failed"
  ok "Review the Plan line, then: bash scripts/p4.sh rebuild-apply"
  ;;

rebuild-apply)
  bash scripts/p3.sh rebuild-apply || die "apply failed"
  ;;

connect)
  bash scripts/p3.sh connect || die "connect failed"
  hdr "monitoring stack"
  if ! has_creds monitoring alertmanager; then
    echo "Alertmanager started without AWS credentials: restarting it"
    kubectl -n monitoring delete pod alertmanager-kps-alertmanager-0 > /dev/null
    kubectl -n monitoring rollout status sts/alertmanager-kps-alertmanager --timeout=180s > /dev/null
    has_creds monitoring alertmanager || die "Alertmanager has no Pod Identity credentials"
  fi
  echo "monitoring/alertmanager: Ready, may publish to one SNS topic through Pod Identity"
  c "kubectl -n monitoring get pods"
  c "kubectl get pvc,pv -A" # expected: none
  c "kubectl get pods -A --field-selector=status.phase=Pending"
  ok "The monitoring stack is Running (Grafana follows in the gitops step)"
  ;;

gitops)
  bash scripts/p3.sh gitops || die "gitops failed"
  hdr "dashboards, SLOs and alerts from Git"; login
  apply_monitoring
  wait_app orbitwatch-monitoring 420 || die "orbitwatch-monitoring is $APP_STATE"
  kubectl -n monitoring rollout status deploy/grafana --timeout=300s || die "Grafana did not start"
  c "kubectl -n argocd get applications"
  c "kubectl -n monitoring get servicemonitor/orbitwatch prometheusrule/orbitwatch-slo prometheusrule/orbitwatch-service externalsecret/grafana-admin ingress/grafana"
  c "kubectl -n monitoring get configmap -l grafana_dashboard=1 -o name | grep orbitwatch"
  ok "App and monitoring are Synced and Healthy; Grafana is up"
  ;;

catalog)
  hdr "one download for the whole cluster"; login
  HOST=$(tf platform output -raw app_host) || die "no app host"
  c "kubectl -n orbitwatch get cronjob,job -l app=orbitwatch-tle-refresh"
  kubectl -n orbitwatch get configmap orbitwatch-tle -o json | python -c 'import json,sys,time
t=(json.load(sys.stdin).get("data") or {}).get("stations.tle","")
at=[l.split()[-1] for l in t.splitlines() if l.startswith("# refreshed_at")]
if not at: sys.exit("the cache is empty")
n=sum(l.startswith("1 ") for l in t.splitlines())
print(f"\nConfigMap orbitwatch-tle: {len(t)} bytes, {n} satellites, refreshed {int(time.time()-int(at[0]))} s ago")' || die "no cached data: see the refresh job's log"
  JOB="tle-manual-$(date +%s)"
  c "kubectl -n orbitwatch create job --from=cronjob/orbitwatch-tle-refresh $JOB" || die "could not start the job"
  kubectl -n orbitwatch wait --for=condition=Complete "job/$JOB" --timeout=180s > /dev/null || die "the job did not succeed"
  c "kubectl -n orbitwatch logs job/$JOB"
  # A pod sees a changed ConfigMap after up to ~2 minutes
  for _ in $(seq 1 40); do
    [ "$(prom 'count(orbitwatch_catalog_source{source="celestrak-cache"} == 1)')" = "$(prom 'count(up{job="orbitwatch"} == 1)')" ] && break; sleep 5
  done
  c "curl -s https://$HOST/readyz; echo"
  curl -s -m 10 "https://$HOST/readyz" | python -c 'import json,sys; r=json.load(sys.stdin); sys.exit(not(r["source"]=="celestrak-cache" and r["satellites"]>=11))' || die "not serving the live catalog"
  echo "pods serving celestrak-cache: $(prom 'count(orbitwatch_catalog_source{source="celestrak-cache"} == 1)') of $(prom 'count(up{job="orbitwatch"} == 1)')"
  c "curl -s https://$HOST/satellites/25544/position; echo"
  LINES=$(loki_count 'sum(count_over_time({namespace="orbitwatch",app="orbitwatch"}[24h]))')
  DIRECT=$(loki_count 'sum(count_over_time({namespace="orbitwatch",app="orbitwatch"} |~ "(?i)celestrak[.]org" [24h]))')
  echo; echo "From the logs in Loki, last 24 h:"
  echo "  lines from the API pods:                        $LINES"
  echo "  of those, mentioning celestrak.org:             $DIRECT"
  echo "  downloads by the refresh job:                   $(loki_count 'sum(count_over_time({namespace="orbitwatch",app="orbitwatch-tle-refresh"} | json | result=~"refreshed|not-modified" [24h]))')"
  echo "  runs that found a fresh cache and did nothing:  $(loki_count 'sum(count_over_time({namespace="orbitwatch",app="orbitwatch-tle-refresh"} | json | result="fresh" [24h]))')"
  [ "${LINES:-0}" -gt 0 ] || die "Loki has no logs from the API, so the count proves nothing"
  [ "$DIRECT" = 0 ] || die "an API pod contacted CelesTrak"
  ok "Every pod serves the cached live catalog, and none of them contacts CelesTrak"
  ;;

observe)
  hdr "metrics, logs, rules, alerts and Grafana"; login
  GRAFANA=$(tf platform output -raw grafana_host) && HOST=$(tf platform output -raw app_host) || die "missing Terraform outputs"
  echo; echo "Scrape targets up: $(prom 'sum(up)') of $(prom 'count(up)')"
  echo; echo 'up{job=~".*orbitwatch.*"}'
  in_cluster -G --data-urlencode 'query=up{job=~".*orbitwatch.*"}' "$PROM_URL/api/v1/query" | python -c 'import json,sys
for r in json.load(sys.stdin)["data"]["result"]: print("  ", r["metric"]["job"], r["metric"]["pod"], r["value"][1])'
  [ "$(prom 'min(up{job="orbitwatch"})')" = 1 ] || die "an app pod is not scraped"
  N=$(loki_count 'sum(count_over_time({namespace="orbitwatch",app="orbitwatch"}[5m]))')
  echo; echo "App log lines in Loki, last 5 min: $N"; [ "${N:-0}" -gt 0 ] || die "no app logs in Loki"
  in_cluster "$PROM_URL/api/v1/rules" | python -c 'import json,sys
bad=n=0
for g in json.load(sys.stdin)["data"]["groups"]:
    if not g["name"].startswith("orbitwatch"): continue
    rec=[r for r in g["rules"] if r["type"]=="recording"]; al=[r for r in g["rules"] if r["type"]=="alerting"]
    print("\n%s: %d recording rules, %d alerts" % (g["name"],len(rec),len(al)))
    for r in al: print("  %-36s %s" % (r["name"],r["state"])); bad+=r["state"]!="inactive"
    bad+=sum(r["health"]!="ok" for r in g["rules"]); n+=len(g["rules"])
sys.exit(bad>0 or n==0)' || die "a rule is missing or unhealthy, or an OrbitWatch alert is active"
  echo; echo "Good requests in the last hour: availability $(prom '1 - orbitwatch:slo_errors:ratio_rate1h{slo="availability"}'), latency $(prom '1 - orbitwatch:slo_errors:ratio_rate1h{slo="latency"}')"
  echo; echo "Everything in Alertmanager now (Watchdog always fires, on purpose):"
  in_cluster "$AM_URL/api/v2/alerts" | python -c 'import json,sys
for a in json.load(sys.stdin): print("  ",a["labels"]["alertname"],a["labels"].get("severity"),a["labels"].get("namespace",""),"->",",".join(r["name"] for r in a["receivers"]))'
  printf '\n\033[1;36m$ curl https://%s/api/...   (user and password from the Kubernetes Secret, passed on stdin)\033[0m\n' "$GRAFANA"
  for _ in $(seq 1 60); do [ "$(status_of "https://$GRAFANA/api/health")" = 200 ] && break; sleep 5; done
  A=$(status_of "https://$GRAFANA/api/user")
  B=$(printf 'user = "admin:%s"\n' "$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)" | status_of -K - "https://$GRAFANA/api/user")
  D=$(in_cluster -o /dev/null -w '%{http_code}' "https://$GRAFANA/api/health")
  H=$(in_cluster -o /dev/null -w '%{http_code}' "https://$HOST/readyz")
  echo "without a login:                        $A"
  echo "signed in as admin:                     $B"
  echo "from another IP address (the cluster):  $D"
  echo "the app, from that same address:        $H"
  [ "$A/$B/$D/$H" = 401/200/404/200 ] || die "expected 401, 200, 404 and 200"
  if confirmed_subscription; then echo "SNS e-mail subscription: confirmed"
  else echo "SNS e-mail subscription: NOT confirmed yet. Click the link in the AWS e-mail before alert-test"; fi
  ok "Metrics, logs, rules and Grafana work, and no OrbitWatch alert is active"
  ;;

alert-test)
  hdr "a slow release: alert, e-mail, rollback, resolved"; login; sync_main
  confirmed_subscription || die "confirm the SNS subscription e-mail first (\"AWS Notification - Subscription Confirmation\")"
  [ "$(alert_state $ALERT)" = inactive ] || die "$ALERT is already active, or Prometheus doesn't answer"
  OLD=$(ro '{.status.stableRS}'); [ -n "$OLD" ] || die "run gitops first"
  [ "$(ro '{.status.phase}')" = Healthy ] || die "a release is in progress"
  sed -i 's/^  FAULT_LATENCY_MS: "0"$/  FAULT_LATENCY_MS: "800"/' $VALUES
  c "git --no-pager diff -U0 $VALUES | tail -2"
  T0=$(date +%s) SINCE=$(date -u +%FT%TZ)
  commit_push $VALUES "Slow release on purpose: FAULT_LATENCY_MS 800"; BAD=$(git rev-parse HEAD)
  trap revert_fault EXIT # whatever happens, the fault does not stay on main
  echo "The canary analysis only checks errors, so this release will pass it. The latency SLO must catch it."; echo
  SYNC="" SLOW="" PENDING="" FIRING="" MAILED=""
  while [ $(( $(date +%s) - T0 )) -lt 2700 ]; do
    IFS='|' read -r P CUR STABLE < <(ro '{.status.phase}|{.status.currentPodHash}|{.status.stableRS}{"\n"}')
    if [ -z "$SYNC" ] && [ -n "$CUR" ] && [ "$CUR" != "$OLD" ]; then SYNC=$(date +%s); stamp "Argo CD synced: canary started"; fi
    if [ -n "$SYNC" ] && [ -z "$SLOW" ] && [ "$P" = Healthy ] && [ "$STABLE" = "$CUR" ]; then SLOW=$(date +%s); stamp "the slow release has 100% of the traffic"; fi
    S=$(alert_state $ALERT)
    if [ -z "$PENDING" ] && [[ "$S" =~ ^(pending|firing)$ ]]; then
      PENDING=$(date +%s); stamp "$ALERT pending, 1 h burn rate $(prom 'round(orbitwatch:slo_errors:ratio_rate1h{slo="latency"} / on (slo) orbitwatch:slo_budget:ratio, 0.1)')x"
    fi
    if [ -z "$FIRING" ] && [ "$S" = firing ]; then FIRING=$(date +%s); stamp "$ALERT FIRING"; fi
    if [ -n "$FIRING" ] && [ -n "$(sns_sent "$SINCE")" ]; then MAILED=$(date +%s); stamp "Alertmanager published the alert to SNS"; break; fi
    [ -n "$FIRING" ] && [ $(( $(date +%s) - FIRING )) -gt 300 ] && break # don't leave the fault on
    sleep 5
  done
  [ -n "$MAILED" ] || die "no alert was sent: see the Alertmanager log"
  sns_sent "$SINCE" | cut -c1-400
  echo; echo "On call: the runbook says roll back through Git, then skip the canary steps"
  TR=$(date +%s) BADHASH=$(ro '{.status.currentPodHash}')
  revert_fault; stamp "revert pushed"
  for _ in $(seq 1 100); do [ "$(ro '{.status.currentPodHash}')" != "$BADHASH" ] && break; sleep 3; done
  c "kubectl argo rollouts promote orbitwatch -n orbitwatch --full"
  FIXED="" CLEARED="" RSINCE="" RMAIL=""
  while [ $(( $(date +%s) - TR )) -lt 2400 ]; do
    IFS='|' read -r P CUR STABLE < <(ro '{.status.phase}|{.status.currentPodHash}|{.status.stableRS}{"\n"}')
    if [ -z "$FIXED" ] && [ "$P" = Healthy ] && [ "$STABLE" = "$CUR" ] && [ "$STABLE" != "$BADHASH" ]; then FIXED=$(date +%s); stamp "the good version has 100% of the traffic"; fi
    if [ -z "$CLEARED" ] && [ "$(alert_state $ALERT)" = inactive ]; then CLEARED=$(date +%s) RSINCE=$(date -u -d "-15 seconds" +%FT%TZ); stamp "$ALERT resolved"; fi
    if [ -n "$FIXED" ] && [ -n "$CLEARED" ] && [ -n "$(sns_sent "$RSINCE")" ]; then RMAIL=$(date +%s); stamp "Alertmanager published the resolved notice to SNS"; break; fi
    sleep 5
  done
  [ -n "$RMAIL" ] || die "the alert did not resolve within 40 minutes"
  echo
  echo "Time to detect:   $((FIRING - SYNC)) s from the start of the slow canary to firing ($((FIRING - T0)) s from the push), $((MAILED - FIRING)) s more to SNS"
  echo "Time to resolve:  $((FIXED - TR)) s from the revert to all traffic on the good version, $((CLEARED - TR)) s to alert resolved, $((RMAIL - TR)) s to the notice"
  echo "Whole incident:   $((RMAIL - SYNC)) s from the start of the slow canary to the resolved notice"
  echo "OrbitWatch alerts still active (longer windows take longer to clear):"
  in_cluster "$AM_URL/api/v2/alerts" | python -c 'import json,sys
for a in json.load(sys.stdin):
    if a["labels"].get("service")=="orbitwatch": print("  ",a["labels"]["alertname"],a["status"]["state"])'
  ok "Detected, e-mailed, rolled back and resolved. Check your inbox for both e-mails"
  ;;

ui|ui-stop)
  bash scripts/p3.sh "$STEP" || die "$STEP failed"
  if [ "$STEP" = ui ]; then
    G=$(tf platform output -raw grafana_host)
    echo "Grafana (only from your IP address), user admin:"
    echo "  https://$G/d/orbitwatch-service"
    echo "  https://$G/d/orbitwatch-slo"
    echo "  https://$G/alerting/list"
    echo 'Copy its password without showing it:'
    echo "  kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d | clip.exe"
  fi
  ;;

down)
  bash scripts/p3.sh down || die "teardown did not finish"
  hdr "phase 4 leftovers (every list should be empty)"
  DOMAIN=$(sed -nE 's/^domain_name *= *"([^"]+)".*/\1/p' terraform/platform/terraform.tfvars)
  ZONE=$(aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN" --query "HostedZones[?Name=='$DOMAIN.'].Id | [0]" --output text | tr -d '\r')
  c "aws ec2 describe-volumes --filters Name=tag-key,Values=kubernetes.io/created-for/pvc/name,kubernetes.io/cluster/orbitwatch,eks:cluster-name --query 'Volumes[].[VolumeId,State]' --output text"
  c "aws route53 list-resource-record-sets --hosted-zone-id $ZONE --query \"ResourceRecordSets[?contains(Name,'grafana.$DOMAIN')].[Name,Type]\" --output text"
  c "aws sns list-topics --query \"Topics[?contains(TopicArn,':orbitwatch-')].TopicArn\" --output text"
  ok "Done"
  ;;

*) sed -n '2,15p' "$0"; exit 1 ;;
esac
}

main "$@"
