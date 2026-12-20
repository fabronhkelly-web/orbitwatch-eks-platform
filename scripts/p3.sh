#!/usr/bin/env bash
# Phase 3 step runner: same structure, masking and logs as p2.sh.
#
# Usage (repo root):  bash scripts/p3.sh <step>
#   rebuild         plan the platform with the edge, secrets and policy add-ons (stops for review)
#   rebuild-apply   apply the saved plan (~20 min)
#   connect         kubeconfig, Karpenter, all add-on pods, their Pod Identity credentials
#   gitops          policies first, then the app (builds the first image if needed)
#   https           ALB, DNS record, redirect, certificate, TLS version
#   canary-alb      a good release: ALB weights 20/50/100 and the traffic users really got
#   rollback-alb    a bad release: automatic rollback, and the errors users saw
#   secret-rotate   rotate the admin key in AWS; the running pods pick it up
#   policy-test     unsigned, foreign, :latest and limitless pods are refused
#   netpol-test     another namespace is blocked; the load generator and Prometheus are not
#   ui / ui-stop    Argo CD (8081) and Rollouts (3100) port-forwards
#   down            teardown (type yes at the prompt), then look for leftovers
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PHASE=3 STEP=${1:-}
. scripts/lib.sh

CURL_IMAGE=$(sed -nE 's/^  image: (.*curl.*)$/\1/p' $VALUES)

app_host() { tf platform output -raw app_host; }

# HTTP status of POST /admin/refresh. The key goes through stdin, so it never shows up in a
# process list, a log or an audit event
admin_status() {
  printf 'header = "X-API-Key: %s"\n' "$1" | curl -s -m 20 -K - -X POST -w '\n%{http_code}' "https://$HOST/admin/refresh" | tail -1
}
admin_streak() {  # $1 = key  $2 = wanted status  $3 = how many in a row (the ALB picks a pod each time)
  local i
  for i in $(seq 1 "$3"); do [ "$(admin_status "$1")" = "$2" ] || return 1; done
}
fingerprint() { printf '%s characters, SHA-256 starts %s' "${#1}" "$(printf %s "$1" | sha256sum | cut -c1-8)"; }
read_key() { aws secretsmanager get-secret-value --secret-id orbitwatch/admin-key --query SecretString --output text | tr -d '\r\n'; }
app_pods() { kubectl -n orbitwatch get pod -l app=orbitwatch --sort-by=.metadata.name -o custom-columns='POD:.metadata.name,STARTED:.status.startTime,RESTARTS:.status.containerStatuses[0].restartCount'; }

# True if every pod of ServiceAccount $2 in namespace $1 got Pod Identity credentials
has_creds() {
  kubectl -n "$1" get pod -o json | python -c 'import json, sys
pods = [p for p in json.load(sys.stdin)["items"] if p["spec"].get("serviceAccountName") == sys.argv[1]
        and "deletionTimestamp" not in p["metadata"]]
sys.exit(not pods or any("AWS_CONTAINER_CREDENTIALS_FULL_URI" not in json.dumps(p["spec"]) for p in pods))' "$2"
}

# Run a p2.sh release step while sampling the public URL. $1 = p2 step  $2 = release to count
sampled_release() {
  local samples="$LOGDIR/traffic-$1.txt" pid rc
  HOST=$(app_host) || die "no app host"
  python scripts/sample-traffic.py run "https://$HOST" "$samples" & pid=$!
  bash scripts/p2.sh "$1"; rc=$?
  # Keep sampling while the old pods drain: that is part of the release too
  for _ in $(seq 1 60); do
    [ "$(kubectl -n orbitwatch get pod -l app=orbitwatch --no-headers | wc -l)" = "$(ro '{.spec.replicas}')" ] && break; sleep 2
  done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ "$rc" = 0 ] || die "p2.sh $1 failed"
  printf '\n\033[1;36m$ python scripts/sample-traffic.py report   (requests from outside, through https://%s)\033[0m\n' "$HOST"
  python scripts/sample-traffic.py report "$samples" "$WEIGHTS" "$2" || die "no traffic report"
}

# Try to create a pod that meets Pod Security "restricted", so only Kyverno can object.
# $1 = name  $2 = image  $3 = resources (YAML flow)  $4 = extra kubectl argument
try_pod() {
  printf '\n\033[1;36m$ kubectl create -f - %s  # pod "%s", image %s, resources %s\033[0m\n' "${4:-}" "$1" "$2" "$3"
  kubectl create ${4:+"$4"} -f - <<Y 2>&1
apiVersion: v1
kind: Pod
metadata: { name: $1, namespace: orbitwatch }
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: { runAsNonRoot: true, runAsUser: 10001, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: c
      image: "$2"
      command: ["sleep", "60"]
      resources: $3
      securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: ["ALL"] } }
Y
}
expect_denied() {  # $1 = the policy that must be named; rest as try_pod
  local out; out=$(try_pod "${@:2}"); printf '%s\n' "$out"
  if ! grep -q 'denied the request' <<< "$out" || ! grep -q "$1" <<< "$out"; then
    kubectl -n orbitwatch delete pod "$2" --ignore-not-found --wait=false > /dev/null
    die "$2 was not refused by $1"
  fi
}

run() {
case "$STEP" in
rebuild)
  bash scripts/p2.sh rebuild || die "plan failed"
  ok "Review the Plan line, then: bash scripts/p3.sh rebuild-apply"
  ;;

rebuild-apply)
  bash scripts/p2.sh rebuild-apply || die "apply failed"
  ;;

connect)
  bash scripts/p2.sh connect || die "connect failed"
  hdr "edge, secrets and policy add-ons"
  # ServiceAccounts with an AWS role. EKS adds the credentials when a pod is created, so a pod
  # that started before its association existed has none: restart it
  for x in kube-system/aws-load-balancer-controller external-dns/external-dns external-secrets/external-secrets \
           kyverno/kyverno-admission-controller kyverno/kyverno-reports-controller argo-rollouts/argo-rollouts; do
    ns=${x%/*} d=${x#*/}
    kubectl -n "$ns" rollout status "deploy/$d" --timeout=180s > /dev/null || die "$x is not ready"
    if ! has_creds "$ns" "$d"; then
      echo "$x started without AWS credentials: restarting it"
      kubectl -n "$ns" rollout restart "deploy/$d" > /dev/null
      kubectl -n "$ns" rollout status "deploy/$d" --timeout=180s > /dev/null
      has_creds "$ns" "$d" || die "$x has no Pod Identity credentials"
    fi
    echo "$x: Ready, AWS access through Pod Identity"
  done
  c "kubectl get pods -A | grep -E 'NAME|aws-load-balancer|external-dns|external-secrets|kyverno'"
  c "helm list -A | awk '{print \$1, \$2, \$(NF-1), \$NF}' | column -t"
  c "kubectl get pods -A --field-selector=status.phase=Pending"
  ok "All add-ons are Running"
  ;;

gitops)
  hdr "policies first, then the app"; login
  c "kubectl apply -f deploy/argocd/policies-app.yaml" || die "could not apply the policies Application"
  wait_app orbitwatch-policies 180 || die "orbitwatch-policies is $APP_STATE"
  POLICIES=validatingpolicies.policies.kyverno.io,imagevalidatingpolicies.policies.kyverno.io
  n=0
  for _ in $(seq 1 40); do
    n=$(kubectl get $POLICIES -o jsonpath='{range .items[*]}{.status.conditionStatus.ready}{"\n"}{end}' | grep -c true)
    [ "$n" = 4 ] && break; sleep 3
  done
  c "kubectl get $POLICIES"
  [ "$n" = 4 ] || die "only $n of 4 policies are ready"
  bash scripts/p2.sh gitops || die "gitops failed"
  hdr "what the app got from AWS"
  c "kubectl -n orbitwatch get ingress,externalsecret,networkpolicy"
  ok "Policies enforced, app Synced and Healthy"
  ;;

https)
  hdr "HTTPS, DNS and TLS"; login
  HOST=$(app_host) && ZONE=$(tf platform output -raw hosted_zone_id) || die "no Terraform outputs"
  alb_setup || die "no ALB yet: run gitops first"
  aws elbv2 wait load-balancer-available --load-balancer-arns "$ALB" || die "the ALB is not active"
  # Ask Route 53 first: a lookup before the record exists would be cached as "no such name"
  for _ in $(seq 1 60); do
    n=$(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE" --query "length(ResourceRecordSets[?Name=='$HOST.' && Type=='A'])" --output text | tr -d '\r')
    [ "$n" = 1 ] && break; sleep 5
  done
  [ "$n" = 1 ] || die "ExternalDNS has not created $HOST"
  c "aws elbv2 describe-load-balancers --load-balancer-arns $ALB --query 'LoadBalancers[0].{Name:LoadBalancerName,Scheme:Scheme,State:State.Code,Type:Type}' --output table"
  c "aws route53 list-resource-record-sets --hosted-zone-id $ZONE --query \"ResourceRecordSets[?contains(Name,'$HOST') && Type!='CNAME'].{Name:Name,Type:Type,Alias:AliasTarget.DNSName,Text:ResourceRecords[0].Value}\" --output table"
  for _ in $(seq 1 60); do curl -s -m 5 "https://$HOST/readyz" | grep -q ready && break; sleep 5; done
  c "nslookup -type=A $HOST 2>/dev/null | sed -E 's/[0-9]{1,3}(\\.[0-9]{1,3}){3}/<ip>/g'"
  c "curl -sI http://$HOST | grep -iE '^(HTTP|location|server)'" || die "no answer on port 80"
  c "curl -s https://$HOST/readyz; echo"
  curl -s -m 10 "https://$HOST/readyz" | grep -q ready || die "HTTPS does not work"
  c "curl -s https://$HOST/satellites/25544/position; echo"
  c "openssl s_client -connect $HOST:443 -servername $HOST < /dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -enddate"
  c "openssl s_client -connect $HOST:443 -servername $HOST < /dev/null 2>/dev/null | grep -E '^ *(New, TLS|Protocol|Verif)' | sort -u"
  c "openssl s_client -connect $HOST:443 -servername $HOST -tls1_1 -cipher 'ALL:@SECLEVEL=0' < /dev/null 2>&1 | grep -E 'alert|Cipher is'"
  # Not piped into grep -q: openssl exits 1 when refused, and pipefail would report that
  OUT=$(openssl s_client -connect "$HOST:443" -servername "$HOST" -tls1_1 -cipher 'ALL:@SECLEVEL=0' < /dev/null 2>&1)
  grep -q 'alert protocol version' <<< "$OUT" || die "TLS 1.1 was not refused"
  echo "TLS 1.1 is refused"
  c "curl -s -w ' -> %{http_code}\n' https://$HOST/metrics"
  ok "https://$HOST is live; nobody created a DNS record by hand"
  ;;

canary-alb)
  hdr "a good release, split by the load balancer"; login
  V=$(sed -nE 's/^RELEASE = "([0-9.]+)".*/\1/p' app/orbitwatch/__init__.py)
  sampled_release release-good "${V%.*}.$(( ${V##*.} + 1 ))"
  ok "The ALB moved real requests 20% -> 50% -> 100%"
  ;;

rollback-alb)
  hdr "a bad release, rolled back at the load balancer"; login
  sampled_release release-bad none
  ok "Traffic went back to the stable version by itself"
  ;;

secret-rotate)
  hdr "rotate a secret in AWS, no restart"; login
  HOST=$(app_host) || die "no app host"
  OLD=$(read_key); [ ${#OLD} -ge 32 ] || die "could not read the secret"
  WRONG=$(admin_status wrong-key); RIGHT=$(admin_status "$OLD")
  echo "Key in Secrets Manager: $(fingerprint "$OLD")"
  echo "POST https://$HOST/admin/refresh  wrong key -> $WRONG"
  echo "POST https://$HOST/admin/refresh  right key -> $RIGHT"
  [ "$WRONG/$RIGHT" = 401/200 ] || die "the admin endpoint does not behave as expected"
  BEFORE=$(app_pods); printf '\nPods before the rotation:\n%s\n' "$BEFORE"
  NEW=$(python -c 'import secrets, string; print("".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(32)))' | tr -d '\r\n')
  printf '\n\033[1;36m$ aws secretsmanager put-secret-value --secret-id orbitwatch/admin-key --secret-string <new random value>\033[0m\n'
  aws secretsmanager put-secret-value --secret-id orbitwatch/admin-key --secret-string "$NEW" --query VersionStages --output text || die "rotation failed"
  T0=$(date +%s); echo "$(date +%T) rotated in AWS. New key: $(fingerprint "$NEW")"
  DONE=""
  while [ $(( $(date +%s) - T0 )) -lt 300 ]; do
    admin_streak "$OLD" 401 20 && { DONE=1; break; }
    sleep 5
  done
  [ -n "$DONE" ] || die "the old key still works after 5 minutes"
  T1=$(date +%s)
  echo "$(date +%T) old key -> 401, 20 times in a row (every pod has the new value)"
  admin_streak "$NEW" 200 10 || die "the new key is not accepted"
  echo "$(date +%T) new key -> 200, 10 times in a row"
  AFTER=$(app_pods); printf '\nPods after the rotation:\n%s\n' "$AFTER"
  [ "$BEFORE" = "$AFTER" ] || die "the pods changed during the test"
  c "kubectl -n orbitwatch get externalsecret orbitwatch-admin-key"
  N=$(kubectl -n orbitwatch logs -l app=orbitwatch --tail=-1 | grep -cF -e "$OLD" -e "$NEW")
  echo "Log lines that contain either key: $N"; [ "$N" = 0 ] || die "a key was logged"
  ok "Rotated in AWS, live in every pod after $((T1 - T0)) s, same pods, no restart"
  ;;

policy-test)
  hdr "Kyverno: what may run in orbitwatch"; login
  REPO_URL=$(tf platform output -raw ecr_repository_url) || die "no ECR URL"
  D=$(running_digest); [ -n "$D" ] || die "no running image found"
  GOOD='{ requests: { cpu: 10m, memory: 16Mi }, limits: { memory: 32Mi } }'
  TMP=$(mktemp -d); TAG="unsigned-test-$(date +%s)"
  U=$(push_unsigned "$D" "$TMP" "$TAG") && [ -n "$U" ] || die "could not push the unsigned test image"
  trap 'aws ecr batch-delete-image --repository-name orbitwatch --image-ids imageDigest="$U" > /dev/null && echo "(unsigned test image deleted)"; rm -rf "$TMP"' EXIT
  echo "Same layers as the running image, pushed again without a signature: orbitwatch:$TAG"
  expect_denied verify-orbitwatch-images unsigned-image "$REPO_URL:$TAG" "$GOOD"
  expect_denied restrict-image-sources foreign-image docker.io/library/busybox:1.37 "$GOOD"
  expect_denied disallow-latest-tag latest-tag docker.io/curlimages/curl:latest "$GOOD"
  expect_denied require-requests-limits no-limits "$REPO_URL@$D" '{}'
  OUT=$(try_pod signed-image "$REPO_URL@$D" "$GOOD" --dry-run=server); echo "$OUT"
  grep -q 'created (server dry run)' <<< "$OUT" || die "the signed image was refused"
  c "kubectl -n orbitwatch get pods -l app=orbitwatch -o custom-columns='RUNNING:.metadata.name,IMAGE:.spec.containers[0].image'"
  c "kubectl -n orbitwatch get policyreports.wgpolicyk8s.io"
  echo; echo "Namespaces each Kyverno resource webhook applies to:"
  kubectl get validatingwebhookconfigurations -o json | python -c 'import json, sys
for i in json.load(sys.stdin)["items"]:
    if i["metadata"]["name"].startswith("kyverno-resource"):
        for w in i["webhooks"]:
            print(" ", w["name"], w["failurePolicy"], json.dumps(w.get("namespaceSelector")))'
  ok "Only signed images, with a fixed tag and limits, run in orbitwatch"
  ;;

netpol-test)
  hdr "NetworkPolicy: who can reach the API"; login
  IP=$(kubectl -n orbitwatch get pod -l app=orbitwatch -o jsonpath='{.items[0].status.podIP}'); [ -n "$IP" ] || die "no app pod"
  trap 'kubectl -n default delete pod netpol-test --ignore-not-found --wait=false' EXIT
  c "kubectl -n default run netpol-test --image=$CURL_IMAGE --restart=Never --command -- sleep 300" || die "could not start the test pod"
  kubectl -n default wait --for=condition=Ready pod/netpol-test --timeout=120s > /dev/null || die "the test pod did not start"
  GET="curl -s -m 5 -o /dev/null -w '%{http_code}\n'"
  echo; echo "From a pod in namespace default (first a control, to show its network works):"
  c "kubectl -n default exec netpol-test -- $GET http://prometheus-server.monitoring/-/ready" || die "the test pod has no network, so the test proves nothing"
  for target in http://orbitwatch.orbitwatch/readyz "http://$IP:8080/readyz"; do
    c "kubectl -n default exec netpol-test -- $GET $target"; RC=$?
    [ "$RC" = 28 ] || die "expected a timeout (curl exit 28), got $RC"
    echo "blocked: timed out after 5 s"
  done
  echo; echo "Allowed callers:"
  c "kubectl -n orbitwatch exec deploy/loadgen -- $GET http://orbitwatch/readyz" || die "the load generator is blocked"
  c "kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- wget -qO- -T 5 http://orbitwatch.orbitwatch/readyz; echo"
  kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- wget -qO- -T 5 http://orbitwatch.orbitwatch/readyz | grep -q ready || die "Prometheus is blocked"
  ok "Other namespaces are blocked; the load generator and Prometheus are not"
  ;;

ui|ui-stop)
  bash scripts/p2.sh "$STEP" || die "$STEP failed"
  if [ "$STEP" = ui ]; then echo "The app: https://$(app_host)"; fi
  ;;

down)
  hdr "teardown"; login
  # Not from the Terraform outputs: after a destroy that stopped halfway they are gone
  DOMAIN=$(sed -nE 's/^domain_name *= *"([^"]+)".*/\1/p' terraform/platform/terraform.tfvars)
  [ -n "$DOMAIN" ] || die "domain_name is not set in terraform/platform/terraform.tfvars"
  ZONE=$(aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN" --query "HostedZones[?Name=='$DOMAIN.'].Id | [0]" --output text | tr -d '\r')
  ./scripts/teardown.sh || die "teardown did not finish: fix the cause and run it again"
  hdr "leftovers (every list should be empty)"
  c "aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName' --output text"
  c "aws elbv2 describe-target-groups --query 'TargetGroups[].TargetGroupName' --output text"
  c "aws secretsmanager list-secrets --query \"SecretList[?starts_with(Name,'orbitwatch/')].Name\" --output text"
  c "aws route53 list-resource-record-sets --hosted-zone-id $ZONE --query \"ResourceRecordSets[?contains(Name,'app.$DOMAIN')].[Name,Type]\" --output text"
  ok "Done. The hosted zone and the domain stay"
  ;;

*) sed -n '2,17p' "$0"; exit 1 ;;
esac
}

main "$@"
