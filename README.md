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

Status: stage 0, reading the KEP and the controllers. The plan is in
[docs/design.md](docs/design.md).
