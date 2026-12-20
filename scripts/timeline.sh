#!/usr/bin/env bash
# Build an incident timeline from evidence: alert history, delivered notifications, Kubernetes
# events, Argo Rollouts, Karpenter, the refresh job and Git, in one table sorted by UTC time.
# Run it soon: Kubernetes keeps events for an hour, the monitoring stack keeps 24 hours.
#
# Usage (repo root):  bash scripts/timeline.sh <start-utc> <end-utc> <name>
#   bash scripts/timeline.sh 2026-12-20T14:00:00Z 2026-12-20T16:05:00Z tle-refresh
# Writes ../.ow-logs/timeline-<name>.md with account IDs, IP and e-mail addresses masked.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PHASE=5 STEP=timeline
. scripts/lib.sh

[ $# = 3 ] || { sed -n '2,9p' "$0"; exit 1; }
[[ "$1" =~ Z$ && "$2" =~ Z$ ]] || die "give both times in UTC, like 2026-12-20T14:00:00Z"
[[ "$3" =~ ^[A-Za-z0-9._-]+$ ]] || die "the name may only have letters, digits, dots, dashes and underscores"
{ FROM=$(date -u -d "$1" +%s) && TO=$(date -u -d "$2" +%s); } || die "not a time: $1 or $2"
[ "$FROM" -lt "$TO" ] || die "the start must be before the end"
NAME=$3 OUT="$LOGDIR/timeline-$3.md"
RAW=$(mktemp -d) || die "no temporary directory"
trap 'rm -rf "${RAW:?}"' EXIT # unmasked data

# $1 = file, rest = command. Only a complete answer gets its final name; the table lists the
# sources that are missing. An empty answer is an answer: nothing happened there
collect() {
  if "${@:2}" > "$RAW/$1.part" 2>/dev/null; then
    mv "$RAW/$1.part" "$RAW/$1"; echo "  collected $1"
  else echo "  NOT AVAILABLE: $1"; fi
}
range() { in_cluster -f -G --data-urlencode "query=$1" -d "start=$FROM" -d "end=$TO" -d step=15 "$PROM_URL/api/v1/query_range"; }
logs() { kubectl -n "$1" logs "${@:2}" --timestamps --tail=-1 --since-time="$(date -u -d "@$FROM" +%FT%TZ)"; }

echo "Evidence from $1 to $2:"
collect alerts.json range ALERTS
collect for_state.json range ALERTS_FOR_STATE
collect alertmanager.log logs monitoring alertmanager-kps-alertmanager-0 -c alertmanager
collect events.json kubectl get events -A -o json
collect rollouts.log logs argo-rollouts deploy/argo-rollouts
collect karpenter.log logs kube-system -l app.kubernetes.io/name=karpenter
collect refresh.json in_cluster -f -G --data-urlencode 'query={namespace="orbitwatch",app="orbitwatch-tle-refresh"}' \
  -d "start=${FROM}000000000" -d "end=${TO}000000000" -d limit=1000 "$LOKI_URL/loki/api/v1/query_range"
collect git.txt git log --since="@$FROM" --until="@$TO" --format='%ct commit %h: %s' origin/main
[ -f "$LOGDIR/marks-$NAME.txt" ] && cp "$LOGDIR/marks-$NAME.txt" "$RAW/marks.txt" # written by p5.sh

python scripts/timeline.py "$(cygpath -m "$RAW")" "$FROM" "$TO" "$NAME" "$OUT" || die "could not build the timeline"
ok "$(grep -c '^| [0-9]' "$OUT") rows in $OUT"
