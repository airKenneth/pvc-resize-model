#!/usr/bin/env bash
# Control experiments for the 10 Hz kubelet busy-loop seen in Stage 4.
#
# Each case runs alone on the cluster, settles, and is then measured over a
# fixed window with two independent counters:
#   - the kubelet's storage_operation_duration_seconds_count for
#     operation_name="volume_fs_resize" on the pod's node (all status labels);
#   - the API server's apiserver_request_total for GET persistentvolumeclaims
#     (main resource), which is what each kubelet attempt costs the cluster.
# Nothing in this script issues a GET on a PVC during a window.
#
# Cases:
#   B0  idle cluster                                   expect: no ops, no GETs
#   C1  rwx-repro driver, RWO, node expand succeeds    expect: no loop
#   C2  rwx-repro driver, RWO, node expand InvalidArgument (single node)
#       -> is the loop a property of NodeResizeInfeasible itself, not of RWX?
#   C3  hostpath+proxy, no round-up, node expansion    expect: no loop
#   C4  hostpath+proxy, round-up +100Mi, node expansion required (Finding 2b)
#   C5  hostpath+proxy, round-up +100Mi, controller-only (Finding 2a)
#   F1  Finding #1 (RWX race), same two counters
#
# Requires the cluster and drivers from run-all.sh: SETUP_ONLY=1 ./repro/run-all.sh
set -euo pipefail

WINDOW="${WINDOW:-30}"
SETTLE="${SETTLE:-15}"
FAIL_NODE="pvc-repro-worker"
GOOD_NODE="pvc-repro-worker2"
HOSTPATH_NODE="pvc-repro-worker"
CASES="${CASES:-B0 C1 C2 C3 C4 C5 F1}"
RESULTS=()

kubectl config use-context kind-pvc-repro >/dev/null

# --- counters ---------------------------------------------------------------

fs_resize_ops() { # node plugin-substring
  kubectl get --raw "/api/v1/nodes/$1/proxy/metrics" \
    | awk -v p="$2" '/^storage_operation_duration_seconds_count/ && /operation_name="volume_fs_resize"/ && index($0, p) { s += $NF } END { printf "%d\n", s }'
}

pvc_gets() {
  kubectl get --raw /metrics \
    | awk '/^apiserver_request_total/ && /resource="persistentvolumeclaims"/ && /subresource=""/ && /verb="GET"/ { s += $NF } END { printf "%d\n", s }'
}

measure() { # case node plugin-substring
  local ops0 gets0 ops1 gets1
  ops0=$(fs_resize_ops "$2" "$3"); gets0=$(pvc_gets)
  sleep "$WINDOW"
  ops1=$(fs_resize_ops "$2" "$3"); gets1=$(pvc_gets)
  local dops=$((ops1 - ops0)) dgets=$((gets1 - gets0))
  local line
  line=$(printf '%-3s node=%-18s volume_fs_resize=+%-5d (%s/s)  GET pvc=+%-5d (%s/s)  window=%ss' \
    "$1" "$2" "$dops" "$(awk -v a="$dops" -v w="$WINDOW" 'BEGIN{printf "%.1f", a/w}')" \
    "$dgets" "$(awk -v a="$dgets" -v w="$WINDOW" 'BEGIN{printf "%.1f", a/w}')" "$WINDOW")
  echo "$line"
  RESULTS+=("$line")
}

# --- helpers ------------------------------------------------------------------

pvc_state() { # ns pvc
  kubectl -n "$1" get pvc "$2" -o jsonpath='spec={.spec.resources.requests.storage} cap={.status.capacity.storage} alloc={.status.allocatedResources.storage} status={.status.allocatedResourceStatuses.storage}{"\n"}'
  local pv; pv=$(kubectl -n "$1" get pvc "$2" -o jsonpath='{.spec.volumeName}')
  kubectl get pv "$pv" -o jsonpath='  pv.capacity={.spec.capacity.storage}{"\n"}'
}

wait_pvc() { # ns pvc jsonpath expected timeout
  for _ in $(seq 1 "$5"); do
    [[ "$(kubectl -n "$1" get pvc "$2" -o jsonpath="$3")" == "$4" ]] && return 0
    sleep 1
  done
  echo "timeout waiting for $3 == $4 on $1/$2" >&2
  pvc_state "$1" "$2" >&2
  return 1
}

cleanup_ns() {
  for ns in "$@"; do kubectl delete ns "$ns" --ignore-not-found --wait=true >/dev/null; done
}

# One RWO PVC and one pod pinned to a node; expands 100Mi -> 200Mi.
start_case() { # ns storageclass node
  cleanup_ns "$1"
  kubectl create ns "$1" >/dev/null
  cat <<EOF | kubectl apply -n "$1" -f - >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: $2
  resources:
    requests:
      storage: 100Mi
---
apiVersion: v1
kind: Pod
metadata:
  name: app
spec:
  nodeName: $3
  containers:
    - name: app
      image: registry.k8s.io/pause:3.10
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: data
EOF
  kubectl -n "$1" wait --for=condition=Ready pod/app --timeout=120s >/dev/null
  kubectl -n "$1" patch pvc data --type=merge -p '{"spec":{"resources":{"requests":{"storage":"200Mi"}}}}' >/dev/null
}

# The kubelet re-reads PV/PVC sizes when it reprocesses the pod (every sync,
# up to ~90s); an annotation change makes that happen now.
reprocess() { # ns
  kubectl -n "$1" annotate pod app control-trigger="$(date +%s)" --overwrite >/dev/null
}

proxy_env() { # roundup-bytes node-expansion-required
  kubectl set env statefulset/csi-hostpathplugin -c csi-proxy \
    ROUNDUP_ADD_BYTES="$1" OVERRIDE_NODE_EXPANSION_REQUIRED="$2" >/dev/null
  kubectl rollout status statefulset/csi-hostpathplugin --timeout=120s >/dev/null
}

# --- cases ------------------------------------------------------------------

echo "=== Removing Stage 4 namespaces so only one case is live at a time ==="
cleanup_ns repro-f1 repro-f2a repro-f2b ctl-c1 ctl-c2 ctl-c3 ctl-c4 ctl-c5
sleep "$SETTLE"

for c in $CASES; do
  echo
  case "$c" in
    B0)
      echo "=== B0: idle cluster ==="
      measure B0 "$FAIL_NODE" "kubernetes.io/csi"
      ;;
    C1)
      echo "=== C1: rwx-repro, RWO, node expansion succeeds on $GOOD_NODE ==="
      start_case ctl-c1 rwx-repro-sc "$GOOD_NODE"
      wait_pvc ctl-c1 data '{.status.allocatedResourceStatuses.storage}' NodeResizePending 60
      reprocess ctl-c1
      wait_pvc ctl-c1 data '{.status.capacity.storage}' 200Mi 120
      sleep "$SETTLE"; pvc_state ctl-c1 data
      measure C1 "$GOOD_NODE" "rwx-repro.csi.k8s.io"
      pvc_state ctl-c1 data; cleanup_ns ctl-c1
      ;;
    C2)
      echo "=== C2: rwx-repro, RWO, node expansion InvalidArgument on $FAIL_NODE (no second node) ==="
      start_case ctl-c2 rwx-repro-sc "$FAIL_NODE"
      wait_pvc ctl-c2 data '{.status.allocatedResourceStatuses.storage}' NodeResizePending 60
      reprocess ctl-c2
      # A genuine single-node failure does not settle in NodeResizeInfeasible:
      # the kubelet writes it, the resizer sees spec > capacity and expands
      # again, the PVC returns to NodeResizePending, and the kubelet retries
      # with its exponential backoff. Let a few rounds pass, then measure.
      sleep $((SETTLE * 2)); pvc_state ctl-c2 data
      measure C2 "$FAIL_NODE" "rwx-repro.csi.k8s.io"
      pvc_state ctl-c2 data
      vol=$(kubectl -n ctl-c2 get pvc data -o jsonpath='{.spec.volumeName}')
      node_pod=$(kubectl get pods -l app=rwx-repro-node --field-selector "spec.nodeName=$FAIL_NODE" -o name)
      echo "  NodeExpandVolume attempts (whole case, timestamps):"
      kubectl logs "$node_pod" -c rwx-driver | grep "INJECTED.*$vol" | awk '{printf " %s", $2} END {print ""}'
      echo "  ControllerExpandVolume calls (whole case, timestamps):"
      kubectl logs deployment/rwx-repro-controller -c rwx-driver | grep "ControllerExpandVolume id=rwx-$vol" | awk '{printf " %s", $2} END {print ""}'
      cleanup_ns ctl-c2
      ;;
    C3)
      echo "=== C3: hostpath+proxy, no round-up, node expansion required ==="
      proxy_env 0 true
      start_case ctl-c3 csi-hostpath-sc "$HOSTPATH_NODE"
      wait_pvc ctl-c3 data '{.status.allocatedResourceStatuses.storage}' NodeResizePending 60
      reprocess ctl-c3
      wait_pvc ctl-c3 data '{.status.capacity.storage}' 200Mi 120
      sleep "$SETTLE"; pvc_state ctl-c3 data
      measure C3 "$HOSTPATH_NODE" "hostpath.csi.k8s.io"
      cleanup_ns ctl-c3
      ;;
    C4)
      echo "=== C4: hostpath+proxy, round-up +100Mi, node expansion required (Finding 2b) ==="
      proxy_env 104857600 true
      start_case ctl-c4 csi-hostpath-sc "$HOSTPATH_NODE"
      wait_pvc ctl-c4 data '{.status.allocatedResourceStatuses.storage}' NodeResizePending 60
      reprocess ctl-c4
      wait_pvc ctl-c4 data '{.status.capacity.storage}' 200Mi 120
      sleep "$SETTLE"; pvc_state ctl-c4 data
      measure C4 "$HOSTPATH_NODE" "hostpath.csi.k8s.io"
      cleanup_ns ctl-c4
      ;;
    C5)
      echo "=== C5: hostpath+proxy, round-up +100Mi, controller-only (Finding 2a) ==="
      proxy_env 104857600 false
      start_case ctl-c5 csi-hostpath-sc "$HOSTPATH_NODE"
      wait_pvc ctl-c5 data '{.status.capacity.storage}' 300Mi 120
      reprocess ctl-c5
      sleep "$SETTLE"; pvc_state ctl-c5 data
      measure C5 "$HOSTPATH_NODE" "hostpath.csi.k8s.io"
      cleanup_ns ctl-c5
      ;;
    F1)
      echo "=== F1: Finding #1 (RWX, worker2 succeeds, worker fails after) measured the same way ==="
      "$(dirname "${BASH_SOURCE[0]}")/repro-finding1-rwx.sh" >/dev/null
      sleep "$SETTLE"; pvc_state repro-f1 pvc-rwx
      measure F1 "$FAIL_NODE" "rwx-repro.csi.k8s.io"
      pvc_state repro-f1 pvc-rwx
      cleanup_ns repro-f1
      ;;
    *) echo "unknown case $c" >&2; exit 2 ;;
  esac
  sleep "$SETTLE"
done

echo
echo "=== Summary ==="
printf '%s\n' "${RESULTS[@]}"
