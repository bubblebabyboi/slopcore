#!/usr/bin/env bash
# Run Slopcore CL tests in the aws-fpga HDK XSIM environment (issue #54).
#
#   fpga/scripts/sim_cl_slop.sh [--reference-core] [--vector|--no-vector] [--mmu|--no-mmu]
#                              [--dcache-kib 32|128] <fw_dir> <test> [<test> ...]
#
# The CL has the out-of-order core with the FPGA settings, as in the image, or
# the reference core with the same settings. The vector, data cache and MMU switches
# work as in build_cl_slop.sh.
# <fw_dir> holds the firmware images the tests load through PCIS:
#   cpu_soc_test.bin fpga_smoke_test.bin f2_platform_test.bin
#                              (make -C sim on the dev machine:
#                               build/soc-tests/*.bin)
#   fw_jump.bin slop.dtb s_hello.bin   (scripts/build_opensbi.sh /
#                               make soc: build/linux/), test_slop_hello only
# fpga_smoke_uart_in.txt is taken from sw/fpga-tests/.
# Tests: test_slop_regs test_slop_cpu test_slop_smoke test_slop_hello
#        test_slop_platform test_slop_host_cosim
# Logs: fpga/cl_slop/verif/sim/xsim/<test>_sv_fast/<test>.log
# Run every requested test and fail if any make or fresh test log fails.
set -euo pipefail
REFERENCE_CORE=
VECTOR=
MMU=
DCACHE_KIB=
while :; do
  case "${1:-}" in
    --reference-core) REFERENCE_CORE=1; shift ;;
    --vector) VECTOR=1; shift ;;
    --no-vector) VECTOR=0; shift ;;
    --mmu|--no-mmu)
      [ -z "$MMU" ] || { echo "choose --mmu or --no-mmu only once" >&2; exit 2; }
      if [ "$1" = --mmu ]; then MMU=1; else MMU=0; fi
      shift ;;
    --dcache-kib)
      [ -z "$DCACHE_KIB" ] || { echo "choose --dcache-kib only once" >&2; exit 2; }
      case "${2:-}" in
        32|128) DCACHE_KIB=$2 ;;
        *) echo "--dcache-kib expects 32 or 128" >&2; exit 2 ;;
      esac
      shift 2 ;;
    --*) echo "unknown option $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
if [[ -n "$REFERENCE_CORE" && "$DCACHE_KIB" == 128 ]]; then
  echo "--dcache-kib 128 requires the out-of-order core" >&2
  exit 2
fi
[ $# -ge 2 ] || { sed -n 2,21p "$0"; exit 2; }
FW_SRC="$(cd "$1" && pwd)"; shift
TESTS=("$@")
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AWS_FPGA_REPO_DIR="${AWS_FPGA_REPO_DIR:-$HOME/src/project_data/aws-fpga}"
export CL_DIR="$REPO/fpga/cl_slop"
mkdir -p "$CL_DIR/verif/fw"
cp -f "$FW_SRC"/* "$CL_DIR/verif/fw/" 2>/dev/null || true
cp -f "$REPO/sw/fpga-tests/fpga_smoke_uart_in.txt" "$CL_DIR/verif/fw/"
set +euo pipefail
cd "$AWS_FPGA_REPO_DIR"
set --  # hdk_setup.sh reads positional args
# shellcheck disable=SC1091
source hdk_setup.sh > /dev/null 2>&1
set -euo pipefail
[ -n "${HDK_COMMON_DIR:-}" ] || { echo "hdk_setup.sh failed" >&2; exit 1; }
cd "$CL_DIR/verif/scripts"
status=0
for t in "${TESTS[@]}"; do
  s=$(date +%s)
  if [[ ! "$t" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
    echo "invalid test name: $t" >&2
    status=1
    continue
  fi
  log="$CL_DIR/verif/sim/xsim/${t}_sv_fast/$t.log"
  # The HDK reuses this path across builds. Save the old result before
  # make so an absent, failed or skipped run cannot inherit an earlier pass.
  if [[ -e "$log" || -L "$log" ]]; then
    if [[ ! -f "$log" || -L "$log" ]] || ! prior=$(mktemp "$log.previous.XXXXXXXX") || ! mv "$log" "$prior"; then
      echo "$t: cannot archive previous result $log" >&2
      status=1
      continue
    fi
  fi
  if ! make "$t" AXI_MEMORY_MODEL=1 REFERENCE_CORE=$REFERENCE_CORE VECTOR=$VECTOR MMU=$MMU \
      DCACHE_KIB="${DCACHE_KIB:-32}" > "$CL_DIR/verif/$t.make.log" 2>&1; then
    res="MAKE FAILED (see $CL_DIR/verif/$t.make.log)"
    status=1
  elif [[ ! -f "$log" || -L "$log" ]] || ! res=$(awk '
    /TEST FAILED/ { failed=1 }
    /TEST PASSED/ { pass=$0 }
    END { if (failed || !pass) exit 1; print pass }
  ' "$log"); then
    res="TEST FAILED or no passing result (see $log)"
    status=1
  fi
  echo "$t: $res wall=$(( $(date +%s) - s ))s"
done
exit "$status"
