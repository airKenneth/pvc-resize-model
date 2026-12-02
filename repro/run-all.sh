#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KIND_BIN="${KIND_BIN:-$ROOT_DIR/.tools/kind}"
if [[ ! -x "$KIND_BIN" ]]; then
  KIND_BIN="$(command -v kind)"
fi

echo "=== 1. Build csi-proxy image ==="
docker build -t pvc-resize-csi-proxy:local "$ROOT_DIR/repro/csi-proxy"

echo "=== 2. Ensure kind cluster pvc-repro (v1.34.11) ==="
if ! "$KIND_BIN" get clusters | grep -qx "pvc-repro"; then
  "$KIND_BIN" create cluster --config "$ROOT_DIR/repro/kind-config.yaml" --wait 120s
fi
kubectl config use-context kind-pvc-repro

echo "=== 3. Load csi-proxy image into kind ==="
if ! "$KIND_BIN" load docker-image pvc-resize-csi-proxy:local --name pvc-repro 2>/dev/null; then
  tmp_tar="$(mktemp /tmp/csi-proxy.XXXXXX.tar)"
  docker save -o "$tmp_tar" pvc-resize-csi-proxy:local
  for node in pvc-repro-control-plane pvc-repro-worker pvc-repro-worker2; do
    docker exec -i "$node" ctr --namespace=k8s.io images import --digests --all-platforms - < "$tmp_tar" >/dev/null
  done
  rm -f "$tmp_tar"
fi

echo "=== 4. Deploy hostpath+proxy and rwx-repro drivers ==="
kubectl apply -f "$ROOT_DIR/repro/manifests/hostpath-with-proxy.yaml"
kubectl apply -f "$ROOT_DIR/repro/manifests/rwx-repro-driver.yaml"
kubectl rollout status statefulset/csi-hostpathplugin --timeout=180s
kubectl rollout status deployment/rwx-repro-controller --timeout=180s
kubectl rollout status daemonset/rwx-repro-node --timeout=180s

if [[ "${SETUP_ONLY:-0}" == "1" ]]; then
  echo "Cluster and drivers ready (SETUP_ONLY=1)."
  exit 0
fi

echo "=== 5. Reproduce Finding #2a & #2b (CSI Round-Up) ==="
"$ROOT_DIR/repro/repro-finding2-roundup.sh"

echo "=== 6. Reproduce Finding #1 (RWX 2-Node NodeResizeInfeasible) ==="
"$ROOT_DIR/repro/repro-finding1-rwx.sh"
