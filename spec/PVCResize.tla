---------------------------- MODULE PVCResize ----------------------------
(*
 * Stage 1 formal model of Kubernetes KEP-1790 (Recover from Volume Expansion
 * Failure), extracted directly from:
 *   - kubernetes/kubernetes v1.34.13 (and v1.31.0 for OldKubelet calibration)
 *   - kubernetes-csi/external-resizer v2.3.1
 *
 * See docs/state-machine.md for exact file/line traceability of every write
 * (U1, E1, E2a, E3, E4a, E4b, K1, K2a, K3, K3-old) and cache basis.
 *
 * Optimistic concurrency (resourceVersion CAS) is encoded without unbounded
 * version counters via per-client freshness booleans (resizerPVCFresh,
 * kubeletWorkFresh): a client's CAS patch succeeds iff no other actor mutated
 * `pvc` since that client read/patched `pvc`.
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Sizes,                    \* Set of discrete storage sizes, e.g. {1, 2, 3}
    InitSize,                 \* Initial bound PVC/PV/backend/fs size (in Sizes)
    MaxFeasibleSize,          \* Largest size CSI backend can expand to (in Sizes)
    NodeExpansionRequired,    \* BOOLEAN: whether CSI ControllerExpand sets nodeExpansionRequired
    DriverSupportsCtrlExpand, \* BOOLEAN: TRUE=csiResizer, FALSE=trivialResizer (node-only)
    OldKubelet,               \* BOOLEAN: TRUE models v1.31.0 kubelet (gate=false, #131402)
    MaxUserOps,               \* Bound on user spec updates so quiescent liveness is well-defined

    \* --- Stage 2 Mutation switches (all disabled in baseline configs) ---
    MutQuotaNoMax,            \* BOOLEAN: quota charges pvc.spec only, ignoring allocatedResources
    MutSplitStatusPatch,      \* "None" | "KubeletFinish" | "ResizerStart": splits 1 status patch into 2
    MutLowerAllocated         \* BOOLEAN: resizer picks pvc.spec instead of honoring allocatedResources

ASSUME InitSize \in Sizes
ASSUME MaxFeasibleSize \in Sizes
ASSUME InitSize <= MaxFeasibleSize
ASSUME NodeExpansionRequired \in BOOLEAN
ASSUME DriverSupportsCtrlExpand \in BOOLEAN
ASSUME OldKubelet \in BOOLEAN
ASSUME MaxUserOps \in Nat
ASSUME MutQuotaNoMax \in BOOLEAN
ASSUME MutSplitStatusPatch \in {"None", "KubeletFinish", "ResizerStart"}
ASSUME MutLowerAllocated \in BOOLEAN

ResizeStatuses == {
    "None",                         \* Key "storage" absent from allocatedResourceStatuses
    "ControllerResizeInProgress",
    "ControllerResizeInfeasible",
    "NodeResizePending",
    "NodeResizeInProgress",
    "NodeResizeInfeasible"
}

ResizerPhases == {"Idle", "MarkInProgress", "CSICall", "UpdatePV", "UpdatePVC"}
KubeletPhases == {"Idle", "NodeExpand", "Finish", "FinishCap"}

Max2(a, b) == IF a >= b THEN a ELSE b

VARIABLES
    \* --- Authoritative API server / etcd objects ---
    pvc,               \* Record: [spec, capacity, allocated, resizeStatus, condFSResizePending]
    pvCap,             \* pv.spec.capacity["storage"] (separate API object)

    \* --- Physical storage ground truth ---
    backendSize,       \* Actual storage backend volume capacity (monotonic)
    fsSize,            \* Actual filesystem size on node (monotonic, <= backendSize)

    \* --- external-resizer state (informer caches + in-flight reconcile) ---
    resizerPVC,        \* Cached PVC snapshot from PVC informer
    resizerPVCFresh,   \* TRUE iff live `pvc` has not changed since resizerPVC was read/written
    resizerPVCap,      \* Cached PV capacity from PV informer
    resizerPhase,      \* ResizerPhases
    resizerTargetSize, \* Target newSize chosen by expandAndRecover (0 when Idle)
    resizerResultSize, \* updatedSize returned by CSI ControllerExpandVolume (0 before CSICall)

    \* --- kubelet state (DSOW/ASOW caches + in-flight node expansion) ---
    kubeletDSOWSize,   \* desiredStateOfWorld.persistentVolumeSize (from live PV Get)
    kubeletASOWSize,   \* actualStateOfWorld.persistentVolumeSize
    kubeletPhase,      \* KubeletPhases
    kubeletWorkFresh,  \* TRUE iff live `pvc` has not changed since kubelet live-Get/K1
    kubeletTargetSize, \* Target newSize for in-flight NodeExpandVolume (0 when Idle)
    kubeletLegacyRun,  \* TRUE iff current in-flight node expansion took legacy path (OldKubelet)

    \* --- Environment / user bound ---
    userOps            \* Number of user spec edits performed so far

vars == <<
    pvc, pvCap, backendSize, fsSize,
    resizerPVC, resizerPVCFresh, resizerPVCap,
    resizerPhase, resizerTargetSize, resizerResultSize,
    kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
    kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
    userOps
>>

PVCRecords == [
    spec                : Sizes,
    capacity            : Sizes,
    allocated           : Sizes \cup {0},
    resizeStatus        : ResizeStatuses,
    condFSResizePending : BOOLEAN
]

TypeOK ==
    /\ pvc \in PVCRecords
    /\ pvCap \in Sizes
    /\ backendSize \in Sizes
    /\ fsSize \in Sizes
    /\ resizerPVC \in PVCRecords
    /\ resizerPVCFresh \in BOOLEAN
    /\ resizerPVCap \in Sizes
    /\ resizerPhase \in ResizerPhases
    /\ resizerTargetSize \in Sizes \cup {0}
    /\ resizerResultSize \in Sizes \cup {0}
    /\ kubeletDSOWSize \in Sizes
    /\ kubeletASOWSize \in Sizes
    /\ kubeletPhase \in KubeletPhases
    /\ kubeletWorkFresh \in BOOLEAN
    /\ kubeletTargetSize \in Sizes \cup {0}
    /\ kubeletLegacyRun \in BOOLEAN
    /\ userOps \in 0..MaxUserOps

InitPVC == [
    spec                |-> InitSize,
    capacity            |-> InitSize,
    allocated           |-> 0,
    resizeStatus        |-> "None",
    condFSResizePending |-> FALSE
]

Init ==
    /\ pvc               = InitPVC
    /\ pvCap             = InitSize
    /\ backendSize       = InitSize
    /\ fsSize            = InitSize
    /\ resizerPVC        = InitPVC
    /\ resizerPVCFresh   = TRUE
    /\ resizerPVCap      = InitSize
    /\ resizerPhase      = "Idle"
    /\ resizerTargetSize = 0
    /\ resizerResultSize = 0
    /\ kubeletDSOWSize   = InitSize
    /\ kubeletASOWSize   = InitSize
    /\ kubeletPhase      = "Idle"
    /\ kubeletWorkFresh  = FALSE
    /\ kubeletTargetSize = 0
    /\ kubeletLegacyRun  = FALSE
    /\ userOps           = 0

-----------------------------------------------------------------------------
(*
 * ResourceQuota usage formula:
 *   pkg/quota/v1/evaluator/core/persistent_volume_claims.go:218-247
 *   getStorageUsage = max(pvc.spec.resources.requests["storage"],
 *                         pvc.status.allocatedResources["storage"])
 *   When MutQuotaNoMax = TRUE (Stage 2 mutation), drops the max and charges
 *   pvc.spec only (pre-KEP-1790 behavior).
 *)
QuotaCharged ==
    IF MutQuotaNoMax THEN pvc.spec
    ELSE Max2(pvc.spec, pvc.allocated)

-----------------------------------------------------------------------------
(*
 * Write U1: User updates pvc.spec.resources.requests["storage"].
 *   pkg/apis/core/validation/validation.go:2495-2522
 *   - Expand: any newSpec > pvc.spec
 *   - Shrink: allowed whenever newSpec > pvc.status.capacity (independent of
 *     allocatedResourceStatuses or allocatedResources)
 *)
UserUpdateSpec(newSpec) ==
    /\ userOps < MaxUserOps
    /\ newSpec \in Sizes
    /\ newSpec /= pvc.spec
    /\ \/ newSpec > pvc.spec
       \/ (newSpec < pvc.spec /\ newSpec > pvc.capacity)
    /\ pvc' = [pvc EXCEPT !.spec = newSpec]
    /\ resizerPVCFresh' = FALSE
    /\ kubeletWorkFresh' = FALSE
    /\ userOps' = userOps + 1
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize, kubeletLegacyRun
       >>

-----------------------------------------------------------------------------
(*
 * external-resizer Informer Cache Sync
 *   external-resizer/pkg/controller/controller.go:334,354
 *   Only updates informer cache when Idle (in-flight reconcile holds its local
 *   copy `pvc` / `pv` until it finishes or hits 409 Conflict).
 *)
ResizerSyncCache ==
    /\ resizerPhase = "Idle"
    /\ (resizerPVC /= pvc \/ ~resizerPVCFresh \/ resizerPVCap /= pvCap)
    /\ resizerPVC' = pvc
    /\ resizerPVCFresh' = TRUE
    /\ resizerPVCap' = pvCap
    /\ UNCHANGED <<
        pvc, pvCap, backendSize, fsSize,
        resizerPhase, resizerTargetSize, resizerResultSize,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        userOps
       >>

(*
 * external-resizer target size decision helper:
 *   external-resizer/pkg/controller/expand_and_recover.go:68-154
 *   Decided strictly from cached `resizerPVC` and `resizerPVCap`.
 *)
ResizerShouldSkip ==
    LET spec == resizerPVC.spec
        cap  == resizerPVC.capacity
        alc  == resizerPVC.allocated
        st   == resizerPVC.resizeStatus
        pv   == resizerPVCap
    IN  \/ spec <= cap  \* pvcNeedResize (controller.go:394)
        \/ /\ pv < spec
           /\ st \in {"NodeResizePending", "NodeResizeInProgress"}
           /\ LET ns == IF alc /= 0 THEN alc ELSE spec IN pv >= ns
        \/ /\ pv >= spec
           /\ st \in {"NodeResizePending", "NodeResizeInProgress"}
        \/ /\ pv >= spec
           /\ st = "None"
           /\ alc = 0
           /\ resizerPVC.condFSResizePending

ResizerChosenSize ==
    IF MutLowerAllocated THEN
        \* Stage 2 mutation: ignore allocatedResources and always use pvc.spec,
        \* allowing resizer to lower allocatedResources below a size already reached.
        resizerPVC.spec
    ELSE
        LET spec == resizerPVC.spec
            alc  == resizerPVC.allocated
            st   == resizerPVC.resizeStatus
            pv   == resizerPVCap
        IN  IF pv < spec THEN
                CASE st = "NodeResizeInfeasible" ->
                        IF alc /= 0 THEN alc ELSE spec
                  [] st \in {"NodeResizePending", "NodeResizeInProgress"} ->
                        IF alc /= 0 THEN alc ELSE spec
                  [] st = "ControllerResizeInProgress" ->
                        IF alc /= 0 THEN alc ELSE spec
                  [] OTHER -> spec  \* "None" or "ControllerResizeInfeasible"
            ELSE \* pv >= spec
                CASE st = "NodeResizeInfeasible" ->
                        IF DriverSupportsCtrlExpand /\ alc /= 0 THEN alc ELSE spec
                  [] st \in {"ControllerResizeInProgress", "ControllerResizeInfeasible"} ->
                        IF alc /= 0 THEN alc ELSE spec
                  [] OTHER ->  \* "None"
                        IF alc /= 0 THEN alc ELSE spec

(*
 * Write E1: external-resizer starts expandAndRecover and calls
 * markControllerResizeInProgress (resize_status.go:31-67, CAS=true).
 *
 * Models slowSet gate (expand_and_recover.go:66,158-163): if the previous
 * attempt for the exact same size is already ControllerResizeInfeasible,
 * resizer skips retrying until user changes spec (so newSize /= allocated).
 *
 * When MutSplitStatusPatch = "ResizerStart" (Stage 2 mutation), E1 is split
 * into two separate /status patches: first allocatedResources, then
 * allocatedResourceStatuses (ResizerMarkInProgress).
 *)
ResizerStart ==
    /\ resizerPhase = "Idle"
    /\ ~ResizerShouldSkip
    /\ LET newSize      == ResizerChosenSize
           updateStatus == ~(resizerPVC.allocated /= 0 /\ resizerPVC.allocated = newSize)
           inSlowSet    == (resizerPVC.resizeStatus = "ControllerResizeInfeasible"
                            /\ resizerPVC.allocated = newSize)
       IN  /\ ~inSlowSet
           /\ IF resizerPVCFresh THEN
                  IF MutSplitStatusPatch = "ResizerStart" /\ updateStatus THEN
                      \* Stage 2 mutation: Patch 1 updates allocatedResources only
                      LET newPVC == [pvc EXCEPT !.allocated = newSize]
                      IN  /\ pvc' = newPVC
                          /\ resizerPVC' = newPVC
                          /\ resizerPVCFresh' = TRUE
                          /\ kubeletWorkFresh' = FALSE
                          /\ resizerPhase' = "MarkInProgress"
                          /\ resizerTargetSize' = newSize
                          /\ resizerResultSize' = 0
                  ELSE
                      LET newPVC == [pvc EXCEPT
                              !.allocated    = newSize,
                              !.resizeStatus = IF updateStatus
                                               THEN "ControllerResizeInProgress"
                                               ELSE @
                          ]
                      IN  /\ pvc' = newPVC
                          /\ resizerPVC' = newPVC
                          /\ resizerPVCFresh' = TRUE
                          /\ kubeletWorkFresh' = FALSE
                          /\ resizerPhase' = "CSICall"
                          /\ resizerTargetSize' = newSize
                          /\ resizerResultSize' = 0
              ELSE
                  \* 409 Conflict on RV-checked PatchClaim: abort reconcile
                  /\ UNCHANGED <<pvc, resizerPVC, resizerPVCFresh, kubeletWorkFresh,
                                 resizerPhase, resizerTargetSize, resizerResultSize>>
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize, resizerPVCap,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize, kubeletLegacyRun,
        userOps
       >>

(*
 * Stage 2 mutation (MutSplitStatusPatch = "ResizerStart"):
 * Patch 2 of split E1 sets allocatedResourceStatuses = ControllerResizeInProgress.
 *)
ResizerMarkInProgress ==
    /\ resizerPhase = "MarkInProgress"
    /\ IF resizerPVCFresh THEN
           LET newPVC == [pvc EXCEPT !.resizeStatus = "ControllerResizeInProgress"]
           IN  /\ pvc' = newPVC
               /\ resizerPVC' = newPVC
               /\ resizerPVCFresh' = TRUE
               /\ kubeletWorkFresh' = FALSE
               /\ resizerPhase' = "CSICall"
               /\ UNCHANGED <<resizerTargetSize, resizerResultSize>>
       ELSE
           \* 409 Conflict between Patch 1 and Patch 2: abort reconcile
           /\ resizerPhase' = "Idle"
           /\ resizerTargetSize' = 0
           /\ resizerResultSize' = 0
           /\ UNCHANGED <<pvc, resizerPVC, resizerPVCFresh, kubeletWorkFresh>>
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize, resizerPVCap,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize, kubeletLegacyRun,
        userOps
       >>

(*
 * CSI ControllerExpandVolume (expand_and_recover.go:236-275) + Write E2a on
 * infeasible error (resize_status.go:104-132, CAS=false!).
 *)
ResizerCSISucceed ==
    /\ resizerPhase = "CSICall"
    /\ (~DriverSupportsCtrlExpand \/ resizerTargetSize <= MaxFeasibleSize)
    /\ backendSize' = IF DriverSupportsCtrlExpand
                      THEN Max2(backendSize, resizerTargetSize)
                      ELSE backendSize
    /\ resizerResultSize' = resizerTargetSize
    /\ resizerPhase' = "UpdatePV"
    /\ UNCHANGED <<
        pvc, pvCap, fsSize,
        resizerPVC, resizerPVCFresh, resizerPVCap, resizerTargetSize,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        userOps
       >>

ResizerCSIInfeasible ==
    /\ resizerPhase = "CSICall"
    /\ DriverSupportsCtrlExpand
    /\ resizerTargetSize > MaxFeasibleSize
    \* Write E2a: markControllerExpansionInfeasible uses addResourceVersionCheck=FALSE!
    /\ LET newPVC == [pvc EXCEPT !.resizeStatus = "ControllerResizeInfeasible"]
       IN  /\ pvc' = newPVC
           /\ resizerPVC' = newPVC
           /\ resizerPVCFresh' = TRUE
           /\ kubeletWorkFresh' = FALSE
    /\ resizerPhase' = "Idle"
    /\ resizerTargetSize' = 0
    /\ resizerResultSize' = 0
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize, resizerPVCap,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize, kubeletLegacyRun,
        userOps
       >>

(*
 * Write E3: updatePVCapacity (controller.go:450-474,496-510)
 * Separate PV patch (no RV check) BEFORE PVC status update (E4a / E4b).
 *)
ResizerUpdatePV ==
    /\ resizerPhase = "UpdatePV"
    /\ pvCap' = resizerResultSize
    /\ resizerPVCap' = resizerResultSize
    /\ resizerPhase' = "UpdatePVC"
    /\ UNCHANGED <<
        pvc, backendSize, fsSize,
        resizerPVC, resizerPVCFresh, resizerTargetSize, resizerResultSize,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        userOps
       >>

(*
 * Write E4a (fsResizeRequired=TRUE -> markForPendingNodeExpansion, CAS=true)
 * or E4b (fsResizeRequired=FALSE -> markOverallExpansionAsFinished, CAS=true).
 *   external-resizer/pkg/controller/resize_status.go:70-102, 163-197
 *)
ResizerUpdatePVC ==
    /\ resizerPhase = "UpdatePVC"
    /\ LET needNode == (~DriverSupportsCtrlExpand \/ NodeExpansionRequired)
       IN  IF resizerPVCFresh THEN
               LET newPVC == IF needNode THEN
                                 [pvc EXCEPT
                                     !.resizeStatus        = "NodeResizePending",
                                     !.condFSResizePending = TRUE]
                             ELSE
                                 [pvc EXCEPT
                                     !.capacity            = resizerResultSize,
                                     !.resizeStatus        = "None",
                                     !.condFSResizePending = FALSE]
               IN  /\ pvc' = newPVC
                   /\ resizerPVC' = newPVC
                   /\ resizerPVCFresh' = TRUE
                   /\ kubeletWorkFresh' = FALSE
           ELSE
               \* 409 Conflict: PV was already updated in E3; resizer will retry
               /\ UNCHANGED <<pvc, resizerPVC, resizerPVCFresh, kubeletWorkFresh>>
    /\ resizerPhase' = "Idle"
    /\ resizerTargetSize' = 0
    /\ resizerResultSize' = 0
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize, resizerPVCap,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize, kubeletLegacyRun,
        userOps
       >>

-----------------------------------------------------------------------------
(*
 * kubelet desiredStateOfWorldPopulator syncs DSOW.persistentVolumeSize from
 * live API Get of PV (desired_state_of_world_populator.go:367-370,567).
 *)
KubeletSyncDSOW ==
    /\ kubeletDSOWSize /= pvCap
    /\ kubeletDSOWSize' = pvCap
    /\ UNCHANGED <<
        pvc, pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCFresh, resizerPVCap,
        resizerPhase, resizerTargetSize, resizerResultSize,
        kubeletASOWSize, kubeletPhase, kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        userOps
       >>

(*
 * kubelet online expansion trigger & precheck + Write K1:
 *   - actual_state_of_world.go:990: triggered when DSOW > ASOW
 *   - operation_generator.go:2032: live Get of PVC
 *   - operation_generator.go:2072-2095: checkForRecoveryFromExpansion
 *     * OldKubelet=TRUE (v1.31.0, gate=false): returns FALSE -> legacy path!
 *     * OldKubelet=FALSE (v1.34.13): returns TRUE when resizeStatus/allocated set
 *   - node_expander.go:81-160: runPreCheck + MarkNodeExpansionInProgress (K1, CAS=true)
 *)
KubeletStart ==
    /\ kubeletPhase = "Idle"
    /\ kubeletDSOWSize > kubeletASOWSize
    /\ IF OldKubelet THEN
           \* Legacy path (v1.31.0): uses DSOW pvCap, skips MarkNodeExpansionInProgress
           /\ kubeletPhase' = "NodeExpand"
           /\ kubeletTargetSize' = kubeletDSOWSize
           /\ kubeletWorkFresh' = TRUE
           /\ kubeletLegacyRun' = TRUE
           /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletASOWSize>>
       ELSE
           \* GA v1.34.13 recovery path
           IF pvc.resizeStatus = "None" /\ pvc.allocated = 0 THEN
               \* Older resizer fallback (operation_generator.go:2089)
               /\ kubeletPhase' = "NodeExpand"
               /\ kubeletTargetSize' = kubeletDSOWSize
               /\ kubeletWorkFresh' = TRUE
               /\ kubeletLegacyRun' = TRUE
               /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletASOWSize>>
           ELSE
               LET newSize == pvc.allocated
                   already == (pvc.capacity >= newSize /\ pvc.resizeStatus = "None")
               IN  IF already THEN
                       \* Controller completed expansion without node step (node_expander.go:135-140)
                       /\ kubeletASOWSize' = newSize
                       /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletPhase,
                                      kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun>>
                   ELSE
                       /\ pvc.resizeStatus \in {"NodeResizePending", "NodeResizeInProgress"}
                       \* Write K1: MarkNodeExpansionInProgress (CAS=true after live Get)
                       /\ pvc' = [pvc EXCEPT !.resizeStatus = "NodeResizeInProgress"]
                       /\ resizerPVCFresh' = FALSE
                       /\ kubeletPhase' = "NodeExpand"
                       /\ kubeletTargetSize' = newSize
                       /\ kubeletWorkFresh' = TRUE
                       /\ kubeletLegacyRun' = FALSE
                       /\ UNCHANGED <<kubeletASOWSize>>
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        kubeletDSOWSize, userOps
       >>

(*
 * CSI NodeExpandVolume on node:
 *   - Succeeds when target <= backendSize (or <= MaxFeasibleSize for node-only driver).
 *   - Fails infeasible when node-only driver and target > MaxFeasibleSize -> Write K2a (CAS=false).
 *)
KubeletNodeExpandSucceed ==
    /\ kubeletPhase = "NodeExpand"
    /\ IF DriverSupportsCtrlExpand
       THEN kubeletTargetSize <= backendSize
       ELSE kubeletTargetSize <= MaxFeasibleSize
    /\ backendSize' = Max2(backendSize, kubeletTargetSize)
    /\ fsSize' = Max2(fsSize, kubeletTargetSize)
    /\ kubeletPhase' = "Finish"
    /\ UNCHANGED <<
        pvc, pvCap,
        resizerPVC, resizerPVCFresh, resizerPVCap,
        resizerPhase, resizerTargetSize, resizerResultSize,
        kubeletDSOWSize, kubeletASOWSize, kubeletWorkFresh,
        kubeletTargetSize, kubeletLegacyRun, userOps
       >>

KubeletNodeExpandInfeasible ==
    /\ kubeletPhase = "NodeExpand"
    /\ ~DriverSupportsCtrlExpand
    /\ kubeletTargetSize > MaxFeasibleSize
    /\ ~kubeletLegacyRun
    \* Write K2a: MarkNodeExpansionInfeasible (CAS=false)
    /\ pvc' = [pvc EXCEPT !.resizeStatus = "NodeResizeInfeasible"]
    /\ resizerPVCFresh' = FALSE
    /\ kubeletPhase' = "Idle"
    /\ kubeletWorkFresh' = FALSE
    /\ kubeletTargetSize' = 0
    /\ kubeletLegacyRun' = FALSE
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        kubeletDSOWSize, kubeletASOWSize, userOps
       >>

(*
 * Write K3 (GA: MarkNodeExpansionFinishedWithRecovery, CAS=true) or
 * Write K3-old (v1.31.0 legacy: MarkFSResizeFinished with gate=false, CAS=true).
 *   - v1.34.13 resize_util.go:240-259: updates capacity AND deletes allocatedResourceStatuses["storage"]
 *   - v1.31.0 resize_util.go:215-237: updates capacity and clears conditions,
 *     but SKIPS deleting allocatedResourceStatuses["storage"] when gate=false! (#131402)
 *   - When MutSplitStatusPatch = "KubeletFinish" (Stage 2 mutation), K3 is split
 *     into two /status patches: Patch 1 clears resizeStatus, Patch 2 (KubeletFinishCap)
 *     updates status.capacity.
 *)
KubeletFinish ==
    /\ kubeletPhase = "Finish"
    /\ IF kubeletWorkFresh THEN
           IF MutSplitStatusPatch = "KubeletFinish" /\ ~kubeletLegacyRun THEN
               \* Stage 2 mutation: Patch 1 clears resizeStatus, leaving capacity untouched
               /\ pvc' = [pvc EXCEPT
                      !.resizeStatus        = "None",
                      !.condFSResizePending = FALSE
                  ]
               /\ resizerPVCFresh' = FALSE
               /\ kubeletPhase' = "FinishCap"
               /\ kubeletWorkFresh' = TRUE
               /\ UNCHANGED <<kubeletASOWSize, kubeletTargetSize, kubeletLegacyRun>>
           ELSE
               /\ IF kubeletLegacyRun THEN
                      \* Write K3-old (v1.31.0, RecoverVolumeExpansionFailure=false)
                      /\ pvc' = [pvc EXCEPT
                             !.capacity            = Max2(@, kubeletTargetSize),
                             !.condFSResizePending = FALSE
                             \* BUG #131402: resizeStatus is NOT cleared!
                         ]
                  ELSE
                      \* Write K3 (v1.34.13, MarkNodeExpansionFinishedWithRecovery)
                      /\ pvc' = [pvc EXCEPT
                             !.capacity            = kubeletTargetSize,
                             !.resizeStatus        = "None",
                             !.condFSResizePending = FALSE
                         ]
               /\ resizerPVCFresh' = FALSE
               /\ kubeletASOWSize' = kubeletTargetSize
               /\ kubeletPhase' = "Idle"
               /\ kubeletWorkFresh' = FALSE
               /\ kubeletTargetSize' = 0
               /\ kubeletLegacyRun' = FALSE
       ELSE
           \* 409 Conflict on RV-checked PatchPVCStatus: do NOT advance ASOW, retry
           /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletASOWSize>>
           /\ kubeletPhase' = "Idle"
           /\ kubeletWorkFresh' = FALSE
           /\ kubeletTargetSize' = 0
           /\ kubeletLegacyRun' = FALSE
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        kubeletDSOWSize, userOps
       >>

(*
 * Stage 2 mutation (MutSplitStatusPatch = "KubeletFinish"):
 * Patch 2 of split K3 updates status.capacity after resizeStatus was already cleared.
 *)
KubeletFinishCap ==
    /\ kubeletPhase = "FinishCap"
    /\ IF kubeletWorkFresh THEN
           /\ pvc' = [pvc EXCEPT !.capacity = kubeletTargetSize]
           /\ resizerPVCFresh' = FALSE
           /\ kubeletASOWSize' = kubeletTargetSize
       ELSE
           \* 409 Conflict between Patch 1 and Patch 2
           /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletASOWSize>>
    /\ kubeletPhase' = "Idle"
    /\ kubeletWorkFresh' = FALSE
    /\ kubeletTargetSize' = 0
    /\ kubeletLegacyRun' = FALSE
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        kubeletDSOWSize, userOps
       >>

-----------------------------------------------------------------------------
ResizerStep ==
    \/ ResizerStart
    \/ ResizerMarkInProgress
    \/ ResizerCSISucceed
    \/ ResizerCSIInfeasible
    \/ ResizerUpdatePV
    \/ ResizerUpdatePVC

KubeletStep ==
    \/ KubeletStart
    \/ KubeletNodeExpandSucceed
    \/ KubeletNodeExpandInfeasible
    \/ KubeletFinish
    \/ KubeletFinishCap

Next ==
    \/ \E s \in Sizes : UserUpdateSpec(s)
    \/ ResizerSyncCache
    \/ ResizerStep
    \/ KubeletSyncDSOW
    \/ KubeletStep

Fairness ==
    /\ WF_vars(ResizerSyncCache)
    /\ WF_vars(ResizerStep)
    /\ WF_vars(KubeletSyncDSOW)
    /\ WF_vars(KubeletStep)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(*
 * Safety Invariants (docs/design.md Stage 3 baseline)
 *)

\* 1. Quota never charges less than the capacity actually allocated or reported.
QuotaNeverUndercharges ==
    /\ QuotaCharged >= backendSize
    /\ QuotaCharged >= pvc.capacity

\* 2. No volume is shrunk below its actual size, and reported capacity never exceeds backend.
NoShrinkBelowActual ==
    /\ pvc.capacity <= backendSize
    /\ fsSize <= backendSize
    /\ (pvc.allocated /= 0 => pvc.allocated >= pvc.capacity)
    /\ (DriverSupportsCtrlExpand =>
            /\ pvCap <= backendSize
            /\ (pvc.allocated /= 0 => pvc.allocated >= backendSize))

\* 3. Monotonicity action property: backend volume and filesystem never shrink.
PhysicalMonotonic ==
    [][backendSize' >= backendSize /\ fsSize' >= fsSize]_vars

(*
 * Liveness Property:
 * Once the user stops editing (bounded by MaxUserOps), if the requested size
 * is feasible (no real failure), resizeStatus must eventually be cleared and
 * capacity / filesystem must converge to the actual backend size (>= spec).
 *
 * When OldKubelet = TRUE, TLC must violate this property by rediscovering
 * kubernetes/kubernetes#131402 (NodeResizePending left behind forever).
 *)
LivenessResizeCompletes ==
    <>[] (pvc.spec <= MaxFeasibleSize =>
            /\ pvc.resizeStatus = "None"
            /\ pvc.capacity >= pvc.spec
            /\ pvc.capacity = backendSize
            /\ (NodeExpansionRequired => fsSize = backendSize))

=============================================================================
