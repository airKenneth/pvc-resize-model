#!/usr/bin/env bash
set -euo pipefail

echo "================================================================"
echo "Finding #2a: CSI Round-Up (NodeExpansionRequired = false)"
echo "================================================================"

kubectl set env statefulset/csi-hostpathplugin -c csi-proxy \
  ROUNDUP_ADD_BYTES=104857600 \
  OVERRIDE_NODE_EXPANSION_REQUIRED=false
kubectl rollout status statefulset/csi-hostpathplugin --timeout=120s

kubectl delete ns repro-f2a --ignore-not-found --wait=true
kubectl create ns repro-f2a

cat <<'EOF' | kubectl apply -n repro-f2a -f -
apiVersion: v1
kind: ResourceQuota
metadata:
  name: storage-quota
spec:
  hard:
    requests.storage: 500Mi
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: pvc-roundup-ctrlonly
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: csi-hostpath-sc
  resources:
    requests:
      storage: 100Mi
---
apiVersion: v1
kind: Pod
metadata:
  name: app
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
        claimName: pvc-roundup-ctrlonly
EOF

kubectl -n repro-f2a wait --for=condition=Ready pod/app --timeout=120s
echo "--- Before expand (2a) ---"
kubectl -n repro-f2a get pvc pvc-roundup-ctrlonly -o jsonpath='spec={.spec.resources.requests.storage} cap={.status.capacity.storage} alloc={.status.allocatedResources.storage} status={.status.allocatedResourceStatuses.storage}{"\n"}'
kubectl -n repro-f2a get resourcequota storage-quota -o jsonpath='quota.used={.status.used.requests\.storage}{"\n"}'

echo "--- Expanding PVC 100Mi -> 200Mi (CSI rounds up +100Mi -> 300Mi, nodeExpansionRequired=false) ---"
kubectl -n repro-f2a patch pvc pvc-roundup-ctrlonly --type=merge -p '{"spec":{"resources":{"requests":{"storage":"200Mi"}}}}'

for i in $(seq 1 30); do
  cap=$(kubectl -n repro-f2a get pvc pvc-roundup-ctrlonly -o jsonpath='{.status.capacity.storage}')
  if [[ "$cap" == "300Mi" ]]; then
    break
  fi
  sleep 1
done
sleep 3

PV_2A=$(kubectl -n repro-f2a get pvc pvc-roundup-ctrlonly -o jsonpath='{.spec.volumeName}')
echo "--- RESULT Finding #2a ---"
kubectl -n repro-f2a get pvc pvc-roundup-ctrlonly -o jsonpath='PVC: spec={.spec.resources.requests.storage} capacity={.status.capacity.storage} allocatedResources={.status.allocatedResources.storage} allocatedResourceStatuses={.status.allocatedResourceStatuses} annotations={.metadata.annotations}{"\n"}'
kubectl get pv "$PV_2A" -o jsonpath='PV:  capacity={.spec.capacity.storage}{"\n"}'
kubectl -n repro-f2a get resourcequota storage-quota -o jsonpath='ResourceQuota: used.requests.storage={.status.used.requests\.storage} hard={.status.hard.requests\.storage}{"\n"}'

echo
echo "================================================================"
echo "Finding #2b: CSI Round-Up (NodeExpansionRequired = true)"
echo "================================================================"

kubectl set env statefulset/csi-hostpathplugin -c csi-proxy \
  ROUNDUP_ADD_BYTES=104857600 \
  OVERRIDE_NODE_EXPANSION_REQUIRED=true
kubectl rollout status statefulset/csi-hostpathplugin --timeout=120s

kubectl delete ns repro-f2b --ignore-not-found --wait=true
kubectl create ns repro-f2b

cat <<'EOF' | kubectl apply -n repro-f2b -f -
apiVersion: v1
kind: ResourceQuota
metadata:
  name: storage-quota
spec:
  hard:
    requests.storage: 500Mi
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: pvc-roundup-node
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: csi-hostpath-sc
  resources:
    requests:
      storage: 100Mi
---
apiVersion: v1
kind: Pod
metadata:
  name: app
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
        claimName: pvc-roundup-node
EOF

kubectl -n repro-f2b wait --for=condition=Ready pod/app --timeout=120s
echo "--- Expanding PVC 100Mi -> 200Mi (CSI rounds up +100Mi -> 300Mi, nodeExpansionRequired=true) ---"
kubectl -n repro-f2b patch pvc pvc-roundup-node --type=merge -p '{"spec":{"resources":{"requests":{"storage":"200Mi"}}}}'

for i in $(seq 1 30); do
  st=$(kubectl -n repro-f2b get pvc pvc-roundup-node -o jsonpath='{.status.allocatedResourceStatuses.storage}')
  if [[ "$st" == "NodeResizePending" ]]; then
    break
  fi
  sleep 1
done

# Trigger kubelet desiredStateOfWorldPopulator immediately (avoids 60s SyncPod wait)
kubectl -n repro-f2b annotate pod app repro-trigger=1 --overwrite
sleep 8

PV_2B=$(kubectl -n repro-f2b get pvc pvc-roundup-node -o jsonpath='{.spec.volumeName}')
echo "--- RESULT Finding #2b (after kubelet NodeExpandVolume) ---"
kubectl -n repro-f2b get pvc pvc-roundup-node -o jsonpath='PVC: spec={.spec.resources.requests.storage} capacity={.status.capacity.storage} allocatedResources={.status.allocatedResources.storage} allocatedResourceStatuses={.status.allocatedResourceStatuses}{"\n"}'
kubectl get pv "$PV_2B" -o jsonpath='PV:  capacity={.spec.capacity.storage}{"\n"}'
kubectl -n repro-f2b get resourcequota storage-quota -o jsonpath='ResourceQuota: used.requests.storage={.status.used.requests\.storage} hard={.status.hard.requests\.storage}{"\n"}'
echo "--- Kubelet volume_fs_resize metric delta over 5s (proving ~10Hz busy-loop per PVC) ---"
kubectl get --raw /api/v1/nodes/pvc-repro-worker/proxy/metrics | grep 'storage_operation_duration_seconds_count.*volume_fs_resize.*hostpath' || true
sleep 5
kubectl get --raw /api/v1/nodes/pvc-repro-worker/proxy/metrics | grep 'storage_operation_duration_seconds_count.*volume_fs_resize.*hostpath' || true
echo "--- csi-proxy logs (last 15 lines) ---"
kubectl logs statefulset/csi-hostpathplugin -c csi-proxy --tail=15 || true
