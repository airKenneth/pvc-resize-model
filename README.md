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

Status: stages 0–4 complete. The TLA+ suite (`./scripts/run-tlc.sh`, 16 configs)
calibrated on `#131402`, verified all Stage 2 mutations, and uncovered two
upstream KEP-1790 bugs in Stage 3 ([docs/findings.md](docs/findings.md)) that
were reproduced live on Kubernetes `v1.34.11` + `external-resizer v2.3.0`
([docs/repro-evidence.md](docs/repro-evidence.md), [repro/](repro/)). See
[docs/design.md](docs/design.md) and [docs/state-machine.md](docs/state-machine.md).
