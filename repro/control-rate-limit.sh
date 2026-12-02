#!/usr/bin/env bash
# Does the round-up busy-loop (Finding #2) use up the kubelet's client-side
# rate limit (kubeAPIQPS / kubeAPIBurst) and slow the kubelet's other API
# calls on the same node?
#
# For N looping volumes on one node (N=0 is the baseline), this measures:
#   - GET pvc/s at the API server (does the loop cap at kubeAPIQPS?);
#   - the kubelet's client-go rate limiter wait
#     (rest_client_rate_limiter_duration_seconds, mean over the window);
#   - pod startup latency on that node (create -> Ready, as seen through the
#     API), against the same on the other worker as a control.
#
# The looping volumes are hostpath+proxy PVCs with a +100Mi round-up and
# NodeExpansionRequired=false (case C5 in control-busy-loop.sh), all mounted
# by one pod. Requires: SETUP_ONLY=1 ./repro/run-all.sh
set -euo pipefail

LOOP_COUNTS="${LOOP_COUNTS:-0 10 40}"
WINDOW="${WINDOW:-30}"
PROBES="${PROBES:-5}"
NODE="pvc-repro-worker"         # hostpath driver and looping volumes live here
CONTROL_NODE="pvc-repro-worker2"
NS=ctl-ratelimit
RESULTS=()

kubectl config use-context kind-pvc-repro >/dev/null

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }

pvc_gets() {
  kubectl get --raw /metrics \
    | awk '/^apiserver_request_total/ && /resource="persistentvolumeclaims"/ && /subresource=""/ && /verb="GET"/ { s += $NF } END { printf "%d\n", s }'
}

# Sum and count of the kubelet's rate limiter wait, over all verbs and hosts.
limiter() { # node -> "sum count"
  kubectl get --raw "/api/v1/nodes/$1/proxy/metrics" \
    | awk '/^rest_client_rate_limiter_duration_seconds_sum/ { s += $NF }
           /^rest_client_rate_limiter_duration_seconds_count/ { c += $NF }
           END { printf "%.6f %d\n", s, c }'
}

# Create a pause pod on a node, time create -> Ready, delete it.
probe_latency() { # node -> seconds (mean over PROBES)
  local total=0 i t0 t1
  for i in $(seq 1 "$PROBES"); do
    t0=$(now)
    cat <<EOF | kubectl apply -n "$NS" -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: probe-$i
spec:
  nodeName: $1
  terminationGracePeriodSeconds: 0
  containers:
    - name: app
      image: registry.k8s.io/pause:3.10
EOF
    kubectl -n "$NS" wait --for=condition=Ready "pod/probe-$i" --timeout=300s >/dev/null
    t1=$(now)
    total=$(awk -v a="$total" -v b="$t0" -v c="$t1" 'BEGIN { printf "%.3f", a + c - b }')
    kubectl -n "$NS" delete pod "probe-$i" --wait=true >/dev/null
  done
  awk -v t="$total" -v n="$PROBES" 'BEGIN { printf "%.2f\n", t / n }'
}

setup_loops() { # n
  local n=$1 i vols="" mounts=""
  (( n == 0 )) && return 0
  for i in $(seq 1 "$n"); do
    cat <<EOF | kubectl apply -n "$NS" -f - >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: loop-$i
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: csi-hostpath-sc
  resources:
    requests:
      storage: 100Mi
EOF
    mounts+="        - {name: v$i, mountPath: /v$i}"$'\n'
    vols+="    - {name: v$i, persistentVolumeClaim: {claimName: loop-$i}}"$'\n'
  done
  cat <<EOF | kubectl apply -n "$NS" -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: holder
spec:
  nodeName: $NODE
  terminationGracePeriodSeconds: 0
  containers:
    - name: app
      image: registry.k8s.io/pause:3.10
      volumeMounts:
$mounts  volumes:
$vols
EOF
  kubectl -n "$NS" wait --for=condition=Ready pod/holder --timeout=300s >/dev/null
  for i in $(seq 1 "$n"); do
    kubectl -n "$NS" patch pvc "loop-$i" --type=merge -p '{"spec":{"resources":{"requests":{"storage":"200Mi"}}}}' >/dev/null
  done
  for i in $(seq 1 "$n"); do
    for _ in $(seq 1 120); do
      [[ "$(kubectl -n "$NS" get pvc "loop-$i" -o jsonpath='{.status.capacity.storage}')" == "300Mi" ]] && break
      sleep 1
    done
  done
  kubectl -n "$NS" annotate pod holder control-trigger="$(date +%s)" --overwrite >/dev/null
  sleep 20
}

echo "=== kubelet client limits on $NODE ==="
docker exec "$NODE" sh -c 'grep -E "^kubeAPI(QPS|Burst)" /var/lib/kubelet/config.yaml || echo "kubeAPIQPS/kubeAPIBurst not set: defaults (50/100)"'

echo "=== hostpath proxy: +100Mi round-up, NodeExpansionRequired=false ==="
kubectl set env statefulset/csi-hostpathplugin -c csi-proxy \
  ROUNDUP_ADD_BYTES=104857600 OVERRIDE_NODE_EXPANSION_REQUIRED=false >/dev/null
kubectl rollout status statefulset/csi-hostpathplugin --timeout=120s >/dev/null

for n in $LOOP_COUNTS; do
  echo
  echo "=== $n looping volumes on $NODE ==="
  kubectl delete ns "$NS" --ignore-not-found --wait=true >/dev/null
  kubectl create ns "$NS" >/dev/null
  setup_loops "$n"

  g0=$(pvc_gets); read -r ls0 lc0 < <(limiter "$NODE")
  sleep "$WINDOW"
  g1=$(pvc_gets); read -r ls1 lc1 < <(limiter "$NODE")
  gets=$(awk -v a="$g0" -v b="$g1" -v w="$WINDOW" 'BEGIN { printf "%.1f", (b - a) / w }')
  wait_ms=$(awk -v s0="$ls0" -v s1="$ls1" -v c0="$lc0" -v c1="$lc1" \
    'BEGIN { d = c1 - c0; printf "%.1f", ((d > 0) ? (s1 - s0) / d * 1000 : 0) }')
  reqs=$(awk -v c0="$lc0" -v c1="$lc1" -v w="$WINDOW" 'BEGIN { printf "%.1f", (c1 - c0) / w }')

  lat=$(probe_latency "$NODE")
  lat_ctl=$(probe_latency "$CONTROL_NODE")

  line=$(printf 'loops=%-3s GET pvc=%6s/s  kubelet requests=%6s/s  mean limiter wait=%7s ms  pod start: %s=%ss %s=%ss' \
    "$n" "$gets" "$reqs" "$wait_ms" "$NODE" "$lat" "$CONTROL_NODE" "$lat_ctl")
  echo "$line"
  RESULTS+=("$line")
done

kubectl delete ns "$NS" --ignore-not-found --wait=true >/dev/null

echo
echo "=== Summary ==="
printf '%s\n' "${RESULTS[@]}"
