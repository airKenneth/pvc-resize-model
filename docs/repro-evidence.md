# Stage 4: Live Cluster Reproduction Evidence (`kind` v1.34.11)

Both upstream bug candidates discovered by TLC in Stage 3 ([docs/findings.md](findings.md)) were reproduced live against **unmodified upstream Kubernetes `v1.34.11`** and **`external-resizer v2.3.0`** using the scripts in [repro/](../repro/).

## Environment

- Cluster: 3-node `kind` v0.29.0 (`pvc-repro-control-plane`, `pvc-repro-worker`, `pvc-repro-worker2`)
- Kubernetes node image: `kindest/node:v1.34.11` (`containerd://2.3.4`)
- Sidecars & CSI driver:
  - `registry.k8s.io/sig-storage/csi-resizer:v2.3.0`
  - `registry.k8s.io/sig-storage/hostpathplugin:v1.18.0` (wrapped by transparent gRPC proxy [repro/csi-proxy/main.go](../repro/csi-proxy/main.go) for Finding #2)
  - `registry.k8s.io/sig-storage/csi-provisioner:v6.4.0`
  - `registry.k8s.io/sig-storage/csi-attacher:v4.13.0`
  - `registry.k8s.io/sig-storage/csi-node-driver-registrar:v2.18.0`

One-command reproduction:

```bash
./repro/run-all.sh
```

---

## 1. Finding #1 — RWX Multi-Node `NodeResizeInfeasible` Stranding + 10 Hz Kubelet Busy-Loop

### Observed Sequence (2026-12-02)
1. Created `ReadWriteMany` PVC `repro-f1/pvc-rwx` (`100Mi`), mounted simultaneously by `pod-worker2` (`pvc-repro-worker2`) and `pod-worker1` (`pvc-repro-worker`).
2. Expanded PVC `100Mi -> 200Mi`. `csi-resizer` expanded PV to `200Mi` and set `allocatedResources.storage: 200Mi`, `allocatedResourceStatuses.storage: NodeResizePending`.
3. `pvc-repro-worker2` succeeded `NodeExpandVolume(209715200)` and cleared PVC resize status:
   ```text
   spec=200Mi cap=200Mi alloc=200Mi status=
   ```
4. `pvc-repro-worker` then executed `NodeExpandVolume(209715200)` (with `ne.pvcAlreadyUpdated == true`) and received `codes.InvalidArgument`. Because `node_expander.go:183-197` lacks `if !ne.pvcAlreadyUpdated` and `resize_util.go:276` sets `addResourceVersionCheck = false`, kubelet overwrote `allocatedResourceStatuses.storage` on the already-completed PVC:
   ```yaml
   status:
     accessModes:
     - ReadWriteMany
     allocatedResourceStatuses:
       storage: NodeResizeInfeasible
     allocatedResources:
       storage: 200Mi
     capacity:
       storage: 200Mi
     conditions:
     - lastProbeTime: null
       lastTransitionTime: "2026-12-02T17:33:23Z"
       message: 'failed to expand pvc with Expander.NodeExpand failed to expand the volume
         rpc error: code = InvalidArgument desc = injected node-local infeasible error
         on pvc-repro-worker'
       status: "True"
       type: NodeResizeError
     phase: Bound
   ```
5. `csi-resizer` saw the update and immediately dropped it forever (`spec == capacity`):
   ```text
   I1202 17:33:23.027018 1 controller.go:327] "Started PVC processing for resize controller" key="repro-f1/pvc-rwx"
   I1202 17:33:23.027699 1 controller.go:433] "Capacity of pv and pvc" PV="pvc-57620889-0e53-4bb4-94dc-a6721f6323cf" pvCapacity="200Mi" PVC="repro-f1/pvc-rwx" pvcCapacity="200Mi"
   I1202 17:33:23.028069 1 controller.go:375] "No need to resize PVC" PVC="repro-f1/pvc-rwx"
   ```
6. **Additional live discovery (10 Hz kubelet busy-loop)**: Because `DSOW(200Mi) > ASOW(100Mi)` remains true on `pvc-repro-worker` and `NodeExpander.runPreCheck()` returns `false` with `err == nil` (no exponential backoff in `operation_generator.go:1915`), kubelet retries `volume_fs_resize` (~10 live `GET PVC` calls/sec) indefinitely:
   ```text
   # t = 0s
   storage_operation_duration_seconds_count{migrated="false",operation_name="volume_fs_resize",status="success",volume_plugin="kubernetes.io/csi:rwx-repro.csi.k8s.io"} 467
   # t + 5s (+51 ops in 5s ≈ 10.2 ops/sec)
   storage_operation_duration_seconds_count{migrated="false",operation_name="volume_fs_resize",status="success",volume_plugin="kubernetes.io/csi:rwx-repro.csi.k8s.io"} 518
   ```

---

## 2. Finding #2 — CSI Capacity Round-Up: Quota Undercharge, `capacity < pvCap`, and 10 Hz Kubelet Busy-Loop

### 2a. `NodeExpansionRequired = false` (`repro-f2a/pvc-roundup-ctrlonly`)
Expanded `100Mi -> 200Mi`; transparent proxy over `hostpathplugin:v1.18.0` rounded `ControllerExpandVolume` to `300Mi` (`314572800` bytes) and returned `NodeExpansionRequired: false`:

```text
PVC: spec=200Mi capacity=300Mi allocatedResources=200Mi allocatedResourceStatuses=
PV:  capacity=300Mi
ResourceQuota: used.requests.storage=200Mi hard=500Mi
```

- `pvc.status.capacity` and `pv.spec.capacity` both report **`300Mi`**, while `pvc.status.allocatedResources` stays at **`200Mi`**.
- **`ResourceQuota` charges only `200Mi`** (permanently undercharged by `100Mi`).

### 2b. `NodeExpansionRequired = true` (`repro-f2b/pvc-roundup-node`)
Expanded `100Mi -> 200Mi`; proxy rounded `ControllerExpandVolume` to `300Mi` (`314572800` bytes) and returned `NodeExpansionRequired: true`:

```text
[proxy] ControllerExpandVolume vol=5d080c6b-ee76-11f1-9bc7-8e7daa2c1f66 req=209715200 -> rounded=314572800
[proxy] ControllerExpandVolume vol=5d080c6b-ee76-11f1-9bc7-8e7daa2c1f66 resp.CapacityBytes=314572800 resp.NodeExpansionRequired=true
[proxy] NodeExpandVolume vol=5d080c6b-ee76-11f1-9bc7-8e7daa2c1f66 reqBytes=209715200 ...

PVC: spec=200Mi capacity=200Mi allocatedResources=200Mi allocatedResourceStatuses=
PV:  capacity=300Mi
ResourceQuota: used.requests.storage=200Mi hard=500Mi
```

- Kubelet passed `allocatedResources` (`200Mi`) rather than `pv.spec.capacity` (`300Mi`) to `NodeExpandVolume`, leaving `pvc.status.capacity = 200Mi < pv.spec.capacity = 300Mi` and `ResourceQuota = 200Mi < 300Mi`.
- **Live 10 Hz kubelet busy-loop (affecting BOTH #2a and #2b!)**: Because `DSOW = pv.spec.capacity = 300Mi` and kubelet's `node_expander.go:135-140` calls `ASOW.MarkVolumeAsResized(newSize = allocatedResources = 200Mi)`, `DSOW(300Mi) > ASOW(200Mi)` remains true forever on **both** `repro-f2a` and `repro-f2b`:
  ```text
  # t = 0s (2 hostpath PVCs on pvc-repro-worker)
  storage_operation_duration_seconds_count{migrated="false",operation_name="volume_fs_resize",status="success",volume_plugin="kubernetes.io/csi:hostpath.csi.k8s.io"} 557
  # t + 5s (+102 ops in 5s ≈ 20.4 ops/sec = ~10.2 live GET PVC/sec per PVC!)
  storage_operation_duration_seconds_count{migrated="false",operation_name="volume_fs_resize",status="success",volume_plugin="kubernetes.io/csi:hostpath.csi.k8s.io"} 659
  ```

---

## 3. Upstream Report Summary

| Target Repo | Issue Title | Root Cause & Minimal Fix |
|---|---|---|
| `kubernetes/kubernetes` | `RWX PVC permanently stranded in NodeResizeInfeasible (and 10 Hz kubelet loop) when second node fails NodeExpandVolume` | Guard `MarkNodeExpansionInfeasible` / `MarkNodeExpansionFailedCondition` in `pkg/volume/util/operationexecutor/node_expander.go:183-197` with `if !ne.pvcAlreadyUpdated`, and enforce `resourceVersion` CAS in `MarkNodeExpansionInfeasible` (`pkg/volume/util/resize_util.go:276`). |
| `kubernetes-csi/external-resizer` | `ControllerExpandVolume capacity round-up leaves allocatedResources stale, causing ResourceQuota undercharge, capacity mismatch, and 10 Hz kubelet busy-loop` | Update `pvc.status.allocatedResources["storage"] = updatedSize` inside `markForPendingNodeExpansion` and `markOverallExpansionAsFinished` (`pkg/controller/resize_status.go:70-102, 163-197`) whenever `updatedSize > allocatedResources["storage"]`. |

---

## 4. Control Experiments for the Kubelet Busy-Loop

[repro/control-busy-loop.sh](../repro/control-busy-loop.sh) runs each case alone
on the same `kind` v1.34.11 cluster, lets it settle, and measures a 30 s window
with two independent counters: the kubelet's
`storage_operation_duration_seconds_count{operation_name="volume_fs_resize"}`
on the pod's node, and the API server's
`apiserver_request_total{resource="persistentvolumeclaims",subresource="",verb="GET"}`.
The script issues no PVC GETs inside a window. Every PVC is RWO and expands
`100Mi -> 200Mi` unless stated.

```bash
SETUP_ONLY=1 ./repro/run-all.sh
./repro/control-busy-loop.sh            # or CASES="C4 F1" ./repro/control-busy-loop.sh
```

| Case | Setup | PVC after settling | `volume_fs_resize` | `GET pvc` |
|---|---|---|---:|---:|
| B0 | idle cluster | — | +0 (0.0/s) | +0 (0.0/s) |
| C1 | rwx-repro driver, node expansion succeeds | `cap=200Mi`, status cleared | +0 (0.0/s) | +0 (0.0/s) |
| C2 | rwx-repro driver, single node, `NodeExpandVolume` → `InvalidArgument` | `cap=100Mi`, cycling Pending ↔ Infeasible | +1 (0.0/s) | +2 (0.1/s) |
| C3 | hostpath + proxy, **no round-up**, node expansion | `cap=200Mi`, `pv=200Mi`, status cleared | +0 (0.0/s) | +0 (0.0/s) |
| C4 | hostpath + proxy, round-up +100Mi, node expansion (**Finding #2b**) | `cap=200Mi`, `pv=300Mi` | +301 (10.0/s) | +301 (10.0/s) |
| C5 | hostpath + proxy, round-up +100Mi, controller-only (**Finding #2a**) | `cap=300Mi`, `pv=300Mi`, `alloc=200Mi` | +300 (10.0/s) | +300 (10.0/s) |
| F1 | **Finding #1**: RWX, `worker2` succeeds, then `worker` fails | `cap=200Mi`, `NodeResizeInfeasible` | +299 (10.0/s) | +298 (9.9/s) |

What the controls establish:

- **The loop is not normal background activity.** An idle cluster (B0) and
  successful expansions on both drivers (C1, C3) produce no operations and no
  PVC GETs.
- **Round-up is the cause in Finding #2.** C3 and C4 differ only in the proxy's
  round-up; without it the same driver settles, with it the kubelet issues one
  `volume_fs_resize` and one live `GET pvc` per reconcile tick (~100 ms),
  whether or not node expansion is required (C4, C5).
- **Each loop iteration is one API request.** In every looping case the two
  counters move together (≈ 1 GET per operation), so the cost is about
  10 GET/s per affected volume per node, indefinitely.
- **`NodeResizeInfeasible` by itself does not cause the loop; the RWX race
  does.** A genuine single-node failure (C2) never settles: the kubelet writes
  `NodeResizeInfeasible`, the resizer sees `spec > capacity` and calls
  `ControllerExpandVolume` again, the PVC returns to `NodeResizePending`, and
  the kubelet retries under its exponential backoff (attempts at
  18:17:52, :56, 18:18:01, :07, :15, :28, :48: 4–20 s apart and growing).
  That is about 0.1 GET/s. In Finding #1 the other node has already set
  `capacity == spec`, so the resizer drops the PVC, and the failed node's
  precheck returns `(false, nil)`: no error, so no backoff, and the loop runs
  at 10 Hz (F1).
- C2 also shows that a single-node infeasible failure is retried forever by
  both controllers under backoff, including a fresh `ControllerExpandVolume`
  each round. That is outside the findings, and may be intended.

---

## 5. Side Effect: the Loop Uses Up the Kubelet's API Rate Limit

[repro/control-rate-limit.sh](../repro/control-rate-limit.sh) puts N looping
volumes on `pvc-repro-worker` (hostpath + proxy, +100Mi round-up,
`NodeExpansionRequired=false`, all mounted by one pod), then measures over 30 s
the API server's `GET pvc` rate, the kubelet's client-go rate limiter
(`rest_client_rate_limiter_duration_seconds`), and the mean create → Ready
time of 5 pause pods on that node and on `pvc-repro-worker2` as a control.
The kubelet runs with the default `kubeAPIQPS=50`, `kubeAPIBurst=100`.

| Looping volumes | `GET pvc` at API server | Kubelet requests | Mean rate limiter wait | Pod start, looping node | Pod start, control node |
|---:|---:|---:|---:|---:|---:|
| 0 | 0.0/s | 0.0/s | 0 ms | 1.00 s | 0.90 s |
| 10 | 50.9/s | 50.9/s | 146 ms | 1.95 s | 1.06 s |
| 40 | 51.0/s | 51.0/s | 745 ms | 4.54 s | 1.06 s |

- **Load on the API server is capped.** Ten looping volumes would issue
  ~100 GET/s; the kubelet's client-side limit holds them at its 50 QPS. More
  volumes do not raise the rate.
- **The cap is paid for by the kubelet's own work on that node.** Every
  request the kubelet makes through its main client waits behind the loop,
  and the wait grows with the number of looping volumes (≈ N / 50 s: 146 ms
  at N=10, 745 ms at N=40). Pod startup on the node rose from 1.0 s to 2.0 s
  and 4.5 s, while the control node stayed at ~1.0 s.
- So a user who can resize PVCs on a rounding driver can slow the kubelet for
  every pod on the nodes where those volumes are mounted, including other
  tenants' pods. Not measured here: node heartbeats (which use a separate
  client) and larger N.
