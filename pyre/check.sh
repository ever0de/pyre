#!/bin/bash
# pyre pre-merge check: correctness + regression guard + comparison
# Usage: ./pyre/check.sh [--backend dynasm|cranelift] [path/to/pyre]
#
# Required tools:
#   cargo/rustc — install: https://rustup.rs
#   python3     — macOS: brew install python@3.12  | Linux: apt-get install python3
#   pypy3       — macOS: brew install pypy3.10     | Linux: apt-get install pypy3
#                 (optional: pypy timing columns omitted if absent)
#   timeout     — macOS: brew install coreutils    | Linux: built-in coreutils
#   /usr/bin/time -p — macOS: built-in (BSD)      | Linux: apt-get install time

set -euo pipefail

# ── macOS compatibility: alias gtimeout → timeout if only gtimeout present ──
if ! command -v timeout >/dev/null 2>&1; then
    if command -v gtimeout >/dev/null 2>&1; then
        timeout() { gtimeout "$@"; }
    else
        echo "ERROR: 'timeout' not found." >&2
        echo "  macOS: brew install coreutils" >&2
        echo "  Linux: apt-get install coreutils" >&2
        exit 1
    fi
fi

# ── Verify mandatory tools ──
for tool in cargo python3 awk; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "ERROR: required tool '$tool' not found in PATH." >&2
        case "$tool" in
            cargo)   echo "  Install: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh" >&2 ;;
            python3) echo "  macOS: brew install python@3.12  |  Linux: apt-get install python3" >&2 ;;
            awk)     echo "  macOS: part of system  |  Linux: apt-get install gawk" >&2 ;;
        esac
        exit 1
    fi
done

# ── Optional: pypy3 (silently skip pypy timing if absent) ──
HAVE_PYPY3=1
if ! command -v pypy3 >/dev/null 2>&1; then
    HAVE_PYPY3=0
    echo "NOTE: 'pypy3' not found; pypy timing columns will show '-'." >&2
    echo "  macOS: brew install pypy3.10  |  Linux: apt-get install pypy3" >&2
fi

BACKEND=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --backend)
            BACKEND="$2"; shift 2 ;;
        --backend=*|backend=*)
            BACKEND="${1#*=}"; shift ;;
        *)
            break ;;
    esac
done

BENCH=pyre/bench
PASS=0
FAIL=0
RESULTS=()
COMPARISONS=()

CARGO_EXTRA=""
CARGO_BIN="pyre"
PYRE_DEFAULT="./target/release/pyre"
case "$BACKEND" in
    dynasm)
        CARGO_EXTRA="--no-default-features --features dynasm"
        CARGO_BIN="pyre-dynasm"
        PYRE_DEFAULT="./target/release/pyre-dynasm"
        ;;
    cranelift)
        CARGO_EXTRA="--no-default-features --features cranelift"
        CARGO_BIN="pyre-cranelift"
        PYRE_DEFAULT="./target/release/pyre-cranelift"
        ;;
    "")
        ;;  # plain default build keeps using pyre
    *) echo "ERROR: unknown backend '$BACKEND' (use: dynasm, cranelift)"; exit 1 ;;
esac
PYRE="${1:-$PYRE_DEFAULT}"

echo "Building ${CARGO_BIN} (release, backend=${BACKEND:-default})..."
cargo build --release -p pyrex --bin "$CARGO_BIN" $CARGO_EXTRA 2>&1 | tail -1

if [ ! -x "$PYRE" ]; then
    echo "ERROR: build failed"
    exit 1
fi

red()   { printf "\033[31m%s\033[0m" "$1"; }
green() { printf "\033[32m%s\033[0m" "$1"; }
dim()   { printf "\033[2m%s\033[0m" "$1"; }
bold()  { printf "\033[1m%s\033[0m" "$1"; }

# Measure user CPU time (not wall clock) via /usr/bin/time -p
# Handles both GNU time ("user  N.NN\n") and BSD time ("N.NNreal N.NNuser N.NNsys")
time_user() {
    local out
    out=$({ /usr/bin/time -p "$@" >/dev/null; } 2>&1)
    # GNU format: line starting with "user"
    if echo "$out" | grep -q '^user'; then
        echo "$out" | awk '/^user/{printf "%.2f\n", $2}'
    else
        # BSD format: "N.NNreal N.NNuser N.NNsys" on one line
        echo "$out" | sed -E 's/.*[[:space:]]([0-9]+\.[0-9]+)user.*/\1/' | \
            awk '{printf "%.2f\n", $1}'
    fi
}

# run_bench NAME SCRIPT TIMEOUT [MAX_SEC] [beat_cpython_margin] [beat_pypy_margin]
run_bench() {
    local name="$1" script="$2" timeout="$3" max_sec="${4:-}" beat_cpython="${5:-}" beat_pypy="${6:-}"
    printf "  %-20s" "$name"

    local cpython_output
    if ! cpython_output="$(python3 "$script")"; then
        RESULTS+=("$(red "FAIL") $name  cpython crash (exit $? from python)")
        printf "$(red WRONG)  CPython execution failed\n"
        FAIL=$((FAIL + 1))
        COMPARISONS+=("$(printf '  %-20s  cpython %5ss  pypy %5ss  pyre  FAIL' "$name" "-" "-")")
        return
    fi

    # Measure cpython/pypy user CPU time
    local t_cpython t_pypy
    t_cpython=$(time_user python3 "$script")
    if [ "$HAVE_PYPY3" = "1" ]; then
        t_pypy=$(time_user pypy3 "$script")
    else
        t_pypy=""
    fi

    # Measure pyre: capture output and user CPU time separately
    local output
    output=$(timeout "$timeout" "$PYRE" "$script" 2>/dev/null) || {
        local code=$?
        if [ $code -eq 124 ]; then
            RESULTS+=("$(red "FAIL") $name  timeout (>${timeout}s)")
            printf "$(red TIMEOUT)\n"
        else
            RESULTS+=("$(red "FAIL") $name  crash (exit $code)")
            printf "$(red "CRASH") (exit $code)\n"
        fi
        FAIL=$((FAIL + 1))
        COMPARISONS+=("$(printf '  %-20s  cpython %5ss  pypy %5ss  pyre  FAIL' "$name" "$t_cpython" "$t_pypy")")
        return
    }
    local elapsed
    elapsed=$(time_user "$PYRE" "$script")

    # Compute pyre/pypy ratio for comparison table
    local ratio
    if [ -n "$t_pypy" ] && [ -n "$elapsed" ]; then
        ratio=$(python3 -c "print('%.1fx' % ($elapsed / $t_pypy) if float('$t_pypy') > 0 else 'N/A')" 2>/dev/null || echo "N/A")
    else
        ratio="N/A"
    fi

    if [ "$output" != "$cpython_output" ]; then
        RESULTS+=("$(red "FAIL") $name  wrong output")
        local expected_preview actual_preview
        expected_preview=$(echo "$cpython_output" | head -c 60)
        actual_preview=$(echo "$output" | head -c 60)
        printf "$(red WRONG)  got: %s expected: %s\n" "$actual_preview" "$expected_preview"
        FAIL=$((FAIL + 1))
        COMPARISONS+=("$(printf '  %-20s  cpython %5ss  pypy %5ss  pyre  WRONG' "$name" "$t_cpython" "$t_pypy")")
        return
    fi

    if [ -n "$max_sec" ]; then
        local over
        over=$(python3 -c "print('yes' if $elapsed > $max_sec else 'no')")
        if [ "$over" = "yes" ]; then
            RESULTS+=("$(red "FAIL") $name  ${elapsed}s > ${max_sec}s limit")
            printf "$(red SLOW)  ${elapsed}s (limit ${max_sec}s)\n"
            FAIL=$((FAIL + 1))
            COMPARISONS+=("$(printf '  %-20s  cpython %5ss  pypy %5ss  pyre %5ss  (%s vs pypy)' "$name" "$t_cpython" "$t_pypy" "$elapsed" "$ratio")")
            return
        fi
    fi

    if [ -n "$beat_cpython" ]; then
        local slower margin="$beat_cpython"
        slower=$(python3 -c "print('yes' if $elapsed > $t_cpython * $margin else 'no')")
        if [ "$slower" = "yes" ]; then
            RESULTS+=("$(red "FAIL") $name  ${elapsed}s > cpython ${t_cpython}s x${margin}")
            printf "$(red "SLOWER")  pyre ${elapsed}s > cpython ${t_cpython}s x${margin}\n"
            FAIL=$((FAIL + 1))
            COMPARISONS+=("$(printf '  %-20s  cpython %5ss  pypy %5ss  pyre %5ss  (%s vs pypy)' "$name" "$t_cpython" "$t_pypy" "$elapsed" "$ratio")")
            return
        fi
    fi

    if [ -n "$beat_pypy" ] && [ -n "$t_pypy" ]; then
        local slower margin="$beat_pypy"
        slower=$(python3 -c "print('yes' if $elapsed > $t_pypy * $margin else 'no')")
        if [ "$slower" = "yes" ]; then
            RESULTS+=("$(red "FAIL") $name  ${elapsed}s > pypy ${t_pypy}s x${margin}")
            printf "$(red "SLOWER")  pyre ${elapsed}s > pypy ${t_pypy}s x${margin}\n"
            FAIL=$((FAIL + 1))
            COMPARISONS+=("$(printf '  %-20s  cpython %5ss  pypy %5ss  pyre %5ss  (%s vs pypy)' "$name" "$t_cpython" "$t_pypy" "$elapsed" "$ratio")")
            return
        fi
    fi

    RESULTS+=("$(green "PASS") $name  ${elapsed}s")
    printf "$(green PASS)  ${elapsed}s\n"
    PASS=$((PASS + 1))
    COMPARISONS+=("$(printf '  %-20s  cpython %5ss  pypy %5ss  pyre %5ss  (%s vs pypy)' "$name" "$t_cpython" "$t_pypy" "$elapsed" "$ratio")")
}

echo ""
bold "pyre pre-merge check"; echo ""
echo "binary: $PYRE  backend: ${BACKEND:-cranelift}"
echo ""

# Warm up: cold run to prime disk/CPU caches (results discarded)
printf "  %-20s" "(warmup)"
python3 "$BENCH/int_loop.py" >/dev/null 2>&1 || true
[ "$HAVE_PYPY3" = "1" ] && pypy3 "$BENCH/int_loop.py" >/dev/null 2>&1 || true
"$PYRE" "$BENCH/int_loop.py" >/dev/null 2>&1 || true
printf "$(dim done)\n"

#                NAME             SCRIPT                         TIMEOUT  MAX_SEC  BEAT_CPYTHON
run_bench       "int_loop"       "$BENCH/int_loop.py"            5       ""       1       1.5
run_bench       "float_loop"     "$BENCH/float_loop.py"          5       ""       1       3.0
run_bench       "fib_loop"       "$BENCH/fib_loop.py"            5       ""       1
run_bench       "inline_helper"  "$BENCH/inline_helper.py"       5       ""       1       1.5
run_bench       "fib_recursive" "$BENCH/fib_recursive.py"        5       ""       1       8
run_bench       "nested_loop"    "$BENCH/nested_loop.py"         5       ""       1       2
run_bench       "raise_catch"   "$BENCH/raise_catch_loop.py"     6
run_bench       "spectral_norm" "$BENCH/spectral_norm.py"       10      ""       15
run_bench       "nbody"          "$BENCH/nbody_50k.py"           5       ""       11
run_bench       "fannkuch"       "$BENCH/fannkuch.py"          5

echo ""
echo "─────────────────────────────────"
for r in "${RESULTS[@]}"; do echo "  $r"; done
echo "─────────────────────────────────"

if [ $FAIL -gt 0 ]; then
    echo "$(red "FAILED"): $FAIL failed, $PASS passed"
    exit 1
fi

echo "$(green "ALL PASSED"): $PASS/$PASS"
echo ""
bold "Comparison"; echo ""
printf '  %-20s  %10s  %9s  %9s  %s\n' "benchmark" "cpython" "pypy" "pyre" ""
echo "  ──────────────────────────────────────────────────────────────────"
for c in "${COMPARISONS[@]}"; do echo "$c"; done
echo ""
exit 0
