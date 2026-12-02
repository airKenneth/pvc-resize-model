# pvc-resize-model

A formal model of Kubernetes' recovery from volume expansion failure
([KEP-1790](https://github.com/kubernetes/enhancements/tree/master/keps/sig-storage/1790-recover-resize-failure),
GA in v1.34), model-checked for crash safety, quota accounting and liveness.

The protocol spans the user, the API server's quota admission, the
external-resizer, the kubelet and the CSI driver, coordinated through
`pvc.status.allocatedResources` and `allocatedResourceStatuses`. Its safety
arguments, such as quota taking `max(spec, allocatedResources)` and status
changes going in one patch, are reasoned by hand in the KEP. This repository
checks them by machine.

Status: stage 3 complete (stages 0–3 verified via `./scripts/run-tlc.sh`;
two upstream bug candidates documented in [docs/findings.md](docs/findings.md),
ready for stage 4 reproduction in `kind`). See [docs/design.md](docs/design.md)
and [docs/state-machine.md](docs/state-machine.md).
