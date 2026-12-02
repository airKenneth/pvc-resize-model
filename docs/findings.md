# Stage 3 Findings: Model-Checking KEP-1790 Under Field Perturbations

All Stage 3 runs check the **unmodified GA protocol** (`kubernetes v1.34.13` + `external-resizer v2.3.1`, `OldKubelet = FALSE`, all Stage 2 mutations disabled) in [spec/PVCResize.tla](../spec/PVCResize.tla).

## 1. Summary Matrix

| Config | Perturbation | States (Gen / Distinct) | Verdict | Finding |
|---|---|---:|---|---|
| `MC_S3_Restarts` | Controller & kubelet crash-restarts between writes (`MaxRestarts=2`) + stale caches | 846 / 374 | **PASS** | Safe & live across arbitrary restarts |
| `MC_S3_TransientCSI` | Transient CSI RPC timeouts (with/without backend or fs side effect) + restarts + in-flight shrink | 2,297 / 926 | **PASS** | Safe & live; `allocatedResources` protects quota even when timed-out RPC expanded backend |
| `MC_S3_NodeOnly_Faults` | Node-only driver (`trivialResizer`) + restarts + transient node timeouts + shrink recovery | 2,592 / 921 | **PASS** | Safe & live |
| `MC_S3_OfflineOnly` | Offline-only driver (`FailedPrecondition` while pod running) + restart + shrink recovery | 1,218 / 539 | **PASS** | Satisfies all 3 core invariants (see Note 3.1 on lost in-memory `finalErrorPVCs`) |
| `MC_S3_RWX_Clean` | Multi-node RWX (`n1`, `n2`), concurrent node expansion + in-flight shrink, no node errors | 5,143 / 1,744 | **PASS** | Safe & live once `K1` no-op patch RV behavior is modeled faithfully |
| `MC_S3_RWX_NodeInfeasible` | Multi-node RWX (`n1`, `n2`) + node-side infeasible error | 870 / 356 | **FAIL (`LivenessResizeCompletes`)** | **Finding 1 (Upstream bug candidate)**: PVC permanently stranded in `NodeResizeInfeasible` with `capacity == spec` |
| `MC_S3_CSIRoundUp_CtrlOnly` | CSI `ControllerExpandVolume` rounds up `updatedSize > requested` (`NodeExpansionRequired=FALSE`) | 24 / 20 | **FAIL (`QuotaNeverUndercharges`)** | **Finding 2a (Upstream bug candidate)**: Permanent quota undercharge (`QuotaCharged < capacity == backendSize`) |
| `MC_S3_CSIRoundUp_WithNode` | CSI `ControllerExpandVolume` rounds up `updatedSize > requested` (`NodeExpansionRequired=TRUE`) | 48 / 32 | **FAIL (`QuotaNeverUndercharges` + `LivenessResizeCompletes`)** | **Finding 2b (Upstream bug candidate)**: Quota undercharge + `capacity/fsSize < pvCap/backendSize` + **kubelet infinite `DSOW > ASOW` busy-loop** |
| `MC_S3_CSIRoundUp_CtrlOnly_Loop` | Same as `MC_S3_CSIRoundUp_CtrlOnly`, checked only against `KubeletQuiesces` (no quota or `allocatedResources` invariant) | 31 / 25 | **FAIL (`KubeletQuiesces`)** | Finding 2 without the quota argument: `DSOW = pvCap = 3 > ASOW = 2` forever (kubelet busy-loop) |
| `MC_S3_CSIRoundUp_WithNode_Loop` | Same as `MC_S3_CSIRoundUp_WithNode`, checked only against `KubeletQuiesces` | 69 / 43 | **FAIL (`KubeletQuiesces`)** | Same busy-loop with node expansion required |

---

## 2. Detailed Findings (Upstream Bug Candidates for Stage 4)

### Finding 1 — RWX Node Expansion Failure Permanently Strands PVC in `NodeResizeInfeasible`

- **Config**: [spec/MC_S3_RWX_NodeInfeasible.cfg](../spec/MC_S3_RWX_NodeInfeasible.cfg)
- **Property violated**: `LivenessResizeCompletes` (16-state counterexample, Stuttering at State 16)
- **Upstream source locations (`kubernetes v1.34.13` & `external-resizer v2.3.1`)**:
  1. `pkg/volume/util/resize_util.go:263-287` (`MarkNodeExpansionInfeasible`): passes `addResourceVersionCheck = false` to `createPVCPatch`.
  2. `pkg/volume/util/operationexecutor/node_expander.go:183-197`: unlike `MarkNodeExpansionInProgress` (line 151) and `MarkNodeExpansionFinishedWithRecovery` (line 218), **`MarkNodeExpansionInfeasible` is NOT guarded by `if !ne.pvcAlreadyUpdated`**.
  3. `external-resizer/pkg/controller/controller.go:384-395` (`pvcNeedResize`): returns `requestSize.Cmp(actualSize) > 0`, ignoring any PVC whose `status.capacity >= spec.resources.requests`.

#### Counterexample Trace (TLC States 10–16)
1. `external-resizer` expands backend & PV `1 -> 2`, sets `allocated=2`, `resizeStatus="NodeResizePending"`.
2. Both `n1` and `n2` sync `DSOW = 2` and start `NodeExpandVolume(2)` concurrently (`n1` transitions `NodeResizePending -> NodeResizeInProgress`; `n2` sees `NodeResizeInProgress` and also enters `NodeExpand`).
3. `n2` succeeds (`fsSize[n2] = 2`) and executes `K3` (`MarkNodeExpansionFinishedWithRecovery`): sets **`pvc.status.capacity = 2`**, **deletes `allocatedResourceStatuses["storage"]` (`"None"`)**, advances `ASOW[n2] = 2`.
4. `n1`'s `NodeExpandVolume` returns an infeasible error (e.g., `InvalidArgument` / `OutOfRange` / `NotFound` from a node-local mount/FS issue). `n1` executes `K2a` (`MarkNodeExpansionInfeasible`, **`addResourceVersionCheck = false`**).
5. Because `K2a` omits `resourceVersion` CAS, it **succeeds despite `n2`'s update** and overwrites `allocatedResourceStatuses["storage"] = "NodeResizeInfeasible"` onto a PVC that already has **`status.capacity = 2 == spec = 2`**.
6. `external-resizer` syncs the PVC, evaluates `pvcNeedResize` (`2 > 2` = `false`), and **never reconciles the PVC again**.
7. On `n1`, `DSOW(2) > ASOW(1)`, so kubelet retries `NodeExpander.runPreCheck()`: `resizeStatus == "NodeResizeInfeasible"` causes `runPreCheck()` to return `false`. Even if the local node issue is fixed, **`n1` never retries `NodeExpandVolume`**, `fsSize[n1]` remains `1 < backendSize(2)`, and `NodeResizeInfeasible` stays on the PVC permanently until manual admin intervention or another PVC resize.

*(Sequential variant)*: Even without concurrent races, if `n2` finishes first (`capacity = 2`, `resizeStatus = ""`), `n1` later enters `NodeExpander` with `ne.pvcAlreadyUpdated = true` (`node_expander.go:110-114`), skips `K1`, calls `NodeExpandVolume`, hits an infeasible error, and still calls `MarkNodeExpansionInfeasible` at line 187 because the `!ne.pvcAlreadyUpdated` guard is missing.

#### Suggested Upstream Fix
1. In `node_expander.go:183-197`, guard `MarkNodeExpansionInfeasible` / `MarkNodeExpansionFailedCondition` with `if !ne.pvcAlreadyUpdated` (or never write `NodeResizeInfeasible` when another RWX node already updated `status.capacity`).
2. Use `addResourceVersionCheck = true` (or reject writing `NodeResizeInfeasible` when live `pvc.Status.Capacity >= newSize`) in `MarkNodeExpansionInfeasible` (`resize_util.go:276`), so a lagging RWX node cannot overwrite a completed expansion.

---

### Finding 2 — CSI Capacity Round-Up Causes Permanent Quota Undercharge & Kubelet Infinite Reconcile Loop

- **Configs**:
  - [spec/MC_S3_CSIRoundUp_CtrlOnly.cfg](../spec/MC_S3_CSIRoundUp_CtrlOnly.cfg) (`NodeExpansionRequired = FALSE`)
  - [spec/MC_S3_CSIRoundUp_WithNode.cfg](../spec/MC_S3_CSIRoundUp_WithNode.cfg) (`NodeExpansionRequired = TRUE`)
- **Properties violated**:
  - `QuotaNeverUndercharges` (both configs)
  - `LivenessResizeCompletes` (`MC_S3_CSIRoundUp_WithNode`)
- **Upstream source locations (`external-resizer v2.3.1` & `kubernetes v1.34.13`)**:
  1. `external-resizer/pkg/controller/expand_and_recover.go:279-289`: calls `updatePVCapacity(pv, oldSize, updatedSize, ...)` with CSI's returned `updatedSize`, then calls `markForPendingNodeExpansion(pvc)` (doesn't even pass `updatedSize`!) or `markOverallExpansionAsFinished(pvc, updatedSize)`.
  2. `external-resizer/pkg/controller/resize_status.go:70-102, 163-197`: **neither function updates `pvc.status.allocatedResources["storage"]` to `updatedSize`**.
  3. `kubernetes/pkg/volume/util/operationexecutor/operation_generator.go:2057`: kubelet sets `newSize := pvc.Status.AllocatedResources[v1.ResourceStorage]` (ignoring `pv.Spec.Capacity`), passes `newSize` to `NodeExpandVolume`, writes `pvc.Status.Capacity = newSize`, and marks `ASOW = newSize`.
  4. `kubernetes/pkg/kubelet/volumemanager/populator/desired_state_of_world_populator.go:367-369`: sets `DSOW.persistentVolumeSize = pv.Spec.Capacity` (`updatedSize`).
  5. `kubernetes/pkg/kubelet/volumemanager/cache/actual_state_of_world.go:990`: triggers `ExpandInUseVolume` whenever `DSOW > ASOW`.

#### Counterexample Trace (`MC_S3_CSIRoundUp_WithNode`, TLC States 1–13)
1. User requests `spec = 2` (e.g., `10.1Gi` on a driver with `1Gi` allocation granularity).
2. `external-resizer` writes `allocatedResources = 2` (`E1`), calls CSI `ControllerExpandVolume(2)`.
3. CSI driver rounds up and returns `capacity_bytes = 3` (`11Gi`), `backendSize = 3`.
4. `external-resizer` writes `pv.spec.capacity = 3` (`E3`) and `resizeStatus = "NodeResizePending"` (`E4a`), **leaving `allocatedResources = 2`**.
5. Kubelet populator sets `DSOW = pv.spec.capacity = 3`.
6. Kubelet `nodeExpandVolume` reads `newSize = pvc.status.allocatedResources = 2` (NOT `3`), calls `NodeExpandVolume(2)` (`fsSize = 2`), updates `pvc.status.capacity = 2`, clears `resizeStatus`, and sets `ASOW = 2`.
7. **Permanent broken state (State 12–13)**:
   - **Quota undercharged**: `QuotaCharged = max(spec=2, allocated=2) = 2 < backendSize = 3`.
   - **Capacity & filesystem out of sync**: `pvc.status.capacity = 2 < pv.spec.capacity = 3 = backendSize`, and `fsSize = 2 < backendSize = 3`.
   - **Kubelet infinite reconciler busy-loop**: `DSOW(3) > ASOW(2)` remains true forever. Every ~100ms reconciler tick invokes `ExpandInUseVolume` → live `GET PVC` against `kube-apiserver` → `pvcAlreadyUpdated = true` → returns `(true, 2, nil)` → `MarkVolumeAsResized(2)` (still `< 3`) → repeats indefinitely!

*(Controller-only variant, `MC_S3_CSIRoundUp_CtrlOnly`)*: `markOverallExpansionAsFinished` writes `pvc.status.capacity = 3`, deletes `allocatedResourceStatuses`, and leaves `allocatedResources = 2` — permanently violating `QuotaCharged >= pvc.status.capacity` (`2 < 3`) and `allocatedResources >= capacity`.

#### Suggested Upstream Fix
In `external-resizer`: when `ControllerExpandVolume` returns `updatedSize > allocatedResources["storage"]`, update `pvc.status.allocatedResources["storage"] = updatedSize` inside the same `markForPendingNodeExpansion` / `markOverallExpansionAsFinished` `/status` patch. *(Note: also verify interaction with `RequiresQuotaReplenish` in quota admission if namespace quota is tight — H3.)*

---

## 3. Notable Non-Violations & Modeling Refinements

### 3.1 Offline-Only Restart (`MC_S3_OfflineOnly`) — Lost In-Memory `finalErrorPVCs`
- All three core KEP-1790 invariants (`QuotaNeverUndercharges`, `NoShrinkBelowActual`, `LivenessResizeCompletes`) **hold** across `FailedPrecondition` + controller restart + user shrink.
- **Secondary UX/cost surprise (H4)**: If an offline-only driver fails `1 -> 3` with `FailedPrecondition`, `external-resizer` records the final error only in memory (`finalErrorPVCs`) and leaves `resizeStatus = ControllerResizeInProgress`. If the user shrinks `3 -> 2` to cancel `3`, and `external-resizer` restarts before the pod stops, `finalErrorPVCs` is lost; once the pod stops, `external-resizer` expands the volume to the cancelled size `3` instead of `2`.

### 3.2 Modeling Refinement Discovered by TLC (`K1` No-Op Patch Semantics)
- Our first run of `MC_S3_RWX_Clean` flagged a livelock where `n1` and `n2` invalidated each other's `resourceVersion` when both called `MarkNodeExpansionInProgress` (`K1`).
- Checking `pkg/volume/util/resize_util.go:314-368` confirmed that `MarkNodeExpansionInProgress` only modifies `allocatedResourceStatuses["storage"]`; when the status is already `NodeResizeInProgress`, `CreateTwoWayMergePatch` produces an empty diff `{}` and `kube-apiserver` does **not** bump `resourceVersion`.
- Updating `KubeletStart(n)` to match this exact no-op semantics eliminated the spurious livelock (`MC_S3_RWX_Clean` passes across all 1,744 distinct states) and isolated the genuine RWX bug in `MC_S3_RWX_NodeInfeasible`.

---

## 4. Stage 4 Reproduction Targets (`kind` + `csi-driver-host-path`)

Both Finding 1 and Finding 2 are straightforward to reproduce against a live `kind` cluster running Kubernetes `v1.34` + `csi-driver-host-path` with a lightweight CSI gRPC proxy:
1. **Finding 1 (RWX `NodeResizeInfeasible` stranding)**: 2-node `kind` cluster, RWX PVC mounted by pods on both nodes; proxy lets `NodeExpandVolume` succeed on `node-2` and returns `codes.InvalidArgument` on `node-1` (either after `node-2` finishes, or concurrently). Observe `pvc.status.capacity == spec` with `allocatedResourceStatuses.storage == NodeResizeInfeasible` stuck permanently.
2. **Finding 2 (CSI round-up)**: Single-node `kind` cluster; proxy intercepts `ControllerExpandVolume(req=2Gi)` and returns `capacity_bytes=3Gi` (`node_expansion_required=true` and `false`). Observe:
   - `allocatedResources.storage == 2Gi` vs `pv.spec.capacity == 3Gi`,
   - `ResourceQuota` `used.requests.storage == 2Gi` while volume/capacity is `3Gi`,
   - With `node_expansion_required=true`: kubelet logs / apiserver audit showing continuous `GET PVC` / `ExpandInUseVolume` loop while `pvc.status.capacity` remains stuck at `2Gi`.

## 5. Kubelet Quiescence (`KubeletQuiesces`), added after Stage 4

Stage 4 measured the most serious effect of Findings 1 and 2 in a live
cluster, a kubelet loop of ~10 PVC GETs per second per volume
([repro-evidence.md §4](repro-evidence.md)), but no property of the model
described it: the round-up configs were caught only by `QuotaNeverUndercharges`
and the `allocatedResources >= capacity` clause of `NoShrinkBelowActual`.
`KubeletQuiesces` closes that gap:

```tla
KubeletQuiesces ==
    <>[] ((podRunning /\ pvc.spec <= MaxFeasibleSize) =>
            \A n \in Nodes : kubeletDSOWSize[n] <= kubeletASOWSize[n])
```

It is checked in every config. All configs that passed still pass, including
the node-only ones once the property is limited to feasible requests (an
infeasible request legitimately keeps the kubelet retrying, under backoff).
`MC_S3_RWX_NodeInfeasible` still fails, and the two `_Loop` configs show that
CSI round-up alone, with no quota or `allocatedResources` invariant checked,
leaves `DSOW = pv.spec.capacity > ASOW` forever.

The model does not distinguish a retry under backoff from a hot loop; a
violation means the kubelet never settles, and the live repro measures the
rate (10 Hz for Findings 1 and 2, ~0.1 Hz for a genuine single-node failure).

Model checking uses tla2tools v1.7.4 (TLC 2.19 of 08 August 2024), pinned by
sha256 in [scripts/run-tlc.sh](../scripts/run-tlc.sh).
