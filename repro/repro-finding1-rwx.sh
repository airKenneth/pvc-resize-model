#!/usr/bin/env bash
set -euo pipefail

echo "================================================================"
echo "Finding #1: RWX 2-Node NodeResizeInfeasible Permanent Stranding"
echo "================================================================"

kubectl delete ns repro-f1 --ignore-not-found --wait=true
kubectl create ns repro-f1

cat <<'EOF' | kubectl apply -n repro-f1 -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: pvc-rwx
spec:
  accessModes: ["ReadWriteMany"]
  storageClassName: rwx-repro-sc
  resources:
    requests:
      storage: 100Mi
---
apiVersion: v1
kind: Pod
metadata:
  name: pod-worker2
spec:
  nodeName: pvc-repro-worker2
  containers:
    - name: app
      image: registry.k8s.io/pause:3.10
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: pvc-rwx
---
apiVersion: v1
kind: Pod
metadata:
  name: pod-worker1
spec:
  nodeName: pvc-repro-worker
  containers:
    - name: app
      image: registry.k8s.io/pause:3.10
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: pvc-rwx
EOF

kubectl -n repro-f1 wait --for=condition=Ready pod/pod-worker2 pod/pod-worker1 --timeout=120s
echo "--- Before expand (Finding #1) ---"
kubectl -n repro-f1 get pvc pvc-rwx -o jsonpath='spec={.spec.resources.requests.storage} cap={.status.capacity.storage} alloc={.status.allocatedResources.storage} status={.status.allocatedResourceStatuses.storage}{"\n"}'

echo "--- Expanding RWX PVC 100Mi -> 200Mi (worker2 succeeds; worker1 fails InvalidArgument after 4s) ---"
kubectl -n repro-f1 patch pvc pvc-rwx --type=merge -p '{"spec":{"resources":{"requests":{"storage":"200Mi"}}}}'

for i in $(seq 1 30); do
  st=$(kubectl -n repro-f1 get pvc pvc-rwx -o jsonpath='{.status.allocatedResourceStatuses.storage}')
  if [[ "$st" == "NodeResizePending" ]]; then
    break
  fi
  sleep 1
done

# Trigger worker2 first so it finishes and clears status, then worker1 hits InvalidArgument
kubectl -n repro-f1 annotate pod pod-worker2 repro-trigger=1 --overwrite
sleep 4
echo "--- After pod-worker2 completed ---"
kubectl -n repro-f1 get pvc pvc-rwx -o jsonpath='spec={.spec.resources.requests.storage} cap={.status.capacity.storage} alloc={.status.allocatedResources.storage} status={.status.allocatedResourceStatuses}{"\n"}'

kubectl -n repro-f1 annotate pod pod-worker1 repro-trigger=1 --overwrite
sleep 8
echo "--- RESULT Finding #1 after pod-worker1 failed InvalidArgument ---"
kubectl -n repro-f1 get pvc pvc-rwx -o yaml | grep -A 30 "^status:"

echo "--- Kubelet volume_fs_resize metric delta on pvc-repro-worker over 5s (~10Hz busy-loop) ---"
kubectl get --raw /api/v1/nodes/pvc-repro-worker/proxy/metrics | grep 'storage_operation_duration_seconds_count.*volume_fs_resize.*rwx-repro' || true
sleep 5
kubectl get --raw /api/v1/nodes/pvc-repro-worker/proxy/metrics | grep 'storage_operation_duration_seconds_count.*volume_fs_resize.*rwx-repro' || true

echo "--- rwx-repro-node logs (both nodes) ---"
for pod in $(kubectl get pods -l app=rwx-repro-node -o jsonpath='{.items[*].metadata.name}'); do
  node=$(kubectl get pod "$pod" -o jsonpath='{.spec.nodeName}')
  echo "  [node=$node pod=$pod]"
  kubectl logs "$pod" -c rwx-driver --tail=15 || true
done

echo "--- rwx-repro-controller csi-resizer logs (tail) ---"
kubectl logs deployment/rwx-repro-controller -c csi-resizer --tail=15 | grep -E "repro-f1/pvc-rwx|No need to resize" || true
