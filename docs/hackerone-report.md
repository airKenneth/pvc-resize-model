# HackerOne submission — kubelet busy-loop after CSI expansion round-up

Program: hackerone.com/kubernetes

| Field | Value |
|---|---|
| Asset | `https://github.com/kubernetes/kubernetes` |
| Weakness | CWE-400: Uncontrolled Resource Consumption |
| Severity | CVSS `AV:N/AC:H/PR:L/UI:N/S:U/C:N/I:N/A:L` = 3.1, Low (their call) |
| Title | kubelet busy-loops without backoff and exhausts its API rate limit after CSI expansion rounds up capacity |
| Attachment | `pvc-resize-repro-v1.37.0.zip` (`repro/` + `docs/repro-evidence.md`, no `.tools/`) |
| Reporter name | Tianyu Zhu |

---

## Summary
If a CSI driver's ControllerExpandVolume returns capacity_bytes larger than
requested (e.g. rounding up to whole GiB), pv.spec.capacity is set to the
returned size while pvc.status.allocatedResources stays at the requested size.
The kubelet's desired size (from pv.spec.capacity,
desired_state_of_world_populator.go) then stays above its actual size, which
NodeExpander sets from allocatedResources (operation_generator.go). Every
reconciler tick re-runs ExpandInUseVolume, which does a live GET of the PVC
and returns without an error, so no backoff applies: ~10 GET pvc/s per volume,
indefinitely. A user who can resize PVCs can trigger it by requesting a size
the driver rounds up.

## Steps To Reproduce
Tested on kind with Kubernetes v1.37.0 (unmodified), csi-resizer v2.3.1,
csi-driver-host-path v1.18.0. The only non-upstream piece is a small gRPC
proxy in front of the hostpath driver that rounds ControllerExpandVolume up by
100Mi (attached, repro/csi-proxy).

1. `SETUP_ONLY=1 ./repro/run-all.sh` (3-node kind cluster, hostpath driver
   behind the proxy).
2. Create a 100Mi PVC on csi-hostpath-sc and a pod using it; patch the PVC
   to 200Mi.
3. Observe: PV capacity 300Mi, PVC allocatedResources 200Mi, no resize
   status, no events.
4. On the pod's node, `storage_operation_duration_seconds_count{operation_name="volume_fs_resize"}`
   grows by ~10/s, and the API server's
   `apiserver_request_total{resource="persistentvolumeclaims",verb="GET"}`
   grows by the same amount. `./repro/control-busy-loop.sh` runs this with
   controls (idle cluster, same driver without round-up: no loop).
5. `./repro/control-rate-limit.sh` puts 10 and 40 such volumes on one node
   and measures the kubelet's rate limiter wait and pod startup time.

## Impact
The loop is capped by the kubelet's kubeAPIQPS (default 50), but it uses up
that budget. With 40 looping volumes on one node, the kubelet's mean rate
limiter wait was 744 ms and pod startup on that node went from 0.6 s to 4.0 s,
while another node stayed near 0.9 s. A tenant who can resize PVCs can thus
persistently degrade the kubelet for all pods on the nodes where their
volumes are mounted, including other tenants' pods, until the PVCs are fixed
by an administrator.

## Supporting Material
Attached: reproduction scripts, CSI proxy source, measurements
(repro-evidence.md, sections 4–6; section 6 is the v1.37.0 rerun). Root cause
in code:
- external-resizer pkg/controller/resize_status.go:
  markForPendingNodeExpansion / markOverallExpansionAsFinished do not raise
  allocatedResources to the size the driver returned
- kubelet operation_generator.go: target size taken from allocatedResources,
  desired size from pv.spec.capacity; node_expander.go returns success
  without changing the actual size, so the reconciler retries immediately
