#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TLA2TOOLS="${TLA2TOOLS_JAR:-$ROOT_DIR/.tools/tla2tools.jar}"
SPEC="$ROOT_DIR/spec/PVCResize.tla"
WORKERS="${TLC_WORKERS:-auto}"

if [[ ! -f "$TLA2TOOLS" ]]; then
  echo "error: tla2tools.jar not found at $TLA2TOOLS" >&2
  echo "Download it with: curl -fSL https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar -o $ROOT_DIR/.tools/tla2tools.jar" >&2
  exit 2
fi

run_one() {
  local cfg="$1"
  local expect="$2" # pass | fail
  local name
  name="$(basename "$cfg" .cfg)"
  local metadir
  metadir="$(mktemp -d "${TMPDIR:-/tmp}/tlc-${name}.XXXXXX")"
  trap 'rm -rf "$metadir"' RETURN

  echo "=== Running TLC: $name (expect: $expect) ==="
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
    echo "$output" | grep -E "Error:|Temporal properties were violated|Invariant .* is violated|states generated|Finished in" || true
    echo "EXPECTED FAIL (calibrated counterexample found): $name"
  fi
  rm -rf "$metadir"
  trap - RETURN
  echo
}

if [[ $# -ge 1 ]]; then
  cfg="$1"
  expect="${2:-pass}"
  run_one "$cfg" "$expect"
else
  run_one "$ROOT_DIR/spec/MC_Baseline.cfg" "pass"
  run_one "$ROOT_DIR/spec/MC_FeasibleShrink.cfg" "pass"
  run_one "$ROOT_DIR/spec/MC_NodeOnly.cfg" "pass"
  run_one "$ROOT_DIR/spec/MC_OldKubelet.cfg" "fail"
fi
