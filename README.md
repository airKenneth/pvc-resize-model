# pvc-resize-model

A machine-checked **TLA+ model of Kubernetes volume-expansion recovery**
([KEP-1790](https://github.com/kubernetes/enhancements/tree/master/keps/sig-storage/1790-recover-resize-failure),
GA in v1.34) that found **two upstream bugs** by model checking — then reproduced
both on a live cluster.

![spec: TLA+](https://img.shields.io/badge/spec-TLA%2B-blue)
![TLC: 18 configs](https://img.shields.io/badge/TLC-18%20configs-success)
![Kubernetes KEP-1790](https://img.shields.io/badge/Kubernetes-KEP--1790-326ce5)
![reproduced on v1.34.11 and v1.37.0](https://img.shields.io/badge/reproduced-v1.34.11%20%26%20v1.37.0-brightgreen)

[Findings](docs/findings.md) · [Live reproduction](docs/repro-evidence.md) · [Design](docs/design.md) · [The spec](spec/PVCResize.tla)

The KEP coordinates the user, the API server's quota admission, the external-resizer,
the kubelet and the CSI driver through `pvc.status.allocatedResources` and
`allocatedResourceStatuses`. Its safety arguments — quota charging
`max(spec, allocatedResources)`, status changes landing in one patch — are
argued by hand in the KEP. This repository checks them by machine, and two of
them do not hold.

## Quickstart

Requires Java 11+. The run script pins TLA+ tools v1.7.4 and verifies its checksum.

```bash
git clone https://github.com/airKenneth/pvc-resize-model && cd pvc-resize-model
mkdir -p .tools
curl -fSL https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar -o .tools/tla2tools.jar
./scripts/run-tlc.sh
```

The suite runs 18 configs: 8 proven safe and live, 10 that must produce a
counterexample (4 known-bug calibrations and mutations, plus the 6 that
witness the two findings). The script fails if any config does not match its
expected verdict.

## What the model found

Both bugs were first produced as TLC counterexamples, then reproduced live
([docs/repro-evidence.md](docs/repro-evidence.md), [repro/](repro/)).

### Finding 2 — CSI round-up becomes an unprivileged, cluster-internal DoS

When a CSI driver's `ControllerExpandVolume` returns a capacity larger than
requested (rounding up to a whole GiB, say), `pv.spec.capacity` is raised but
`pvc.status.allocatedResources` is left at the requested size. The kubelet's
desired size (from `pv.spec.capacity`) then stays permanently above the actual
size it sets (from `allocatedResources`). Every reconciler tick re-runs
`ExpandInUseVolume`, each doing a live `GET` of the PVC and returning without
error — so **no backoff ever applies**: roughly 10 `GET pvc`/s per volume,
forever. A tenant who can resize a PVC can trigger it by requesting a size the
driver rounds up, using up the node's kube-API budget and slowing every pod on
the node. Quota is also undercharged, because it is computed from the
too-small `allocatedResources`. *(Submitted to the Kubernetes HackerOne
program.)*

### Finding 1 — RWX multi-node expansion strands the PVC and busy-loops

For a ReadWriteMany volume mounted on several nodes, a node that fails
`NodeExpandVolume` after another node has already finished overwrites the
completed PVC status with `NodeResizeInfeasible`, then retries at ~10 Hz. The
volume is stranded even though one node expanded it successfully.

## Proof it bites: the DoS is measurable

On a 3-node `kind` cluster (Kubernetes v1.37.0), with N round-up volumes
looping on one node and the kubelet at its default 50 QPS budget, pod startup
on that node degrades while an untouched node stays flat:

| looping volumes | kubelet rate-limiter wait | pod startup, loop node | pod startup, control node |
|---|---:|---:|---:|
| 0 | 0 ms | 0.6 s | 0.6 s |
| 10 | 145 ms | 1.6 s | 0.6 s |
| 40 | 744 ms | 4.0 s | 0.9 s |

Isolated controls confirm the cause: the same driver *without* round-up, and
an idle cluster, show zero loop activity. Full method and raw output in
[docs/repro-evidence.md](docs/repro-evidence.md).

## How the protocol is modeled

```mermaid
flowchart LR
  User -->|patch spec.requests| API[API server + quota admission]
  API -->|ControllerExpand| Resizer[external-resizer]
  Resizer -->|writes allocatedResources| API
  Resizer -->|grpc| CSIc[CSI controller]
  API -->|desired vs actual size| Kubelet
  Kubelet -->|NodeExpandVolume| CSIn[CSI node]
```

`PVCResize.tla` (~1000 lines) models each actor's writes to the shared PVC/PV
status as atomic steps, with faults layered on top: resizer and kubelet
restarts, transient CSI errors, offline expansion, version skew, and RWX
multi-node races. Invariants cover crash safety and quota accounting; temporal
properties cover liveness and kubelet quiescence.

<details>
<summary>Suite layout and how a finding is witnessed</summary>

- **Stage 1** — baselines that must pass, plus a calibration on a known field
  bug (`#131402`, kubelet/resizer version skew) that must fail.
- **Stage 2** — four mutations of the spec, each of which must break a specific
  named property, proving the invariants have teeth.
- **Stage 3** — field perturbations. Five pass; the RWX and CSI-round-up
  configs produce the counterexamples behind the two findings. A `_Loop`
  variant of each round-up config isolates the kubelet busy-loop as a
  temporal-property violation independent of quota.

Every config, its expected verdict, and the matching source lines are in
[docs/findings.md](docs/findings.md). The source-derived write inventory the
model is built from is in [docs/state-machine.md](docs/state-machine.md).
</details>

## Scope and honesty

- The TLA+ model is an abstraction of the source, not the source. It is built
  from a documented write inventory ([docs/state-machine.md](docs/state-machine.md))
  and calibrated against a known field bug, but a model can only check what it
  models.
- The round-up trigger is reproduced with a small gRPC proxy in front of
  `csi-driver-host-path` ([repro/csi-proxy](repro/csi-proxy)). That real
  storage drivers round capacity up is argued from their code, not tested here
  against a specific cloud driver.
- Findings were reproduced on Kubernetes v1.34.11 (`external-resizer` v2.3.0)
  and again on v1.37.0 (`external-resizer` v2.3.1); code paths are unchanged on
  current releases.

No license file is included; this is a research artifact, not a package to
depend on.
