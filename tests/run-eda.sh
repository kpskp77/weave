#!/usr/bin/env bash
# Real-simulator (Synopsys VCS) run of an SVDPI payload library. The xmake side is a phony
# target with on_run (see xmake.lua), the same arrangement as the simlog project:
#
#   xmake run weave_smoke_svdpi_vcs      # payload: libweave_smoke_svdpi    (tests/ bodies)
#   xmake run weave_smoke_fatal_svdpi_vcs # payload: libweave_fatal_svdpi   (fatal path, inverted
#                                         #   judgement, see --expect-fatal)
#   xmake run weave_smoke_fatal_user_svdpi_vcs # payload: libweave_fatal_user_svdpi (weave::fatal,
#                                         #   inverted judgement)
#   xmake run weave_examples_svdpi_vcs   # payload: libweave_examples_svdpi  (examples/ programs)
#
# Usage:
#   tests/run-eda.sh <payload.so>
#   tests/run-eda.sh --expect-fatal [--expect <text>]... <payload.so>
#
# --expect-fatal inverts the judgement: the payload deliberately ends the run (a contract violation
# in tests/fatal_semantics.cpp, or a caller's own weave::fatal in tests/fatal_user_semantics.cpp),
# so the run must be terminated by the package's $fatal with the core's "weave: fatal:" headline and
# must never print the pass marker. Anything else is a failure — a fatal path that is caught or
# swallowed has to be visible as one. Each --expect <text> adds a fixed-string match the log must
# also satisfy (the payload's own wording and the identity that declared it).
#
# Flow: locate vcs ($VCS_HOME/bin/vcs or PATH) → compile sv/weave_pkg.sv (which includes the
# sv/weave_*.svh fragments, hence +incdir) + tests/weave_tb.sv
# in a dedicated work directory next to the payload → run simv with the payload via
# -sv_root/-sv_lib → judge Pass by the output marker "WEAVE TEST PASSED" (the $fatal failure
# path in the tb does not necessarily exit non-zero, so the marker is authoritative).
#
# Skipped (exit 0) when vcs is not on PATH, so the target is safe to run everywhere (without
# a simulator the SVDPI regression degrades to a compile-only check, see AGENTS.md).
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/.." && pwd)
expect_fatal=0
expects=()
while [[ $# -gt 0 ]]; do
  case "$1" in
  --expect-fatal)
    expect_fatal=1
    shift
    ;;
  --expect)
    if [[ $# -lt 2 ]]; then
      echo "[svdpi-test] --expect needs a text argument" >&2
      exit 2
    fi
    expects+=("$2")
    shift 2
    ;;
  *)
    break
    ;;
  esac
done
lib=${1:-}

# Locate vcs exactly the way the old C++ driver did: $VCS_HOME/bin/vcs first, then PATH.
vcs=""
if [[ -n ${VCS_HOME:-} && -x $VCS_HOME/bin/vcs ]]; then
  vcs=$VCS_HOME/bin/vcs
else
  vcs=$(command -v vcs || true)
fi
if [[ -z $vcs ]]; then
  echo "[svdpi-test] skipped: no vcs on PATH (the SVDPI backend is only verified in a simulator)"
  exit 0
fi
if [[ -z $lib || ! -f $lib ]]; then
  echo "[svdpi-test] usage: run-eda.sh [--expect-fatal] [--expect <text>]... <payload.so>" >&2
  exit 2
fi
lib=$(cd -- "$(dirname -- "$lib")" && pwd)/$(basename -- "$lib")
libdir=$(dirname -- "$lib")
base=$(basename -- "$lib" .so) # -sv_lib base name (keeps the lib prefix, drops .so)

# A fresh compile every run, so a stale simv cannot cause a false positive. The work tree
# lives next to the payload, inside xmake's build directory; VCS drops simv in the CWD, so
# the run happens there too.
work="$libdir/svdpi_work_$base"
rm -rf -- "$work"
mkdir -p -- "$work"

echo "[svdpi-test] compiling $base (vcs: $vcs)"
if ! (cd "$work" &&
  timeout 900 "$vcs" -full64 -sverilog -LDFLAGS "-Wl,--export-dynamic" \
    "+incdir+$root/sv" "$root/sv/weave_pkg.sv" "$root/tests/weave_tb.sv" >compile.log 2>&1 </dev/null); then
  echo "[svdpi-test] FAIL: vcs compile failed, see $work/compile.log" >&2
  tail -n 8 "$work/compile.log" >&2
  exit 2
fi

echo "[svdpi-test] running simv (-sv_lib $base)"
simv_status=0
# The payload links libweave.so; -sv_root resolves the payload itself, not its dependency, and the
# payload carries no rpath. Put the build directory on the loader path for this run.
export LD_LIBRARY_PATH="$libdir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
(cd "$work" && timeout 300 ./simv -sv_root "$libdir" -sv_lib "$base" \
  >simv.log 2>&1 </dev/null) || simv_status=$?
cat "$work/simv.log"

if [[ $expect_fatal == 1 ]]; then
  # Inverted judgement (see the header): the pass marker must be absent, the fatal headline present.
  # The exit status is deliberately not required to be non-zero: VCS is not documented to fail every
  # $fatal flow, so the markers stay authoritative, exactly as they are for the normal judgement.
  if grep -q "WEAVE TEST PASSED" "$work/simv.log"; then
    echo "[svdpi-test] FAIL: the run reached the pass marker instead of dying on the fatal path" >&2
    exit 1
  fi
  if ! grep -q "weave: fatal:" "$work/simv.log"; then
    echo "[svdpi-test] FAIL: no 'weave: fatal:' headline, see $work/simv.log" >&2
    exit 1
  fi
  for want in ${expects[@]+"${expects[@]}"}; do
    if ! grep -qF -- "$want" "$work/simv.log"; then
      echo "[svdpi-test] FAIL: the log lacks the expected text: $want" >&2
      exit 1
    fi
  done
  echo "[svdpi-test] ok $base (fatal path: the run was terminated)"
  exit 0
fi

if [[ $simv_status -ne 0 ]]; then
  echo "[svdpi-test] FAIL: simv exited non-zero, see $work/simv.log" >&2
  exit 1
fi

if ! grep -q "WEAVE TEST PASSED" "$work/simv.log"; then
  echo "[svdpi-test] FAIL: pass marker missing, see $work/simv.log" >&2
  exit 1
fi
echo "[svdpi-test] ok $base"
