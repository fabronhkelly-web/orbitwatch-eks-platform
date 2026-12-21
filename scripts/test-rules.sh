#!/usr/bin/env bash
# Check and unit-test the alert rules with promtool, and that every alert has a runbook.
# Usage (repo root):  ./scripts/test-rules.sh [path to promtool]
set -euo pipefail
PROMTOOL=${1:-promtool}
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT
# A PrometheusRule's spec is a Prometheus rule file; merge the two
helm template orbitwatch-monitoring deploy/helm/monitoring --namespace monitoring \
  -s templates/slo-rules.yaml -s templates/service-rules.yaml -s templates/model-rules.yaml \
  | awk '/^  groups:/{on=1; if(!seen++) print "groups:"; next} /^---/{on=0} on{sub(/^  /,""); print}' > "$OUT/rules.yaml"
cp deploy/monitoring-tests/*-tests.yaml "$OUT/"
"$PROMTOOL" check rules "$OUT/rules.yaml"
(cd "$OUT" && "$PROMTOOL" test rules slo-tests.yaml model-tests.yaml)
while read -r alert; do
  [ -f "docs/runbooks/$alert.md" ] || { echo "docs/runbooks/$alert.md is missing"; exit 1; }
done < <(sed -nE 's/^ *- alert: (.*)$/\1/p' "$OUT/rules.yaml")
echo "Every alert has a runbook"
