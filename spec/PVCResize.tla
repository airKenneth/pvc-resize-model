---------------------------- MODULE PVCResize ----------------------------
(*
 * Formal model of Kubernetes KEP-1790 (Recover from Volume Expansion Failure),
 * extracted directly from:
 *   - kubernetes/kubernetes v1.34.13 (and v1.31.0 for OldKubelet calibration)
 *   - kubernetes-csi/external-resizer v2.3.1
 *
 * Stages covered by this single specification:
 *   - Stage 1: GA baseline, Case 2/3, and #131402 OldKubelet calibration
 *   - Stage 2: Protocol mutations (MutQuotaNoMax, MutSplitStatusPatch, MutLowerAllocated)
 *   - Stage 3: Field perturbations (controller/kubelet restarts, transient CSI
 *              timeouts with/without backend side effects, CSI capacity round-up,
 *              multi-node RWX volumes, node-side infeasible failures, offline-only
 *              drivers with FailedPrecondition, in-flight shrink)
 *
 * See docs/state-machine.md for exact file/line traceability of every write
 * (U1, E1, E2a, E2b, E3, E4a, E4b, K1, K2a, K2b, K3, K3-old) and cache basis.
 *
 * Optimistic concurrency (resourceVersion CAS) is encoded without unbounded
 * version counters via per-client freshness booleans (resizerPVCFresh,
 * kubeletWorkFresh[n]): a client's CAS patch succeeds iff no other actor
 * mutated `pvc` since that client read/patched `pvc`.
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Sizes,                    \* Set of discrete storage sizes, e.g. {1, 2, 3}
    InitSize,                 \* Initial bound PVC/PV/backend/fs size (in Sizes)
    MaxFeasibleSize,          \* Largest size CSI backend can expand to (in Sizes)
    Nodes,                    \* Set of worker nodes mounting the PVC, e.g. {"n1"} or {"n1","n2"}
    IsRWX,                    \* BOOLEAN: TRUE if PVC has ReadWriteMany access mode
    NodeExpansionRequired,    \* BOOLEAN: whether CSI ControllerExpand sets nodeExpansionRequired
    DriverSupportsCtrlExpand, \* BOOLEAN: TRUE=csiResizer, FALSE=trivialResizer (node-only)
    OldKubelet,               \* BOOLEAN: TRUE models v1.31.0 kubelet (gate=false, #131402)
    MaxUserOps,               \* Bound on user spec updates so quiescent liveness is well-defined

    \* --- Stage 2 Mutation switches (all disabled in baseline & Stage 3 configs) ---
    MutQuotaNoMax,            \* BOOLEAN: quota charges pvc.spec only, ignoring allocatedResources
    MutSplitStatusPatch,      \* "None" | "KubeletFinish" | "ResizerStart": splits 1 status patch into 2
    MutLowerAllocated,        \* BOOLEAN: resizer picks pvc.spec instead of honoring allocatedResources

    \* --- Stage 3 Perturbation switches (all 0/FALSE in Stage 1 & 2 configs) ---
    MaxRestarts,              \* Nat: max total controller/kubelet crash-restarts
    MaxTransientFaults,       \* Nat: max total transient CSI RPC errors/timeouts
    AllowCSIRoundUp,          \* BOOLEAN: CSI ControllerExpand may round up to a larger feasible size
    AllowNodeInfeasible,      \* BOOLEAN: a node's NodeExpandVolume may fail with an infeasible error
    OfflineOnly               \* BOOLEAN: driver returns FailedPrecondition while pod is running

ASSUME InitSize \in Sizes
ASSUME MaxFeasibleSize \in Sizes
ASSUME InitSize <= MaxFeasibleSize
ASSUME Nodes /= {}
ASSUME IsRWX \in BOOLEAN
ASSUME NodeExpansionRequired \in BOOLEAN
ASSUME DriverSupportsCtrlExpand \in BOOLEAN
ASSUME OldKubelet \in BOOLEAN
ASSUME MaxUserOps \in Nat
ASSUME MutQuotaNoMax \in BOOLEAN
ASSUME MutSplitStatusPatch \in {"None", "KubeletFinish", "ResizerStart"}
ASSUME MutLowerAllocated \in BOOLEAN
ASSUME MaxRestarts \in Nat
ASSUME MaxTransientFaults \in Nat
ASSUME AllowCSIRoundUp \in BOOLEAN
ASSUME AllowNodeInfeasible \in BOOLEAN
ASSUME OfflineOnly \in BOOLEAN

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
    pvc,               \* Record: [spec, capacity, allocated, resizeStatus,
                       \*          condFSResizePending, annNodeExpandNotReq]
    pvCap,             \* pv.spec.capacity["storage"] (separate API object)

    \* --- Physical storage ground truth ---
    backendSize,       \* Actual storage backend volume capacity (monotonic)
    fsSize,            \* [Nodes -> Sizes]: actual filesystem size on each node (monotonic, <= backendSize)

    \* --- external-resizer state (informer caches + ephemeral memory + in-flight reconcile) ---
    resizerPVC,        \* Cached PVC snapshot from PVC informer
    resizerPVCFresh,   \* TRUE iff live `pvc` has not changed since resizerPVC was read/written
    resizerPVCap,      \* Cached PV capacity from PV informer
    resizerPhase,      \* ResizerPhases
    resizerTargetSize, \* Target newSize chosen by expandAndRecover (0 when Idle)
    resizerResultSize, \* updatedSize returned by CSI ControllerExpandVolume (0 before CSICall)
    resizerFinalErr,   \* In-memory finalErrorPVCs membership (controller.go:68; lost on restart)
    resizerInUseErr,   \* In-memory usedPVCs in-use error flag (controller.go:67; lost on restart)

    \* --- kubelet state per node (DSOW/ASOW caches + ephemeral memory + in-flight node expand) ---
    kubeletDSOWSize,      \* [Nodes -> Sizes]: desiredStateOfWorld.persistentVolumeSize
    kubeletASOWSize,      \* [Nodes -> Sizes]: actualStateOfWorld.persistentVolumeSize
    kubeletPhase,         \* [Nodes -> KubeletPhases]
    kubeletWorkFresh,     \* [Nodes -> BOOLEAN]: TRUE iff live `pvc` unchanged since live-Get/K1
    kubeletTargetSize,    \* [Nodes -> Sizes \cup {0}]
    kubeletLegacyRun,     \* [Nodes -> BOOLEAN]: TRUE iff in-flight expand took legacy path
    kubeletAlreadyUpd,    \* [Nodes -> BOOLEAN]: ne.pvcAlreadyUpdated (node_expander.go:100)
    kubeletFailedFinal,   \* [Nodes -> BOOLEAN]: ASOW final-error flag (lost on restart)
    kubeletMarkInfOnFail, \* [Nodes -> BOOLEAN]: ne.markExpansionInfeasibleOnFailure (node_expander.go:95)

    \* --- Environment / fault & workload bounds ---
    podRunning,        \* BOOLEAN: whether pod(s) are currently running/using volume (for OfflineOnly)
    userOps,           \* 0..MaxUserOps
    restarts,          \* 0..MaxRestarts
    transientFaults,   \* 0..MaxTransientFaults
    nodeInfeasibleHit  \* BOOLEAN: tracks whether an injected node-infeasible failure occurred

vars == <<
    pvc, pvCap, backendSize, fsSize,
    resizerPVC, resizerPVCFresh, resizerPVCap,
    resizerPhase, resizerTargetSize, resizerResultSize,
    resizerFinalErr, resizerInUseErr,
    kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
    kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
    kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
    podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
>>

PVCRecords == [
    spec                : Sizes,
    capacity            : Sizes,
    allocated           : Sizes \cup {0},
    resizeStatus        : ResizeStatuses,
    condFSResizePending : BOOLEAN,
    annNodeExpandNotReq : BOOLEAN
]

TypeOK ==
    /\ pvc \in PVCRecords
    /\ pvCap \in Sizes
    /\ backendSize \in Sizes
    /\ fsSize \in [Nodes -> Sizes]
    /\ resizerPVC \in PVCRecords
    /\ resizerPVCFresh \in BOOLEAN
    /\ resizerPVCap \in Sizes
    /\ resizerPhase \in ResizerPhases
    /\ resizerTargetSize \in Sizes \cup {0}
    /\ resizerResultSize \in Sizes \cup {0}
    /\ resizerFinalErr \in BOOLEAN
    /\ resizerInUseErr \in BOOLEAN
    /\ kubeletDSOWSize \in [Nodes -> Sizes]
    /\ kubeletASOWSize \in [Nodes -> Sizes]
    /\ kubeletPhase \in [Nodes -> KubeletPhases]
    /\ kubeletWorkFresh \in [Nodes -> BOOLEAN]
    /\ kubeletTargetSize \in [Nodes -> Sizes \cup {0}]
    /\ kubeletLegacyRun \in [Nodes -> BOOLEAN]
    /\ kubeletAlreadyUpd \in [Nodes -> BOOLEAN]
    /\ kubeletFailedFinal \in [Nodes -> BOOLEAN]
    /\ kubeletMarkInfOnFail \in [Nodes -> BOOLEAN]
    /\ podRunning \in BOOLEAN
    /\ userOps \in 0..MaxUserOps
    /\ restarts \in 0..MaxRestarts
    /\ transientFaults \in 0..MaxTransientFaults
    /\ nodeInfeasibleHit \in BOOLEAN

InitPVC == [
    spec                |-> InitSize,
    capacity            |-> InitSize,
    allocated           |-> 0,
    resizeStatus        |-> "None",
    condFSResizePending |-> FALSE,
    annNodeExpandNotReq |-> FALSE
]

Init ==
    /\ pvc                  = InitPVC
    /\ pvCap                = InitSize
    /\ backendSize          = InitSize
    /\ fsSize               = [n \in Nodes |-> InitSize]
    /\ resizerPVC           = InitPVC
    /\ resizerPVCFresh      = TRUE
    /\ resizerPVCap         = InitSize
    /\ resizerPhase         = "Idle"
    /\ resizerTargetSize    = 0
    /\ resizerResultSize    = 0
    /\ resizerFinalErr      = FALSE
    /\ resizerInUseErr      = FALSE
    /\ kubeletDSOWSize      = [n \in Nodes |-> InitSize]
    /\ kubeletASOWSize      = [n \in Nodes |-> InitSize]
    /\ kubeletPhase         = [n \in Nodes |-> "Idle"]
    /\ kubeletWorkFresh     = [n \in Nodes |-> FALSE]
    /\ kubeletTargetSize    = [n \in Nodes |-> 0]
    /\ kubeletLegacyRun     = [n \in Nodes |-> FALSE]
    /\ kubeletAlreadyUpd    = [n \in Nodes |-> FALSE]
    /\ kubeletFailedFinal   = [n \in Nodes |-> FALSE]
    /\ kubeletMarkInfOnFail = [n \in Nodes |-> FALSE]
    /\ podRunning           = TRUE
    /\ userOps              = 0
    /\ restarts             = 0
    /\ transientFaults      = 0
    /\ nodeInfeasibleHit    = FALSE

AllKubeletsStale == [n \in Nodes |-> FALSE]
OtherKubeletsStale(n) == [m \in Nodes |-> IF m = n THEN TRUE ELSE FALSE]

-----------------------------------------------------------------------------
(*
 * ResourceQuota usage formula:
 *   pkg/quota/v1/evaluator/core/persistent_volume_claims.go:218-247
 *   getStorageUsage = max(pvc.spec.resources.requests["storage"],
 *                         pvc.status.allocatedResources["storage"])
 *)
QuotaCharged ==
    IF MutQuotaNoMax THEN pvc.spec
    ELSE Max2(pvc.spec, pvc.allocated)

-----------------------------------------------------------------------------
(*
 * Write U1: User updates pvc.spec.resources.requests["storage"].
 *   pkg/apis/core/validation/validation.go:2495-2522
 *)
UserUpdateSpec(newSpec) ==
    /\ userOps < MaxUserOps
    /\ newSpec \in Sizes
    /\ newSpec /= pvc.spec
    /\ \/ newSpec > pvc.spec
       \/ (newSpec < pvc.spec /\ newSpec > pvc.capacity)
    /\ pvc' = [pvc EXCEPT !.spec = newSpec]
    /\ resizerPVCFresh' = FALSE
    /\ kubeletWorkFresh' = AllKubeletsStale
    /\ userOps' = userOps + 1
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize,
        kubeletLegacyRun, kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, restarts, transientFaults, nodeInfeasibleHit
       >>

(*
 * Pod stop / start for OfflineOnly drivers (models user stopping pod so
 * offline ControllerExpandVolume can proceed, then restarting pod for mount).
 *)
PodStop ==
    /\ OfflineOnly
    /\ podRunning
    /\ pvc.spec > pvc.capacity
    /\ pvc.resizeStatus = "ControllerResizeInProgress"
    /\ \A n \in Nodes : kubeletPhase[n] = "Idle"
    /\ podRunning' = FALSE
    /\ UNCHANGED <<
        pvc, pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCFresh, resizerPVCap,
        resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

PodStart ==
    /\ OfflineOnly
    /\ ~podRunning
    /\ pvc.resizeStatus \in {"NodeResizePending", "NodeResizeInProgress", "None"}
    /\ podRunning' = TRUE
    /\ UNCHANGED <<
        pvc, pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCFresh, resizerPVCap,
        resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

-----------------------------------------------------------------------------
(*
 * external-resizer Informer Cache Sync
 *   external-resizer/pkg/controller/controller.go:334,354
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
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

(*
 * external-resizer crash-restart (Stage 3 perturbation):
 *   Drops all in-flight reconcile state AND ephemeral in-memory sets
 *   (finalErrorPVCs, usedPVCs in-use errors), then resyncs from API server.
 *)
ResizerRestart ==
    /\ restarts < MaxRestarts
    /\ (resizerPhase /= "Idle" \/ resizerFinalErr \/ resizerInUseErr)
    /\ resizerPhase' = "Idle"
    /\ resizerTargetSize' = 0
    /\ resizerResultSize' = 0
    /\ resizerFinalErr' = FALSE
    /\ resizerInUseErr' = FALSE
    /\ resizerPVC' = pvc
    /\ resizerPVCFresh' = TRUE
    /\ resizerPVCap' = pvCap
    /\ restarts' = restarts + 1
    /\ UNCHANGED <<
        pvc, pvCap, backendSize, fsSize,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, transientFaults, nodeInfeasibleHit
       >>

(*
 * external-resizer target size decision helper:
 *   external-resizer/pkg/controller/expand_and_recover.go:68-154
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
                        \* expand_and_recover.go:96-100: uses in-memory finalErrorPVCs!
                        IF resizerFinalErr THEN spec
                        ELSE IF alc /= 0 THEN alc ELSE spec
                  [] OTHER -> spec  \* "None" or "ControllerResizeInfeasible"
            ELSE \* pv >= spec
                CASE st = "NodeResizeInfeasible" ->
                        IF DriverSupportsCtrlExpand /\ alc /= 0 THEN alc ELSE spec
                  [] st \in {"ControllerResizeInProgress", "ControllerResizeInfeasible"} ->
                        IF alc /= 0 THEN alc ELSE spec
                  [] OTHER ->  \* "None"
                        IF alc /= 0 THEN alc ELSE spec

(*
 * Write E1: markControllerResizeInProgress (resize_status.go:31-67, CAS=true).
 * Note expand_and_recover.go:168-180: markControllerResizeInProgress runs
 * BEFORE the usedPVCs.hasInUseErrors && checkForUse guard!
 *)
ResizerStart ==
    /\ resizerPhase = "Idle"
    /\ ~ResizerShouldSkip
    /\ LET newSize      == ResizerChosenSize
           updateStatus == ~(resizerPVC.allocated /= 0 /\ resizerPVC.allocated = newSize)
           inSlowSet    == (resizerPVC.resizeStatus = "ControllerResizeInfeasible"
                            /\ resizerPVC.allocated = newSize)
           skipInUse    == (resizerInUseErr /\ podRunning)
       IN  /\ ~inSlowSet
           \* Avoid stuttering no-op when already blocked on in-use and no change to allocated/status
           /\ ~(skipInUse /\ ~updateStatus /\ resizerPVCFresh)
           /\ IF resizerPVCFresh THEN
                  IF MutSplitStatusPatch = "ResizerStart" /\ updateStatus THEN
                      LET newPVC == [pvc EXCEPT
                              !.allocated           = newSize,
                              !.annNodeExpandNotReq = FALSE
                          ]
                      IN  /\ pvc' = newPVC
                          /\ resizerPVC' = newPVC
                          /\ resizerPVCFresh' = TRUE
                          /\ kubeletWorkFresh' = AllKubeletsStale
                          /\ resizerPhase' = "MarkInProgress"
                          /\ resizerTargetSize' = newSize
                          /\ resizerResultSize' = 0
                          /\ UNCHANGED resizerInUseErr
                  ELSE
                      LET newPVC == [pvc EXCEPT
                              !.allocated           = newSize,
                              !.resizeStatus        = IF updateStatus
                                                      THEN "ControllerResizeInProgress"
                                                      ELSE @,
                              !.annNodeExpandNotReq = FALSE
                          ]
                      IN  /\ pvc' = newPVC
                          /\ resizerPVC' = newPVC
                          /\ resizerPVCFresh' = TRUE
                          /\ kubeletWorkFresh' = AllKubeletsStale
                          /\ IF skipInUse THEN
                                 \* expand_and_recover.go:175-180: skip CSI while in-use
                                 /\ resizerPhase' = "Idle"
                                 /\ resizerTargetSize' = 0
                                 /\ resizerResultSize' = 0
                                 /\ UNCHANGED resizerInUseErr
                             ELSE
                                 \* expand_and_recover.go:190: removePVCWithInUseError before CSI
                                 /\ resizerPhase' = "CSICall"
                                 /\ resizerTargetSize' = newSize
                                 /\ resizerResultSize' = 0
                                 /\ resizerInUseErr' = FALSE
              ELSE
                  \* 409 Conflict on RV-checked PatchClaim: abort reconcile
                  /\ UNCHANGED <<pvc, resizerPVC, resizerPVCFresh, kubeletWorkFresh,
                                 resizerPhase, resizerTargetSize, resizerResultSize,
                                 resizerInUseErr>>
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize, resizerPVCap, resizerFinalErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize,
        kubeletLegacyRun, kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

ResizerMarkInProgress ==
    /\ resizerPhase = "MarkInProgress"
    /\ IF resizerPVCFresh THEN
           LET newPVC == [pvc EXCEPT !.resizeStatus = "ControllerResizeInProgress"]
           IN  /\ pvc' = newPVC
               /\ resizerPVC' = newPVC
               /\ resizerPVCFresh' = TRUE
               /\ kubeletWorkFresh' = AllKubeletsStale
               /\ resizerPhase' = "CSICall"
               /\ UNCHANGED <<resizerTargetSize, resizerResultSize>>
       ELSE
           /\ resizerPhase' = "Idle"
           /\ resizerTargetSize' = 0
           /\ resizerResultSize' = 0
           /\ UNCHANGED <<pvc, resizerPVC, resizerPVCFresh, kubeletWorkFresh>>
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize, resizerPVCap, resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize,
        kubeletLegacyRun, kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

(*
 * CSI ControllerExpandVolume (expand_and_recover.go:236-275):
 *   1. ResizerCSISucceed: returns updatedSize >= targetSize (strictly > allowed
 *      when AllowCSIRoundUp = TRUE, modeling storage rounding to GiB/block boundaries).
 *   2. ResizerCSIInfeasible: final + infeasible error -> Write E2a (CAS=false).
 *   3. ResizerCSIFailedPrecondition: OfflineOnly & podRunning -> Write E2b (CAS=false,
 *      sets in-memory finalErrorPVCs and usedPVCs in-use error, keeps resizeStatus).
 *   4. ResizerCSITransientFail: non-final error (DeadlineExceeded/Unavailable),
 *      nondeterministically WITH or WITHOUT having expanded backendSize first!
 *)
ResizerCSISucceed ==
    /\ resizerPhase = "CSICall"
    /\ (~DriverSupportsCtrlExpand \/ ~(OfflineOnly /\ podRunning))
    /\ (~DriverSupportsCtrlExpand \/ resizerTargetSize <= MaxFeasibleSize)
    /\ \E retSize \in Sizes :
           /\ IF DriverSupportsCtrlExpand THEN
                  IF AllowCSIRoundUp THEN
                      retSize >= Max2(backendSize, resizerTargetSize) /\ retSize <= MaxFeasibleSize
                  ELSE
                      retSize = Max2(backendSize, resizerTargetSize)
              ELSE
                  retSize = resizerTargetSize
           /\ backendSize' = IF DriverSupportsCtrlExpand
                             THEN Max2(backendSize, retSize)
                             ELSE backendSize
           /\ resizerResultSize' = retSize
    /\ resizerFinalErr' = FALSE
    /\ resizerPhase' = "UpdatePV"
    /\ UNCHANGED <<
        pvc, pvCap, fsSize,
        resizerPVC, resizerPVCFresh, resizerPVCap, resizerTargetSize, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

ResizerCSIInfeasible ==
    /\ resizerPhase = "CSICall"
    /\ DriverSupportsCtrlExpand
    /\ ~(OfflineOnly /\ podRunning)
    /\ resizerTargetSize > MaxFeasibleSize
    \* Write E2a: markControllerExpansionInfeasible uses addResourceVersionCheck=FALSE!
    /\ LET newPVC == [pvc EXCEPT !.resizeStatus = "ControllerResizeInfeasible"]
       IN  /\ pvc' = newPVC
           /\ resizerPVC' = newPVC
           /\ resizerPVCFresh' = TRUE
           /\ kubeletWorkFresh' = AllKubeletsStale
    /\ resizerFinalErr' = TRUE
    /\ resizerPhase' = "Idle"
    /\ resizerTargetSize' = 0
    /\ resizerResultSize' = 0
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize, resizerPVCap, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize,
        kubeletLegacyRun, kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

ResizerCSIFailedPrecondition ==
    /\ resizerPhase = "CSICall"
    /\ DriverSupportsCtrlExpand
    /\ OfflineOnly /\ podRunning
    \* Write E2b: markControllerExpansionFailedCondition (CAS=false, status unchanged!)
    /\ resizerFinalErr' = TRUE
    /\ resizerInUseErr' = TRUE
    /\ resizerPVC' = pvc
    /\ resizerPVCFresh' = TRUE
    /\ kubeletWorkFresh' = AllKubeletsStale
    /\ resizerPhase' = "Idle"
    /\ resizerTargetSize' = 0
    /\ resizerResultSize' = 0
    /\ UNCHANGED <<
        pvc, pvCap, backendSize, fsSize, resizerPVCap,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize,
        kubeletLegacyRun, kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

ResizerCSITransientFail ==
    /\ resizerPhase = "CSICall"
    /\ DriverSupportsCtrlExpand
    /\ transientFaults < MaxTransientFaults
    \* Nondeterministically either failed before mutating storage or timed out AFTER expanding!
    /\ \E didExpand \in BOOLEAN :
           /\ (didExpand => (resizerTargetSize <= MaxFeasibleSize /\ ~(OfflineOnly /\ podRunning)))
           /\ backendSize' = IF didExpand THEN Max2(backendSize, resizerTargetSize) ELSE backendSize
    \* Non-final error: no API write, clears in-memory finalErrorPVCs (expand_and_recover.go:269)
    /\ resizerFinalErr' = FALSE
    /\ resizerPhase' = "Idle"
    /\ resizerTargetSize' = 0
    /\ resizerResultSize' = 0
    /\ transientFaults' = transientFaults + 1
    /\ UNCHANGED <<
        pvc, pvCap, fsSize,
        resizerPVC, resizerPVCFresh, resizerPVCap, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, nodeInfeasibleHit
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
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase,
        kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
        kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

(*
 * Write E4a (fsResizeRequired=TRUE -> markForPendingNodeExpansion, CAS=true)
 * or E4b (fsResizeRequired=FALSE -> markOverallExpansionAsFinished, CAS=true).
 *   external-resizer/pkg/controller/resize_status.go:70-102, 163-197
 *
 * Notice faithfully from resize_status.go: NEITHER E4a NOR E4b updates
 * pvc.status.allocatedResources even if resizerResultSize > allocated! (H2)
 *)
ResizerUpdatePVC ==
    /\ resizerPhase = "UpdatePVC"
    /\ LET needNode == (~DriverSupportsCtrlExpand \/ NodeExpansionRequired)
       IN  IF resizerPVCFresh THEN
               LET newPVC == IF needNode THEN
                                 [pvc EXCEPT
                                     !.resizeStatus        = "NodeResizePending",
                                     !.condFSResizePending = TRUE,
                                     !.annNodeExpandNotReq = FALSE]
                             ELSE
                                 [pvc EXCEPT
                                     !.capacity            = resizerResultSize,
                                     !.resizeStatus        = "None",
                                     !.condFSResizePending = FALSE,
                                     !.annNodeExpandNotReq = TRUE]
               IN  /\ pvc' = newPVC
                   /\ resizerPVC' = newPVC
                   /\ resizerPVCFresh' = TRUE
                   /\ kubeletWorkFresh' = AllKubeletsStale
           ELSE
               \* 409 Conflict: PV was already updated in E3; resizer will retry
               /\ UNCHANGED <<pvc, resizerPVC, resizerPVCFresh, kubeletWorkFresh>>
    /\ resizerPhase' = "Idle"
    /\ resizerTargetSize' = 0
    /\ resizerResultSize' = 0
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize, resizerPVCap, resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletPhase, kubeletTargetSize,
        kubeletLegacyRun, kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

-----------------------------------------------------------------------------
(*
 * kubelet[n] desiredStateOfWorldPopulator syncs DSOW.persistentVolumeSize
 * from live API Get of PV (desired_state_of_world_populator.go:367-370,567).
 *)
KubeletSyncDSOW(n) ==
    /\ kubeletDSOWSize[n] /= pvCap
    /\ kubeletDSOWSize' = [kubeletDSOWSize EXCEPT ![n] = pvCap]
    /\ UNCHANGED <<
        pvc, pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCFresh, resizerPVCap,
        resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletASOWSize, kubeletPhase, kubeletWorkFresh, kubeletTargetSize,
        kubeletLegacyRun, kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

(*
 * kubelet[n] crash-restart (Stage 3 perturbation):
 *   Drops in-flight node expansion and ephemeral ASOW flags; on restart,
 *   desiredStateOfWorldPopulator re-initializes ASOW claim size from live
 *   pvc.status.capacity (desired_state_of_world_populator.go:372).
 *)
KubeletRestart(n) ==
    /\ restarts < MaxRestarts
    /\ (kubeletPhase[n] /= "Idle" \/ kubeletFailedFinal[n])
    /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "Idle"]
    /\ kubeletWorkFresh'     = [kubeletWorkFresh     EXCEPT ![n] = FALSE]
    /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = 0]
    /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = FALSE]
    /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
    /\ kubeletFailedFinal'   = [kubeletFailedFinal   EXCEPT ![n] = FALSE]
    /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = FALSE]
    /\ kubeletDSOWSize'      = [kubeletDSOWSize      EXCEPT ![n] = pvCap]
    /\ kubeletASOWSize'      = [kubeletASOWSize      EXCEPT ![n] = pvc.capacity]
    /\ restarts' = restarts + 1
    /\ UNCHANGED <<
        pvc, pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCFresh, resizerPVCap,
        resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        podRunning, userOps, transientFaults, nodeInfeasibleHit
       >>

(*
 * kubelet[n] online expansion trigger & precheck + Write K1:
 *   - actual_state_of_world.go:990: triggered when DSOW > ASOW (and podRunning)
 *   - operation_generator.go:2032: live Get of PVC
 *   - operation_generator.go:2072-2095: checkForRecoveryFromExpansion
 *   - node_expander.go:81-160: runPreCheck + MarkNodeExpansionInProgress (K1, CAS=true)
 *)
KubeletStart(n) ==
    /\ podRunning
    /\ kubeletPhase[n] = "Idle"
    /\ kubeletDSOWSize[n] > kubeletASOWSize[n]
    /\ IF OldKubelet THEN
           /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "NodeExpand"]
           /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = kubeletDSOWSize[n]]
           /\ kubeletWorkFresh'     = [kubeletWorkFresh     EXCEPT ![n] = TRUE]
           /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = TRUE]
           /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
           /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = FALSE]
           /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletASOWSize>>
       ELSE
           IF pvc.resizeStatus = "None" /\ pvc.allocated = 0 THEN
               /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "NodeExpand"]
               /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = kubeletDSOWSize[n]]
               /\ kubeletWorkFresh'     = [kubeletWorkFresh     EXCEPT ![n] = TRUE]
               /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = TRUE]
               /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
               /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = FALSE]
               /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletASOWSize>>
           ELSE
               LET newSize == pvc.allocated
                   already == (pvc.capacity >= newSize /\ pvc.resizeStatus = "None")
                   rwxAllow == (already /\ IsRWX /\ ~pvc.annNodeExpandNotReq)
                   markInf  == (pvc.spec /= newSize /\ kubeletFailedFinal[n])
               IN  IF rwxAllow THEN
                       \* node_expander.go:110-114, 151: RWX 2nd node proceeds with
                       \* pvcAlreadyUpdated = TRUE, skipping MarkNodeExpansionInProgress (K1)
                       /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "NodeExpand"]
                       /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = newSize]
                       /\ kubeletWorkFresh'     = [kubeletWorkFresh     EXCEPT ![n] = TRUE]
                       /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = FALSE]
                       /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = TRUE]
                       /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = markInf]
                       /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletASOWSize>>
                   ELSE IF already THEN
                       \* node_expander.go:135-140: non-RWX or annotated -> mark ASOW done
                       /\ kubeletASOWSize' = [kubeletASOWSize EXCEPT ![n] = newSize]
                       /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletPhase,
                                      kubeletWorkFresh, kubeletTargetSize, kubeletLegacyRun,
                                      kubeletAlreadyUpd, kubeletMarkInfOnFail>>
                   ELSE
                       /\ pvc.resizeStatus \in {"NodeResizePending", "NodeResizeInProgress"}
                       \* Write K1: MarkNodeExpansionInProgress (resize_util.go:314-319, CAS=true).
                       \* Only modifies allocatedResourceStatuses["storage"]; if already
                       \* NodeResizeInProgress, StrategicMergePatch is a no-op and kube-apiserver
                       \* does NOT bump resourceVersion.
                       /\ LET changed == (pvc.resizeStatus /= "NodeResizeInProgress")
                          IN  /\ pvc' = [pvc EXCEPT !.resizeStatus = "NodeResizeInProgress"]
                              /\ resizerPVCFresh' = IF changed THEN FALSE ELSE resizerPVCFresh
                              /\ kubeletWorkFresh' = IF changed
                                                     THEN OtherKubeletsStale(n)
                                                     ELSE [kubeletWorkFresh EXCEPT ![n] = TRUE]
                       /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "NodeExpand"]
                       /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = newSize]
                       /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = FALSE]
                       /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
                       /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = markInf]
                       /\ UNCHANGED kubeletASOWSize
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletFailedFinal,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

(*
 * CSI NodeExpandVolume on node `n`:
 *   1. KubeletNodeExpandSucceed: expands fsSize[n] (and backendSize if node-only).
 *   2. KubeletNodeExpandInfeasible: Write K2a (MarkNodeExpansionInfeasible, CAS=false!).
 *      Faithfully models node_expander.go:183-190: NOT guarded by !pvcAlreadyUpdated!
 *   3. KubeletNodeExpandTransientFail: transient timeout with/without fs side effect.
 *)
KubeletNodeExpandSucceed(n) ==
    /\ kubeletPhase[n] = "NodeExpand"
    /\ IF DriverSupportsCtrlExpand
       THEN kubeletTargetSize[n] <= backendSize
       ELSE kubeletTargetSize[n] <= MaxFeasibleSize
    /\ backendSize' = Max2(backendSize, kubeletTargetSize[n])
    /\ fsSize' = [fsSize EXCEPT ![n] = Max2(@, kubeletTargetSize[n])]
    /\ kubeletPhase' = [kubeletPhase EXCEPT ![n] = "Finish"]
    /\ UNCHANGED <<
        pvc, pvCap,
        resizerPVC, resizerPVCFresh, resizerPVCap,
        resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletWorkFresh, kubeletTargetSize,
        kubeletLegacyRun, kubeletAlreadyUpd, kubeletFailedFinal, kubeletMarkInfOnFail,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

KubeletNodeExpandInfeasible(n) ==
    /\ kubeletPhase[n] = "NodeExpand"
    /\ ~kubeletLegacyRun[n]
    /\ \/ (~DriverSupportsCtrlExpand /\ kubeletTargetSize[n] > MaxFeasibleSize)
       \/ (AllowNodeInfeasible /\ ~nodeInfeasibleHit)
    \* Write K2a: MarkNodeExpansionInfeasible (node_expander.go:187, resize_util.go:276)
    \* Uses addResourceVersionCheck = FALSE and has NO `!ne.pvcAlreadyUpdated` guard!
    /\ pvc' = [pvc EXCEPT !.resizeStatus = "NodeResizeInfeasible"]
    /\ resizerPVCFresh'      = FALSE
    /\ kubeletWorkFresh'     = AllKubeletsStale
    /\ kubeletFailedFinal'   = [kubeletFailedFinal   EXCEPT ![n] = TRUE]
    /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "Idle"]
    /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = 0]
    /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = FALSE]
    /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
    /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = FALSE]
    /\ nodeInfeasibleHit'    = IF AllowNodeInfeasible THEN TRUE ELSE nodeInfeasibleHit
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize,
        podRunning, userOps, restarts, transientFaults
       >>

KubeletNodeExpandTransientFail(n) ==
    /\ kubeletPhase[n] = "NodeExpand"
    /\ transientFaults < MaxTransientFaults
    /\ \E didExpand \in BOOLEAN :
           /\ (didExpand => IF DriverSupportsCtrlExpand
                            THEN kubeletTargetSize[n] <= backendSize
                            ELSE kubeletTargetSize[n] <= MaxFeasibleSize)
           /\ backendSize' = IF didExpand THEN Max2(backendSize, kubeletTargetSize[n]) ELSE backendSize
           /\ fsSize' = [fsSize EXCEPT ![n] = IF didExpand THEN Max2(@, kubeletTargetSize[n]) ELSE @]
    /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "Idle"]
    /\ kubeletWorkFresh'     = [kubeletWorkFresh     EXCEPT ![n] = FALSE]
    /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = 0]
    /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = FALSE]
    /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
    /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = FALSE]
    /\ transientFaults' = transientFaults + 1
    /\ UNCHANGED <<
        pvc, pvCap,
        resizerPVC, resizerPVCFresh, resizerPVCap,
        resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletASOWSize, kubeletFailedFinal,
        podRunning, userOps, restarts, nodeInfeasibleHit
       >>

(*
 * Write K3 (GA: MarkNodeExpansionFinishedWithRecovery, CAS=true) or
 * Write K3-old (v1.31.0 legacy: MarkFSResizeFinished with gate=false, CAS=true).
 *)
KubeletFinish(n) ==
    /\ kubeletPhase[n] = "Finish"
    /\ IF kubeletAlreadyUpd[n] THEN
           \* node_expander.go:218-220: PVC already updated by another node (RWX); just update ASOW
           /\ kubeletASOWSize'      = [kubeletASOWSize      EXCEPT ![n] = kubeletTargetSize[n]]
           /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "Idle"]
           /\ kubeletWorkFresh'     = [kubeletWorkFresh     EXCEPT ![n] = FALSE]
           /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = 0]
           /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = FALSE]
           /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
           /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = FALSE]
           /\ UNCHANGED <<pvc, resizerPVCFresh>>
       ELSE IF kubeletWorkFresh[n] THEN
           IF MutSplitStatusPatch = "KubeletFinish" /\ ~kubeletLegacyRun[n] THEN
               /\ pvc' = [pvc EXCEPT
                      !.resizeStatus        = "None",
                      !.condFSResizePending = FALSE
                  ]
               /\ resizerPVCFresh'  = FALSE
               /\ kubeletWorkFresh' = OtherKubeletsStale(n)
               /\ kubeletPhase'     = [kubeletPhase EXCEPT ![n] = "FinishCap"]
               /\ UNCHANGED <<kubeletASOWSize, kubeletTargetSize, kubeletLegacyRun,
                              kubeletAlreadyUpd, kubeletMarkInfOnFail>>
           ELSE
               /\ IF kubeletLegacyRun[n] THEN
                      \* Write K3-old (v1.31.0, RecoverVolumeExpansionFailure=false)
                      /\ pvc' = [pvc EXCEPT
                             !.capacity            = Max2(@, kubeletTargetSize[n]),
                             !.condFSResizePending = FALSE
                             \* BUG #131402: resizeStatus is NOT cleared!
                         ]
                  ELSE
                      \* Write K3 (v1.34.13, MarkNodeExpansionFinishedWithRecovery)
                      /\ pvc' = [pvc EXCEPT
                             !.capacity            = kubeletTargetSize[n],
                             !.resizeStatus        = "None",
                             !.condFSResizePending = FALSE
                         ]
               /\ resizerPVCFresh'      = FALSE
               /\ kubeletWorkFresh'     = AllKubeletsStale
               /\ kubeletASOWSize'      = [kubeletASOWSize      EXCEPT ![n] = kubeletTargetSize[n]]
               /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "Idle"]
               /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = 0]
               /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = FALSE]
               /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
               /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = FALSE]
       ELSE
           \* 409 Conflict on RV-checked PatchPVCStatus: do NOT advance ASOW, retry
           /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "Idle"]
           /\ kubeletWorkFresh'     = [kubeletWorkFresh     EXCEPT ![n] = FALSE]
           /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = 0]
           /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = FALSE]
           /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
           /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = FALSE]
           /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletASOWSize>>
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletFailedFinal,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

KubeletFinishCap(n) ==
    /\ kubeletPhase[n] = "FinishCap"
    /\ IF kubeletWorkFresh[n] THEN
           /\ pvc' = [pvc EXCEPT !.capacity = kubeletTargetSize[n]]
           /\ resizerPVCFresh'  = FALSE
           /\ kubeletWorkFresh' = AllKubeletsStale
           /\ kubeletASOWSize'  = [kubeletASOWSize EXCEPT ![n] = kubeletTargetSize[n]]
       ELSE
           /\ kubeletWorkFresh' = [kubeletWorkFresh EXCEPT ![n] = FALSE]
           /\ UNCHANGED <<pvc, resizerPVCFresh, kubeletASOWSize>>
    /\ kubeletPhase'         = [kubeletPhase         EXCEPT ![n] = "Idle"]
    /\ kubeletTargetSize'    = [kubeletTargetSize    EXCEPT ![n] = 0]
    /\ kubeletLegacyRun'     = [kubeletLegacyRun     EXCEPT ![n] = FALSE]
    /\ kubeletAlreadyUpd'    = [kubeletAlreadyUpd    EXCEPT ![n] = FALSE]
    /\ kubeletMarkInfOnFail' = [kubeletMarkInfOnFail EXCEPT ![n] = FALSE]
    /\ UNCHANGED <<
        pvCap, backendSize, fsSize,
        resizerPVC, resizerPVCap, resizerPhase, resizerTargetSize, resizerResultSize,
        resizerFinalErr, resizerInUseErr,
        kubeletDSOWSize, kubeletFailedFinal,
        podRunning, userOps, restarts, transientFaults, nodeInfeasibleHit
       >>

-----------------------------------------------------------------------------
ResizerProgressStep ==
    \/ ResizerStart
    \/ ResizerMarkInProgress
    \/ ResizerCSISucceed
    \/ ResizerCSIInfeasible
    \/ ResizerCSIFailedPrecondition
    \/ ResizerUpdatePV
    \/ ResizerUpdatePVC

KubeletProgressStep(n) ==
    \/ KubeletStart(n)
    \/ KubeletNodeExpandSucceed(n)
    \/ (KubeletNodeExpandInfeasible(n) /\ ~DriverSupportsCtrlExpand /\ kubeletTargetSize[n] > MaxFeasibleSize)
    \/ KubeletFinish(n)
    \/ KubeletFinishCap(n)

Next ==
    \/ \E s \in Sizes : UserUpdateSpec(s)
    \/ PodStop
    \/ PodStart
    \/ ResizerSyncCache
    \/ ResizerProgressStep
    \/ ResizerCSITransientFail
    \/ ResizerRestart
    \/ \E n \in Nodes :
           \/ KubeletSyncDSOW(n)
           \/ KubeletProgressStep(n)
           \/ KubeletNodeExpandInfeasible(n)
           \/ KubeletNodeExpandTransientFail(n)
           \/ KubeletRestart(n)

Fairness ==
    /\ WF_vars(ResizerSyncCache)
    /\ WF_vars(ResizerProgressStep)
    /\ WF_vars(PodStop)
    /\ WF_vars(PodStart)
    /\ \A n \in Nodes : WF_vars(KubeletSyncDSOW(n))
    /\ \A n \in Nodes : WF_vars(KubeletProgressStep(n))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(*
 * Safety Invariants (docs/design.md)
 *)

\* 1. Quota never charges less than the capacity actually allocated or reported.
QuotaNeverUndercharges ==
    /\ QuotaCharged >= backendSize
    /\ QuotaCharged >= pvc.capacity

\* 2. No volume is shrunk below its actual size, and reported capacity never exceeds backend.
NoShrinkBelowActual ==
    /\ pvc.capacity <= backendSize
    /\ \A n \in Nodes : fsSize[n] <= backendSize
    /\ (pvc.allocated /= 0 => pvc.allocated >= pvc.capacity)
    /\ (DriverSupportsCtrlExpand =>
            /\ pvCap <= backendSize
            /\ (pvc.allocated /= 0 => pvc.allocated >= backendSize))

\* 3. Monotonicity action property: backend volume and every node's filesystem never shrink.
PhysicalMonotonic ==
    [][backendSize' >= backendSize /\ \A n \in Nodes : fsSize'[n] >= fsSize[n]]_vars

(*
 * Liveness Property:
 * Once the user stops editing and bounded faults finish, if the requested size
 * is feasible (no real failure), resizeStatus must eventually be cleared and
 * capacity / every node's filesystem must converge to backendSize (>= spec).
 *
 * Note: Under AllowNodeInfeasible = TRUE, even if a node transiently hit a
 * one-shot infeasible error after another node succeeded (RWX H1), checking
 * `pvc.resizeStatus = "None"` when `pvc.capacity >= pvc.spec` tests whether
 * an already-completed PVC can be permanently stranded in NodeResizeInfeasible.
 *)
LivenessResizeCompletes ==
    <>[] (pvc.spec <= MaxFeasibleSize =>
            /\ pvc.resizeStatus = "None"
            /\ pvc.capacity >= pvc.spec
            /\ pvc.capacity = backendSize
            /\ (NodeExpansionRequired => \A n \in Nodes : fsSize[n] = backendSize))

(*
 * Kubelet quiescence:
 * If the requested size is feasible, every node with the volume mounted must
 * eventually stop seeing desired size > actual size. While DSOW > ASOW holds,
 * the kubelet reconciler (actual_state_of_world.go:990) re-runs
 * ExpandInUseVolume, and each run does a live GET of the PVC
 * (operation_generator.go:2032). When that run returns without an error, no
 * backoff applies, so the loop repeats every reconciler tick (~100 ms); in
 * kind v1.34.11 this was measured at ~10 GET/s per volume
 * (docs/repro-evidence.md, section 4).
 *
 * The model does not distinguish a retry under backoff from a hot loop, so a
 * violation means "never settles"; the repro measures how fast.
 *)
KubeletQuiesces ==
    <>[] ((podRunning /\ pvc.spec <= MaxFeasibleSize) =>
            \A n \in Nodes : kubeletDSOWSize[n] <= kubeletASOWSize[n])

=============================================================================
