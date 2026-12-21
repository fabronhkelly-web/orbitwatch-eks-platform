#!/usr/bin/env bash
# Check and unit-test the alert rules with promtool, and that every alert has a runbook.
# Usage (repo root):  ./scripts/test-rules.sh [path to promtool]
set -euo pipefail
PROMTOOL=${1:-promtool}
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT
# A PrometheusRule's spec is a Prometheus rule file; merge templates into one. $1 = output, rest = templates
rules() {
  local out=$1; shift
  helm template orbitwatch-monitoring deploy/helm/monitoring --namespace monitoring "${@/#/-s=templates/}" \
    | awk '/^  groups:/{on=1; if(!seen++) print "groups:"; next} /^---/{on=0} on{sub(/^  /,""); print}' > "$OUT/$out"
}
rules rules.yaml slo-rules.yaml service-rules.yaml model-rules.yaml
# On their own: VeleroBackupMissing also fires when Velero reports nothing at all, which is the
# case in every app test's input
rules backup-rules.yaml backup-rules.yaml
cp deploy/monitoring-tests/*-tests.yaml "$OUT/"
"$PROMTOOL" check rules "$OUT/rules.yaml" "$OUT/backup-rules.yaml"
(cd "$OUT" && "$PROMTOOL" test rules slo-tests.yaml model-tests.yaml backup-tests.yaml)
while read -r alert; do
  [ -f "docs/runbooks/$alert.md" ] || { echo "docs/runbooks/$alert.md is missing"; exit 1; }
done < <(sed -nE 's/^ *- alert: (.*)$/\1/p' "$OUT/rules.yaml" "$OUT/backup-rules.yaml")
echo "Every alert has a runbook"
