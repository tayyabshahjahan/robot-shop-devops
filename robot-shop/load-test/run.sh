#!/usr/bin/env bash
# Runs the flash-sale load test in the cluster and records what happened.
#
#   ./run.sh            run the test, then clean up
#   ./run.sh cleanup    remove the load generator (namespace + NodePool)
#
# Timeline (seconds after Locust starts; shape in locustfile.py):
#     0   baseline, 20 shoppers
#    60   flash sale, 200 shoppers
#   120   dispatch outage: KEDA pauses dispatch at 0 pods, orders queue up
#   240   dispatch back: KEDA scales it on the backlog
#   360   cool-down, 20 shoppers
#   600   Locust stops; then watch pods and nodes scale back down (up to
#         ~8 min: the HPAs wait 5 min of lower load before removing pods)
#
# Output (OUT_DIR, default Docs/load-test): timeline.json, snapshots/*.txt,
# locust/report.html + CSVs. Grafana screenshots are taken afterwards from
# the timestamps in timeline.json (screenshots.js).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$root/Docs/load-test}"
NS=load-test

k() { for _ in 1 2 3 4 5; do kubectl --request-timeout=30s "$@" && return 0; sleep 5; done; return 1; }
log() { printf '%s  %s\n' "$(date +%H:%M:%S)" "$*"; }

cleanup() {
  log "cleanup: load-test namespace and loadgen NodePool"
  k delete namespace "$NS" --ignore-not-found --wait=true >/dev/null || true
  k delete nodepool loadgen --ignore-not-found >/dev/null || true
  k -n robot-shop annotate scaledobject dispatch autoscaling.keda.sh/paused-replicas- >/dev/null 2>&1 || true
}
[ "${1:-}" = cleanup ] && { cleanup; exit 0; }

mkdir -p "$OUT_DIR/snapshots" "$OUT_DIR/locust"
declare -A T

snapshot() {  # name
  local f="$OUT_DIR/snapshots/$1.txt"
  {
    echo "### $1 - $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo; echo "## HPAs";          k -n robot-shop get hpa
    echo; echo "## KEDA";          k -n robot-shop get scaledobject
    echo; echo "## Nodes";         k get nodes -L workload-tier,karpenter.sh/nodepool,karpenter.sh/capacity-type,node.kubernetes.io/instance-type,topology.kubernetes.io/zone
    echo; echo "## Pods per service (Running / total)"
    k -n robot-shop get pods --no-headers | awk '{split($1,a,"-"); n=a[1]; tot[n]++; if ($3=="Running") run[n]++} END {for (s in tot) printf "%-10s %d / %d\n", s, run[s], tot[s]}' | sort
    echo; echo "## Pending pods (all namespaces)"; k get pods -A --field-selector=status.phase=Pending --no-headers 2>/dev/null || true
    echo; echo "## CPU / memory";  k -n robot-shop top pods 2>/dev/null || true
  } > "$f" 2>&1
  log "snapshot: $1"
}

trap 'cleanup' INT TERM

log "deploying the load generator"
k apply -f <(sed -n '1,/^---$/p' "$here/loadtest.yaml" | sed '$d') >/dev/null   # NodePool first
k apply -f "$here/loadtest.yaml" >/dev/null 2>&1 || true                        # namespace, then the rest
k -n "$NS" create configmap locustfile --from-file="$here/locustfile.py" --dry-run=client -o yaml | k apply -f - >/dev/null
k apply -f "$here/loadtest.yaml" >/dev/null
snapshot 00-before

log "waiting for Locust to start (Karpenter launches the loadgen node first)"
for _ in $(seq 1 120); do
  if k -n "$NS" logs job/locust-master 2>/dev/null | grep -qE 'Shape test starting|Ramping to'; then break; fi
  sleep 5
done
T[start]=$(date +%s); log "Locust started"
at() { local s=$(( T[start] + $1 - $(date +%s) )); [ "$s" -gt 0 ] && sleep "$s"; return 0; }

at 50;   snapshot 01-baseline
at 60;   T[spike]=$(date +%s); log "flash sale: 200 shoppers"
at 120;  T[outage]=$(date +%s); log "dispatch outage: pausing dispatch at 0 pods"
         k -n robot-shop annotate scaledobject dispatch autoscaling.keda.sh/paused-replicas=0 --overwrite >/dev/null
at 180;  snapshot 02-peak
at 235;  snapshot 03-outage-backlog
at 240;  T[recover]=$(date +%s); log "dispatch back: KEDA scales on the backlog"
         k -n robot-shop annotate scaledobject dispatch autoscaling.keda.sh/paused-replicas- >/dev/null
at 290;  snapshot 04-keda-recovery
at 355;  snapshot 05-end-of-peak
at 360;  T[cooldown]=$(date +%s); log "cool-down: 20 shoppers"

log "waiting for Locust to finish"
for _ in $(seq 1 180); do
  k -n "$NS" exec job/locust-master -- test -f /reports/DONE 2>/dev/null && break
  sleep 10
done
T[stop]=$(date +%s); log "Locust finished"
snapshot 06-locust-stopped
pod="$(k -n "$NS" get pod -l role=master -o jsonpath='{.items[0].metadata.name}')"
for f in report.html stats_stats.csv stats_stats_history.csv stats_failures.csv stats_exceptions.csv; do
  k -n "$NS" cp "$pod:/reports/$f" "$OUT_DIR/locust/$f" >/dev/null 2>&1 || log "could not copy $f"
done
k -n "$NS" logs job/locust-master > "$OUT_DIR/locust/master.log" 2>&1 || true
cleanup

log "waiting for scale-down (pods back to minimum, burst nodes removed; up to 8 min)"
for _ in $(seq 1 48); do
  pods=$(k -n robot-shop get pods --no-headers | grep -c Running || true)
  burst=$(k get nodeclaims --no-headers 2>/dev/null | wc -l)
  [ "$pods" -le 19 ] && [ "$burst" -eq 0 ] && break
  sleep 10
done
T[settled]=$(date +%s); snapshot 07-settled

printf '{"start":%s,"spike":%s,"outage":%s,"recover":%s,"cooldown":%s,"stop":%s,"settled":%s}\n' \
  "${T[start]}" "${T[spike]}" "${T[outage]}" "${T[recover]}" "${T[cooldown]}" "${T[stop]}" "${T[settled]}" \
  > "$OUT_DIR/timeline.json"
log "done: $OUT_DIR"
