# Design

## Why this protocol

KEP-1790 lets a user lower a PVC's requested size after an expansion fails.
It was alpha in v1.23 and GA in v1.34, and it is on by default in current
clusters. Five parties take part: the user, quota admission in the API
server, the external-resizer, the kubelet and the CSI driver. They see the
claim through caches that may be stale, and any of them can restart between
two writes.

Two of the KEP's correctness arguments are informal:

- quota is charged on `max(pvc.spec.resources, pvc.status.allocatedResources)`,
  so expanding, failing and shrinking cannot evade it;
- the resizer and the kubelet change `pvc.status` in one patch each, to
  avoid races.

The protocol has already had liveness bugs in the field:
[kubernetes/kubernetes#131402](https://github.com/kubernetes/kubernetes/issues/131402)
(`NodeResizePending` left behind after a successful node expansion) and a
[version-skew advisory](https://groups.google.com/a/kubernetes.io/g/sig-storage/c/ghErMRsLyQI)
(expansion stuck with a v1.32 control plane and older kubelets, fixed in
1.33.1, 1.32.5 and 1.31.9).

No formal model of it has been found so far; that search is part of stage 0.

## Stages

0. **Source.** Read the KEP, the external-resizer's expansion and recovery
   logic and the kubelet's node expansion. Write down the state machine of
   `allocatedResources` and `allocatedResourceStatuses`, with every write
   and the cache it was decided from. Confirm the status values from the API
   types, not from secondary sources. Search the literature and the issue
   trackers again for prior models.
1. **Model, calibrated on a known bug.** A TLA+ (or Quint) model of the
   claim's spec and status, each controller's cached view, and the real sizes
   of the backend volume and the filesystem. An option for an old kubelet
   that does not know the new status fields; TLC must rediscover the
   version-skew bug from it. A model that finds a known bug is evidence that
   it describes the real protocol.
2. **Mutations.** Each deliberately wrong variant must give a counterexample:
   quota without the `max`; a status update split into two patches; the
   resizer lowering `allocatedResources` below a size already reached. A
   mutation that survives means an invariant is too weak.
3. **The unknown.** Add the perturbations the field has not been checked
   against: a controller restarting between writes, stale informer caches,
   the user shrinking a request while node expansion is in flight, a
   multi-node (RWX) volume, offline-only drivers. Invariants:
   - quota never charges less than the capacity actually allocated;
   - no volume is shrunk below its actual size;
   - without a real failure, the resize status is eventually cleared.
4. **Upstream.** Reproduce each counterexample in kind with
   csi-driver-host-path and fault injection before reporting it. Optionally,
   check traces of the real controllers against the model.

## Method

People write the model's actions and invariants and review every change to
them; the model checker decides. Tooling around it (fault injection, trace
conversion, reproductions) may be written with models.

## Open

- TLA+ with TLC, or Quint with its simulator and Apalache.
- How much of the CSI driver to model: a driver that may fail, succeed late
  or report a smaller size than asked.
