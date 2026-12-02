# Stage 0: KEP-1790 Source State Machine & Prior Art

This document records the concrete protocol extracted directly from upstream source code (not secondary prose), mapping every write to `pvc.status.allocatedResources`, `pvc.status.allocatedResourceStatuses`, `pvc.status.capacity`, and `pv.spec.capacity`, along with the cache or API read each decision depends on.

## 1. Pinned Upstream Sources

| Component | Repository | Pinned Ref | Key Files Inspected |
|---|---|---|---|
| KEP-1790 | `kubernetes/enhancements` | `104cdd3a41b3` | `keps/sig-storage/1790-recover-resize-failure/README.md` |
| Kubernetes (GA baseline) | `kubernetes/kubernetes` | `v1.34.13` | `staging/src/k8s.io/api/core/v1/types.go`, `pkg/apis/core/validation/validation.go`, `pkg/registry/core/persistentvolumeclaim/strategy.go`, `pkg/quota/v1/evaluator/core/persistent_volume_claims.go`, `pkg/volume/util/resize_util.go`, `pkg/volume/util/operationexecutor/operation_generator.go`, `pkg/volume/util/operationexecutor/node_expander.go`, `pkg/kubelet/volumemanager/reconciler/reconciler_common.go`, `pkg/kubelet/volumemanager/populator/desired_state_of_world_populator.go`, `pkg/kubelet/volumemanager/cache/actual_state_of_world.go` |
| Kubernetes (old kubelet / version-skew baseline) | `kubernetes/kubernetes` | `v1.31.0`, `v1.32.0` | `pkg/volume/util/resize_util.go`, `pkg/volume/util/operationexecutor/operation_generator.go`, `pkg/volume/util/operationexecutor/node_expander.go` |
| External Resizer | `kubernetes-csi/external-resizer` | `v2.3.1` (`9bb6e4a2d15d`) | `pkg/controller/controller.go`, `pkg/controller/expand_and_recover.go`, `pkg/controller/resize_status.go`, `pkg/util/util.go`, `pkg/resizer/csi_resizer.go`, `pkg/resizer/trivial_resizer.go` |

---

## 2. Confirmed API Types (and Drift from KEP / Docstrings)

Confirmed from `staging/src/k8s.io/api/core/v1/types.go` (`v1.34.13`) and `pkg/apis/core/validation/validation.go`:

### Fields on `PersistentVolumeClaimStatus`
- `Capacity ResourceList` (`json:"capacity,omitempty"`, `types.go:770`)
- `Conditions []PersistentVolumeClaimCondition` (`json:"conditions,omitempty"`, `types.go:778`)
- `AllocatedResources ResourceList` (`json:"allocatedResources,omitempty"`, `types.go:803`)
- `AllocatedResourceStatuses map[ResourceName]ClaimResourceStatus` (`json:"allocatedResourceStatuses,omitempty"`, `types.go:846`)

### Exact `ClaimResourceStatus` Enum (`types.go:680-699`, `validation.go:2591-2595`)
1. `""` **is NOT a valid map value** — clearing status MUST delete the `"storage"` key from `AllocatedResourceStatuses` (setting the map to `nil` when empty). Writing `"storage": ""` is rejected by `ValidatePersistentVolumeClaimStatusUpdate` (`validation.go:2619`).
2. `"ControllerResizeInProgress"` (`PersistentVolumeClaimControllerResizeInProgress`)
3. `"ControllerResizeInfeasible"` (`PersistentVolumeClaimControllerResizeInfeasible`)
4. `"NodeResizePending"` (`PersistentVolumeClaimNodeResizePending`)
5. `"NodeResizeInProgress"` (`PersistentVolumeClaimNodeResizeInProgress`)
6. `"NodeResizeInfeasible"` (`PersistentVolumeClaimNodeResizeInfeasible`)

### Resize-Related `PersistentVolumeClaimConditionType` (`types.go:660-668`)
- `"Resizing"` (`PersistentVolumeClaimResizing`)
- `"FileSystemResizePending"` (`PersistentVolumeClaimFileSystemResizePending`)
- `"ControllerResizeError"` (`PersistentVolumeClaimControllerResizeError`)
- `"NodeResizeError"` (`PersistentVolumeClaimNodeResizeError`)

### Spec vs. Prose Drift Confirmed
- **Field name**: KEP-1790 README calls it `AllocatedResourceStatus` (singular); the actual API field is `AllocatedResourceStatuses` (plural).
- **Infeasible status names**: Both KEP-1790 README and even the docstring comment on `PersistentVolumeClaimStatus.AllocatedResourceStatuses` (`types.go:819-834`) still refer to `ControllerResizeFailed` / `NodeResizeFailed`; the actual compiled enum values validated by the API server are `ControllerResizeInfeasible` and `NodeResizeInfeasible`.
- **Empty status representation**: KEP-1790 prose mentions setting `""` on completion; actual validation forbids `""` and requires key deletion (`delete(map, "storage")`).

---

## 3. API Server Semantics: Strategy, Validation & Quota Admission

### 3.1 Main PVC Update (`PUT` / `PATCH` on PVC)
- **Strategy** (`strategy.go:101-104`): `PrepareForUpdate` resets `newPvc.Status = oldPvc.Status` (users cannot touch `status`).
- **Validation** (`validation.go:2495-2522`):
  - `spec.resources.requests["storage"]` is mutable only when `pvc.Status.Phase == ClaimBound`.
  - When `newSize < oldSize` (user shrink) and `EnableRecoverFromExpansionFailure` is active (true in GA, or whenever `oldPvc` already has `AllocatedResources`/`AllocatedResourceStatuses`, `validation.go:2284-2287`):
    - **Allowed iff `newSize > oldPvc.Status.Capacity["storage"]`** (`newSize.Cmp(statusSize) <= 0` is forbidden, `validation.go:2518`).
    - **Crucially, API validation does NOT check `allocatedResourceStatuses` or `allocatedResources`.** A user can shrink `spec` while `ControllerResizeInProgress`, `NodeResizePending`, or `NodeResizeInProgress` is active, as long as `newSize > status.capacity`.

### 3.2 Status Subresource Update (`PATCH /status`)
- **Strategy** (`strategy.go:157-162`): `StatusStrategy.PrepareForUpdate` resets `newPVC.Spec = oldPVC.Spec`, **but does NOT reset `ObjectMeta.Annotations`**. This is why `external-resizer` mutates `volume.kubernetes.io/node-expansion-not-required` inside its `/status` patches.
- **Validation** (`validation.go:2598-2640`):
  - Requires `ResourceVersion != ""` on the merged object, valid non-negative quantities, and membership in `resizeStatusSet`.
  - **Enforces NO state-machine transition rules** and **NO monotonicity constraint** between `capacity`, `allocatedResources`, and `spec`.
- **Patch semantics**: All controllers use `StrategicMergePatch` on `/status`. Optimistic concurrency (`409 Conflict`) is enforced **only** when the caller explicitly injects `metadata.resourceVersion` into the patch payload (`addResourceVersionCheck = true`).

### 3.3 ResourceQuota Accounting (`persistent_volume_claims.go`)
- **Storage usage formula** (`getStorageUsage`, lines 218-247):
  $$\text{usage}(\text{pvc}) = \max\Big(\lceil\text{spec.resources.requests["storage"]}\rceil,\; \lceil\text{status.allocatedResources["storage"]}\rceil\Big)$$
  where $\lceil \cdot \rceil$ rounds fractional byte quantities up to whole bytes (`RoundUp(0)`). When `allocatedResources` is empty/unset, only `spec` is charged.
- **Admission hooks** (`Handles`, lines 96-111; `RequiresQuotaReplenish`, lines 276-290):
  - Runs on PVC `Create` and main `Update` (`subresource == ""`).
  - **Also runs on `subresource == "status"` updates** whenever `RequiresQuotaReplenish(pvc, oldPVC)` is true.
  - Note: line 278 writes `oldPVC.Status.AllocatedResources.Storage() != pvc.Status.AllocatedResources.Storage()`, which compares `*resource.Quantity` pointers (allocated freshly on each call), so `RequiresQuotaReplenish` evaluates `true` on PVC `/status` updates whenever the feature gate is enabled. Thus `/status` patches that raise `allocatedResources` are subject to quota admission, and patches that lower it trigger quota replenishment.

---

## 4. State Machine of `allocatedResourceStatuses["storage"]`

```mermaid
stateDiagram-v2
    [*] --> Absent: PVC bound (initial)

    Absent --> ControllerResizeInProgress: E1 external-resizer starts expand (CAS=true, sets allocatedResources=newSize)
    ControllerResizeInProgress --> ControllerResizeInfeasible: E2a CSI final+infeasible error (CAS=false)
    ControllerResizeInProgress --> ControllerResizeInProgress: E2b CSI final non-infeasible error (CAS=false, adds finalErrorPVCs in-mem)
    ControllerResizeInProgress --> ControllerResizeInProgress: CSI transient error (no write, clears finalErrorPVCs)

    ControllerResizeInfeasible --> ControllerResizeInProgress: E1 user changes spec so newSize != allocated (CAS=true, updates allocatedResources=newSize)
    ControllerResizeInfeasible --> ControllerResizeInfeasible: E1 retry with newSize == allocated (updateStatus=false, after slowSet)

    ControllerResizeInProgress --> NodeResizePending: E3(PV) then E4a CSI success & fsResizeRequired=true (CAS=true)
    ControllerResizeInProgress --> Absent: E3(PV) then E4b CSI success & fsResizeRequired=false (CAS=true, sets capacity=updatedSize)
    ControllerResizeInfeasible --> NodeResizePending: E3(PV) then E4a retry succeeds & fsResizeRequired=true (CAS=true)
    ControllerResizeInfeasible --> Absent: E3(PV) then E4b retry succeeds & fsResizeRequired=false (CAS=true)

    NodeResizePending --> NodeResizeInProgress: K1 kubelet starts NodeExpandVolume (CAS=true)
    NodeResizeInProgress --> NodeResizeInfeasible: K2a NodeExpand final+(infeasible or user edited spec after prior final err) (CAS=false)
    NodeResizeInProgress --> NodeResizeInProgress: K2b NodeExpand final non-infeasible (1st time or spec unchanged) (CAS=false, marks ASOW)
    NodeResizeInProgress --> Absent: K3 NodeExpand succeeds (CAS=true, sets capacity=allocatedResources)
    NodeResizePending --> NodeResizePending: Old kubelet (v1.31, gate=false) sets capacity but skips deleting status [BUG #131402]

    NodeResizeInfeasible --> ControllerResizeInProgress: E1 resizer recovers (newSize != allocated, e.g. node-only driver after shrink) (CAS=true)
    NodeResizeInfeasible --> NodeResizePending: E1(updateStatus=false) + E3(PV) + E4a resizer retries same allocatedSize & succeeds (CAS=true)
    NodeResizeInfeasible --> Absent: E1(updateStatus=false) + E3(PV) + E4b resizer retries & fsResizeRequired=false (CAS=true)

    Absent --> NodeResizeInfeasible: K2a RWX 2nd node (pvcAlreadyUpdated=true) hits infeasible error without !pvcAlreadyUpdated guard [H1]
```

---

## 5. Complete Write Inventory & Cache Dependencies

### 5.1 Read / Cache Model per Actor

| Actor | State Read | Freshness / Cache Source | Ephemeral In-Memory State (Lost on Restart) |
|---|---|---|---|
| **User** | `pvc` | Client read (may be stale); API server validates against live etcd `oldPvc` | None |
| **API Server (Validation & Quota)** | Live `oldPvc` (etcd) + ResourceQuota usage cache | Authoritative etcd for `oldPvc`; quota controller recalculates periodically from informer | Quota admission cache (short-lived) |
| **`external-resizer`** | `pvc` (`ctrl.claims`), `pv` (`ctrl.volumes`), `pods` (`ctrl.usedPVCs`) | **PVC Informer cache** & **PV Informer cache** (`controller.go:334,354`). Note: NO PV event handler enqueues PVCs; `updatePVC` enqueues only on `spec` change, resizer annotation change, resync (`oldRV == newRV`), `status.capacity` increase, or `allocatedResourceStatuses` change (`controller.go:185-255`). Immediately updates local store after its own successful patches (`ctrl.claims.Update` / `ctrl.volumes.Update`). | `finalErrorPVCs` (`sets.Set[string]`), `slowSet`, `usedPVCs` in-use error map |
| **`kubelet` (Populator + Reconciler)** | Trigger: `DSOW` vs `ASOW` | `desiredStateOfWorldPopulator` periodically does **live API `Get`** of PVC & PV (`desired_state_of_world_populator.go:526,567`) only when pod is reprocessed (`processedPods` map), caching `pv.Spec.Capacity` in `DSOW.persistentVolumeSize` and initializing `ASOW.persistentVolumeSize` from `pvc.Status.Capacity`. | `DSOW.persistentVolumeSize`, `ASOW.persistentVolumeSize`, `ASOW.volumeInUseErrorForExpansion`, `ASOW.volumeFailedExpansionWithFinalError` |
| **`kubelet` (`NodeExpander`)** | Execution: `pvc` (live `Get`), `pv` (from DSOW `VolumeSpec`) | **Live API `Get` of PVC** right before `NodeExpander.runPreCheck()` (`operation_generator.go:1960,2032`). Reads `pv` from cached `volumeToMount.VolumeSpec.PersistentVolume`. Target `newSize` is taken from `pvc.Status.AllocatedResources["storage"]` (recovery path) or `pv.Spec.Capacity["storage"]` (legacy path). | `ASOW` flags above |

### 5.2 `external-resizer` Target Size (`newSize`) Decision Table (`expand_and_recover.go:68-154`)

Precondition: `pvcNeedResize(pvc)` (`Phase == Bound && VolumeName != "" && spec > status.capacity`, `controller.go:384-395`) and `pvCanBeExpanded(pv, pvc)`.

| Cached `pv.spec.capacity` vs `pvc.spec` | Cached `allocatedResourceStatuses["storage"]` | Condition | Chosen `newSize` / Action |
|---|---|---|---|
| `pvSize < spec` | `NodeResizeInfeasible` | `allocated != nil` | `newSize = allocated` (else `spec`) |
| `pvSize < spec` | `NodeResizePending`, `NodeResizeInProgress` | `newSize = allocated` (if non-nil); if `pvSize >= newSize` | **Return no-op** (wait for kubelet) |
| `pvSize < spec` | `NodeResizePending`, `NodeResizeInProgress` | `pvSize < newSize` | Continue with `newSize = allocated` |
| `pvSize < spec` | `ControllerResizeInProgress` | `hasFinalError(pvcKey)` (in-memory!) | `newSize = spec` (recovery) |
| `pvSize < spec` | `ControllerResizeInProgress` | `!hasFinalError(pvcKey) && allocated != nil` | `newSize = allocated` |
| `pvSize < spec` | absent (`""`), `ControllerResizeInfeasible` | — | `newSize = spec` |
| `pvSize >= spec` | `NodeResizePending`, `NodeResizeInProgress` | — | **Return no-op** |
| `pvSize >= spec` | `NodeResizeInfeasible` | `DriverSupportsControlPlaneExpansion() && allocated != nil` | `newSize = allocated` (cannot shrink after controller expanded) |
| `pvSize >= spec` | `NodeResizeInfeasible` | Node-only driver (`trivialResizer`) | `newSize = spec` (recovery allowed!) |
| `pvSize >= spec` | `ControllerResizeInProgress`, `ControllerResizeInfeasible` | `allocated != nil` | `newSize = allocated` |
| `pvSize >= spec` | absent (`""`) | `allocated != nil` | `newSize = allocated` |
| `pvSize >= spec` | absent (`""`) | `allocated == nil && HasFileSystemResizePending` | **Return no-op** (old API server compat) |
| `pvSize >= spec` | absent (`""`) | `allocated == nil && !HasFileSystemResizePending` | `newSize = spec` |

**`updateStatus` optimization (`expand_and_recover.go:157-166`)**:
- If `allocated != nil && allocated == newSize`:
  - If `pvcKey` in `slowSet` → return `DelayRetryError` (do not call CSI).
  - Else set `updateStatus = false`: Write `E1` does **not** overwrite `allocatedResourceStatuses["storage"]` to `ControllerResizeInProgress` and keeps old resize conditions.

### 5.3 Every Write Operation

| ID | Writer & Function | Source Ref | Target & Patch Type | RV CAS? | Decision Cache | Fields Written |
|---|---|---|---|---|---|---|
| **U1** | User (PVC spec update) | `validation.go:2464-2522` | `PVC` main object (`Update`/`Patch`) | Optional (PUT yes; MergePatch no) | Client view; validated against live etcd | `spec.resources.requests["storage"] = req` (shrink requires `req > status.capacity`; subject to Quota Admission) |
| **E1** | `external-resizer` `markControllerResizeInProgress` | `resize_status.go:31-67` | `PVC /status` SMP | **Yes (`true`)** | PVC + PV Informer caches + in-mem `finalErrorPVCs`/`slowSet` | `allocatedResources["storage"] = newSize`; if `updateStatus`: `allocatedResourceStatuses["storage"] = ControllerResizeInProgress` & conditions=`[Resizing]`; else keep `allocatedResourceStatuses` & merge `Resizing`; remove `node-expansion-not-required` annotation |
| **E2a** | `external-resizer` `markControllerExpansionInfeasible` | `resize_status.go:104-132` | `PVC /status` SMP | **No (`false`)** | `pvc` returned by E1 + CSI gRPC error (`InvalidArgument`, `OutOfRange`, `NotFound`) | `allocatedResourceStatuses["storage"] = ControllerResizeInfeasible`; merge `ControllerResizeError` (keep old resize conditions). Also records `finalErrorPVCs.Insert(key)`. |
| **E2b** | `external-resizer` `markControllerExpansionFailedCondition` | `resize_status.go:134-161` | `PVC /status` SMP | **No (`false`)** | `pvc` returned by E1 + CSI final non-infeasible error (e.g. `FailedPrecondition`, `Internal`, `PermissionDenied`) | Merge `ControllerResizeError` only (**`allocatedResourceStatuses` unchanged**). Records `finalErrorPVCs.Insert(key)`, `slowSet.Remove(key)`, and if `FailedPrecondition`, `usedPVCs.addPVCWithInUseError`. |
| **E3** | `external-resizer` `updatePVCapacity` | `controller.go:450-474,496-510` | `PV` main object SMP | **No** | PV Informer cache + CSI `updatedSize` | `pv.spec.capacity["storage"] = updatedSize` (+ optional `pre-resize-capacity` annotation). **Separate write before E4a/E4b.** |
| **E4a** | `external-resizer` `markForPendingNodeExpansion` | `resize_status.go:70-102` | `PVC /status` SMP | **Yes (`true`)** | `pvc` returned by E1 + CSI `fsResizeRequired == true` | `allocatedResourceStatuses["storage"] = NodeResizePending`; merge `FileSystemResizePending` (keep old resize conditions); remove `node-expansion-not-required` annotation. (`allocatedResources` NOT updated even if `updatedSize != newSize`.) |
| **E4b** | `external-resizer` `markOverallExpansionAsFinished` | `resize_status.go:163-197` | `PVC /status` SMP | **Yes (`true`)** | `pvc` returned by E1 + CSI `fsResizeRequired == false` + `updatedSize` | `status.capacity["storage"] = updatedSize`; **delete `allocatedResourceStatuses["storage"]`** (`nil` if empty); clear all resize conditions; add `node-expansion-not-required = "true"` annotation. (**`allocatedResources` NOT updated to `updatedSize`!**) |
| **K1** | `kubelet` `MarkNodeExpansionInProgress` | `node_expander.go:151-160`, `resize_util.go:314-319` | `PVC /status` SMP | **Yes (`true`)** | Live `Get` of PVC (`operation_generator.go:1960,2032`); skipped if `pvcAlreadyUpdated` | `allocatedResourceStatuses["storage"] = NodeResizeInProgress` |
| **K2a** | `kubelet` `MarkNodeExpansionInfeasible` | `node_expander.go:183-190`, `resize_util.go:263-287` | `PVC /status` SMP | **No (`false`)** | `pvc` from K1 (or live `Get` if `pvcAlreadyUpdated`) + ASOW `finalError` flag + CSI final error (`IsInfeasibleError` OR `(spec != newSize && priorFinalErr)`) | `allocatedResourceStatuses["storage"] = NodeResizeInfeasible`; merge `NodeResizeError` (keep old resize conditions). **Not guarded by `!pvcAlreadyUpdated`!** |
| **K2b** | `kubelet` `MarkNodeExpansionFailedCondition` | `node_expander.go:192-196`, `resize_util.go:289-311` | `PVC /status` SMP | **No (`false`)** | Same as K2a when final, non-infeasible, and `!markExpansionInfeasibleOnFailure` | Merge `NodeResizeError` only (**`allocatedResourceStatuses` unchanged**). Sets ASOW `MarkVolumeExpansionFailedWithFinalError`. |
| **K3** | `kubelet` `MarkNodeExpansionFinishedWithRecovery` | `node_expander.go:218-226`, `resize_util.go:240-259` | `PVC /status` SMP | **Yes (`true`)** | `pvc` from K1 + `newSize = pvc.Status.AllocatedResources["storage"]` (CSI return size ignored); skipped if `pvcAlreadyUpdated` | `status.capacity["storage"] = newSize`; **delete `allocatedResourceStatuses["storage"]`** (`nil` if empty); clear all resize conditions. Updates ASOW `MarkVolumeAsResized(newSize)`. |
| **K3-old** | Old `kubelet` (`v1.31.0`, gate=`false`) `MarkFSResizeFinished` | `v1.31.0/operation_generator.go:2089,2150`, `v1.31.0/resize_util.go:215-237` | `PVC /status` SMP | **Yes (`true`)** | Live `Get` of PVC + `pv.Spec.Capacity` from DSOW | `status.capacity["storage"] = pvSpecCap`; clear all resize conditions; **skips deleting `allocatedResourceStatuses["storage"]`** because `RecoverVolumeExpansionFailure` gate is false. |

### 5.4 CSI Error Classification (`external-resizer/pkg/util/util.go:242-286`)
- **Non-final (transient / uncertain — backend may have resized)**: `Canceled`, `DeadlineExceeded`, `Unavailable`, `ResourceExhausted`, `Aborted`, or any non-gRPC error.
- **Final + Infeasible**: `InvalidArgument`, `OutOfRange`, `NotFound`.
- **Final + Non-infeasible**: all other gRPC codes (notably `FailedPrecondition` for offline-only drivers when volume is in-use, `Internal`, `PermissionDenied`, `Unimplemented`, etc.).

---

## 6. Known Field Bugs (Stage 1 Calibration Targets)

### 6.1 Version-Skew Advisory & `kubernetes/kubernetes#131402`
- **Setup**: Control plane `v1.32+` + `external-resizer v1.13+` (`RecoverVolumeExpansionFailure` enabled) with worker node kubelet `v1.31.0`–`v1.31.8` (`RecoverVolumeExpansionFailure` alpha, default `false`).
- **Exact mechanism verified in source**:
  1. `external-resizer` writes `allocatedResources = 15Gi`, `allocatedResourceStatuses["storage"] = NodeResizePending`, `pv.spec.capacity = 15Gi`.
  2. `v1.31` kubelet calls `checkForRecoveryFromExpansion` (`v1.31.0/operation_generator.go:2089`), which unconditionally returns `false` when `!featureGateStatus`.
  3. Kubelet executes `legacyCallNodeExpandOnPlugin` → `NodeExpandVolume` succeeds → calls `util.MarkFSResizeFinished` (`v1.31.0/resize_util.go:224-232`).
  4. Because deleting `AllocatedResourceStatuses["storage"]` is gated on `DefaultFeatureGate.Enabled(RecoverVolumeExpansionFailure)`, kubelet patches `status.capacity = 15Gi` and clears `FileSystemResizePending` **while leaving `allocatedResourceStatuses["storage"] = NodeResizePending` behind**.
  5. Both controllers now quiesce (`external-resizer` checks `spec > status.capacity`, which is false; kubelet sees `DSOW.pvSize == ASOW.pvSize`). `NodeResizePending` is permanently stuck — violating the liveness invariant.
- **Fix (in `v1.31.9`, `v1.32.5`, `v1.33.1`, GA `v1.34`)**: `checkForRecoveryFromExpansion` (`v1.34.13/operation_generator.go:2077-2084`) activates recovery mode whenever `resizeStatus != "" || allocatedResource != nil` even if the feature gate is disabled, and `node_expander.go:223` calls `MarkNodeExpansionFinishedWithRecovery` which deletes `allocatedResourceStatuses["storage"]` unconditionally.

### 6.2 PV-Before-PVC Split Window (`kubernetes/kubernetes#131397`)
- Between **E3** (`updatePVCapacity` on `PV`) and **E4a** (`markForPendingNodeExpansion` on `PVC`), `pv.spec.capacity > pvc.status.capacity` while `pvc.status.allocatedResourceStatuses["storage"]` is still `ControllerResizeInProgress`.
- Kubelet's populator observes the updated `PV`, triggers online expansion, calls `NodeExpander.runPreCheck()`, which returns `false` because status is not `NodeResizePending`/`NodeResizeInProgress`.
- In `v1.31`–`v1.32`, `operation_generator.go:1937` treated `(resizeDone=false, err=nil)` as a placeholder error (`"volume resizing failed for unknown reason"`), spamming warnings/backoff until E4a landed. Fixed in `v1.34` (`operation_generator.go:1915`) by logging and returning `nil`.

---

## 7. Anomalies & Hypotheses Surfaced from Source (for Stages 2–3)

Reading the exact code already revealed six concrete hypotheses to test in TLC:

1. **H1 — RWX second-node failure leaves `NodeResizeInfeasible` permanently stuck**:
   In `node_expander.go:110-114`, for an RWX PVC without `node-expansion-not-required`, `runPreCheck()` returns `true` even when `pvcAlreadyUpdated == true` (Node A already set `status.capacity = newSize` and cleared `allocatedResourceStatuses`). Lines 151 and 218 guard `MarkNodeExpansionInProgress` and `MarkNodeExpansionFinishedWithRecovery` with `if !ne.pvcAlreadyUpdated`, **but lines 183–197 do NOT guard `MarkNodeExpansionInfeasible` / `MarkNodeExpansionFailedCondition`**, and those patches omit `resourceVersion` CAS. If Node B fails with an infeasible error (or races concurrently with Node A's completion), Node B writes `allocatedResourceStatuses["storage"] = NodeResizeInfeasible` onto a PVC whose `status.capacity == spec`. Because `external-resizer`'s `pvcNeedResize` checks `spec > status.capacity`, `external-resizer` ignores the PVC forever and `NodeResizeInfeasible` is never cleared.
2. **H2 — Storage backend rounding up breaks quota vs. actual capacity invariant on controller-only resize**:
   When CSI `ControllerExpandVolume` rounds up and returns `updatedSize > newSize` with `fsResizeRequired == false`, `markOverallExpansionAsFinished` (`resize_status.go:163-197`) sets `pv.spec.capacity = updatedSize` and `pvc.status.capacity = updatedSize`, **without updating `pvc.status.allocatedResources["storage"]`**. Quota evaluates `max(spec, allocatedResources) = newSize < updatedSize = capacity = backendSize`. Similarly, when `fsResizeRequired == true`, `markForPendingNodeExpansion` does not raise `allocatedResources` to `updatedSize`, and kubelet later sets `pvc.status.capacity = allocatedResources` (not `pv.spec.capacity`), leaving `pvc.status.capacity < pv.spec.capacity` forever!
3. **H3 — Quota admission intercepting `/status` patches**:
   Because `pvcEvaluator.Handles` invokes quota admission on `subresource == "status"` via `RequiresQuotaReplenish`, any status patch that increases `allocatedResources` (or runs when namespace quota was tightened / consumed by another PVC between `U1` and `E1`) can be rejected by quota admission — examine whether `external-resizer` can wedge or leak quota under concurrent PVCs.
4. **H4 — Ephemeral in-memory failure state lost on controller/kubelet restart**:
   - `external-resizer` stores final non-infeasible errors only in memory (`finalErrorPVCs`). If it restarts after a `FailedPrecondition` error while the user shrinks `spec`, it loses `finalErrorPVCs`, retries `*allocatedSize` instead of `spec`, and if the volume became offline meanwhile, expands to the old larger size despite user recovery.
   - `kubelet` stores `CheckVolumeInFailedExpansionWithFinalErrors` only in `ASOW`; restarting kubelet resets it, requiring two failures after restart before setting `NodeResizeInfeasible` when `spec != newSize`.
5. **H5 — Missing `resourceVersion` CAS on error patches (`E2a`, `E2b`, `K2a`, `K2b`) and PV patch (`E3`)**:
   Stale error patches without `resourceVersion` can overwrite newer `allocatedResourceStatuses` transitions under multi-node RWX concurrency or leader-election overlap.
6. **H6 — `updateStatus = false` optimization (`expand_and_recover.go:157-166`)**:
   When `allocatedSize == newSize`, `external-resizer` leaves `allocatedResourceStatuses` as `NodeResizeInfeasible` or `ControllerResizeInfeasible` during the CSI call rather than transitioning to `ControllerResizeInProgress`; verify whether concurrent user shrink or crash in this state violates any safety/liveness invariant.

---

## 8. Prior Art & Literature Search

Searched GitHub (`kubernetes/kubernetes`, `kubernetes/enhancements`, `kubernetes-csi/external-resizer`), SIG Storage issue trackers, and systems/verification venues for formal specifications or model checking of KEP-1790 / PVC expansion recovery.

- **No prior formal model found** for KEP-1790, `allocatedResources`/`allocatedResourceStatuses`, or Kubernetes volume expansion recovery in TLA+, Quint, Alloy, Spin, Coq, or Verus. KEP-1790's own verification consists of informal prose arguments, hand-drawn state diagrams (PDF/PNG in the KEP directory), unit tests (`expand_and_recover_test.go`), and E2E tests.
- **Closest related work in Kubernetes controller verification & testing**:
  - **Anvil** (OSDI 2024, Verus/Rust + TLA+ embedding) and **Welder** (compositional controller liveness): formally prove Eventually Stable Reconciliation (ESR) for newly authored Rust controllers, not existing Go CSI storage controllers / KEP-1790.
  - **Sieve** (USENIX ATC 2022) and **Acto** (SOSP 2023): automated chaos/fuzz testing of Kubernetes controllers via event-reordering, stale-read injection, and state-transition perturbation; complementary to Stage 4 fault injection, not a formal protocol model.
  - **Field issues collected for regression/perturbation design**:
    - `kubernetes/kubernetes#131402`: `NodeResizePending` stuck under v1.32 control plane / v1.31 kubelet skew.
    - `kubernetes/kubernetes#131397`: benign `"volume resizing failed for unknown reason"` during PV-vs-PVC update window.
    - `kubernetes/kubernetes#131381`: RWX volumes with CSI drivers not implementing `NodeExpandVolume` (`OperationNotSupportedError` workaround in `node_expander.go:169` and `node-expansion-not-required` annotation in `external-resizer#496` / `kubernetes#131907`).
