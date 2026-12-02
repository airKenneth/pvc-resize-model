#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TLA2TOOLS="${TLA2TOOLS_JAR:-$ROOT_DIR/.tools/tla2tools.jar}"
SPEC="$ROOT_DIR/spec/PVCResize.tla"
WORKERS="${TLC_WORKERS:-auto}"

# Pinned TLA+ tools: v1.7.4 (TLC 2.19 of 08 August 2024). Results in docs/
# were produced with exactly this jar.
TLA2TOOLS_VERSION="v1.7.4"
TLA2TOOLS_SHA256="936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"

if [[ ! -f "$TLA2TOOLS" ]]; then
  echo "error: tla2tools.jar not found at $TLA2TOOLS" >&2
  echo "Download it with: mkdir -p $ROOT_DIR/.tools && curl -fSL https://github.com/tlaplus/tlaplus/releases/download/$TLA2TOOLS_VERSION/tla2tools.jar -o $ROOT_DIR/.tools/tla2tools.jar" >&2
  exit 2
fi

actual_sha256="$(shasum -a 256 "$TLA2TOOLS" 2>/dev/null || sha256sum "$TLA2TOOLS")"
actual_sha256="${actual_sha256%% *}"
if [[ "$actual_sha256" != "$TLA2TOOLS_SHA256" ]]; then
  echo "error: $TLA2TOOLS has sha256 $actual_sha256, expected $TLA2TOOLS_SHA256 (tla2tools $TLA2TOOLS_VERSION)" >&2
  echo "Set TLA2TOOLS_ALLOW_ANY=1 to run with a different jar anyway." >&2
  [[ "${TLA2TOOLS_ALLOW_ANY:-0}" == "1" ]] || exit 2
fi

run_one() {
  local cfg="$1"
  local expect="$2"        # pass | fail
  local expect_regex="${3:-}"
  local name
  name="$(basename "$cfg" .cfg)"
  local metadir
  metadir="$(mktemp -d "${TMPDIR:-/tmp}/tlc-${name}.XXXXXX")"
  trap 'rm -rf "$metadir"' RETURN

  echo "=== Running TLC: $name (expect: $expect${expect_regex:+ / $expect_regex}) ==="
  local rc=0
  local output
  output="$(java -XX:+UseParallelGC -cp "$TLA2TOOLS" tlc2.TLC \
    -workers "$WORKERS" \
    -deadlock \
    -metadir "$metadir" \
    -config "$cfg" \
    "$SPEC" 2>&1)" || rc=$?

  if [[ "$expect" == "pass" ]]; then
    if [[ "$rc" -ne 0 ]]; then
      echo "$output"
      echo "FAIL: $name expected PASS, got exit code $rc" >&2
      return 1
    fi
    echo "$output" | grep -E "Model checking completed|states generated|Finished in" || true
    echo "PASS: $name"
  else
    if [[ "$rc" -eq 0 ]]; then
      echo "$output"
      echo "FAIL: $name expected counterexample (FAIL), but TLC PASSED" >&2
      return 1
    fi
    if [[ -n "$expect_regex" ]] && ! echo "$output" | grep -Eq "$expect_regex"; then
      echo "$output"
      echo "FAIL: $name failed, but did not match expected pattern: $expect_regex" >&2
      return 1
    fi
    echo "$output" | grep -E "Error:|Temporal properties were violated|Invariant .* is violated|states generated|Finished in" || true
    echo "EXPECTED FAIL (counterexample matched): $name"
  fi
  rm -rf "$metadir"
  trap - RETURN
  echo
}

if [[ $# -ge 1 ]]; then
  cfg="$1"
  expect="${2:-pass}"
  expect_regex="${3:-}"
  run_one "$cfg" "$expect" "$expect_regex"
else
  # Stage 1: Baseline models (must PASS)
  run_one "$ROOT_DIR/spec/MC_Baseline.cfg" "pass"
  run_one "$ROOT_DIR/spec/MC_FeasibleShrink.cfg" "pass"
  run_one "$ROOT_DIR/spec/MC_NodeOnly.cfg" "pass"

  # Stage 1: Calibration on known field bug (#131402 / version skew)
  run_one "$ROOT_DIR/spec/MC_OldKubelet.cfg" "fail" "Temporal properties were violated"

  # Stage 2: Mutations (each MUST produce a counterexample for its target property)
  run_one "$ROOT_DIR/spec/MC_MutQuotaNoMax.cfg" "fail" "Invariant QuotaNeverUndercharges is violated"
  run_one "$ROOT_DIR/spec/MC_MutSplitKubeletPatch.cfg" "fail" "Temporal properties were violated"
  run_one "$ROOT_DIR/spec/MC_MutSplitResizerPatch.cfg" "fail" "Temporal properties were violated"
  run_one "$ROOT_DIR/spec/MC_MutLowerAllocated.cfg" "fail" "Invariant (QuotaNeverUndercharges|NoShrinkBelowActual) is violated"

  # Stage 3: Field perturbations verified safe & live (must PASS)
  run_one "$ROOT_DIR/spec/MC_S3_Restarts.cfg" "pass"
  run_one "$ROOT_DIR/spec/MC_S3_TransientCSI.cfg" "pass"
  run_one "$ROOT_DIR/spec/MC_S3_NodeOnly_Faults.cfg" "pass"
  run_one "$ROOT_DIR/spec/MC_S3_OfflineOnly.cfg" "pass"
  run_one "$ROOT_DIR/spec/MC_S3_RWX_Clean.cfg" "pass"

  # Stage 3: Upstream bug candidates discovered by TLC (see docs/findings.md)
  run_one "$ROOT_DIR/spec/MC_S3_RWX_NodeInfeasible.cfg" "fail" "Temporal properties were violated"
  run_one "$ROOT_DIR/spec/MC_S3_CSIRoundUp_CtrlOnly.cfg" "fail" "Invariant QuotaNeverUndercharges is violated"
  run_one "$ROOT_DIR/spec/MC_S3_CSIRoundUp_WithNode.cfg" "fail" "Invariant QuotaNeverUndercharges is violated"

  # Stage 3: kubelet busy-loop from CSI round-up, without any quota or allocatedResources invariant
  run_one "$ROOT_DIR/spec/MC_S3_CSIRoundUp_CtrlOnly_Loop.cfg" "fail" "Temporal properties were violated"
  run_one "$ROOT_DIR/spec/MC_S3_CSIRoundUp_WithNode_Loop.cfg" "fail" "Temporal properties were violated"
fi
