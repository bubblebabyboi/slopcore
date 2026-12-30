#!/usr/bin/env bash
# core-regression.yml, l2-cache matrix for one VECTOR setting.
set -euo pipefail

# Count results in this target's own log. The F2 quick suite has ten boots.
# The 16 KiB tests include two smoke reruns, four range and two AES reset runs.
soc_results() {
  awk -v target="$1" -v vector="$VECTOR" '
    /^FPGA TOP TB PASS run / { top++ }
    /^FPGA OCL TB PASS / { ocl++ }
    /^SLOP HOST TB PASS \(16 KiB / { small++ }
    /^SLOP HOST TB PASS \(1024 KiB / { large++ }
    /^FPGATOP EXAMPLE PASS / { examples++; if ($4 == "vector_dot") dot++ }
    /^FPGATOP-F2 EXAMPLE PASS hbm_touch / { hbm++ }
    /^L2: [0-9]+ hits, [0-9]+ misses,/ && ($2 + $4 > 0) { active++ }
    /FPGA_AXI_ARGS=.* --no-l2/ { disabled++ }
    END {
      if (target == "fpga-image") exit top < 10 || ocl != 2
      if (target ~ /^fpgatop-l2-/ && !active) exit 1
      if (target == "fpgatop-l2-16")
        exit top < 11 || ocl != 1 || small != 1 || examples < 8 + vector || dot+0 != vector
      if (target == "fpgatop-l2-1024") exit top < 10 || hbm != 2 || !disabled
      if (target == "fpgatop-l2-f2") exit top < 10 || hbm != 1
      if (target == "slop-host-l2") exit large != 2
      exit 1
    }
  ' "$2" || return 1
  if [[ $1 == fpgatop-l2-1024 ]]; then
    # The second HBM run overwrites the first one's log with L2 disabled.
    awk '/^FPGA TOP TB PASS run / { pass++ } /^L2: / { active++ }
         END { exit !pass || active }' "build/examples-v$VECTOR/hbm_touch.fpgatop-f2.log"
  fi
}

if [[ ${BASH_SOURCE[0]} != "$0" ]]; then return 0; fi
if [[ -z ${CODEBUILD_BUILD_ID:-} || $EUID != 0 ]]; then
  echo "slop-ci: use a disposable CodeBuild worker" >&2
  exit 1
fi
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh

[[ $# == 1 && ($1 == 0 || $1 == 1) ]] || fail "expected VECTOR (0 or 1)"
[[ -f sim/Makefile && -f rtl/core/slop_pkg.sv && $(git rev-parse --show-toplevel) == "$PWD" ]] ||
  fail "run from the Slopcore checkout root"
[[ ${CODEBUILD_RESOLVED_SOURCE_VERSION:-} =~ ^[0-9a-f]{40}$ &&
   $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] || fail "wrong checkout"

unset MMU L2_KIB F2_TB HOST_TB FPGA_AXI_ARGS FPGATOP_EXAMPLES VERILATOR_ROOT
export COV=0 BJOBS=4 VJOBS=1 VECTOR=$1 COMPILER=clang DEBIAN_FRONTEND=noninteractive
packages=(build-essential tcl verilator ccache clang gcc-riscv64-unknown-elf zlib1g-dev)
apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
"${apt[@]}" update -qq
"${apt[@]}" install -y --no-install-recommends "${packages[@]}"
dpkg-query -W "${packages[@]}"
guard_python

# Start empty. sim/Makefile distinguishes simulator variants by name and
# L2X. Reuse the firmware but serialize the two F2 runs sharing a disk path.
work=$(mktemp -d /tmp/slop-soc.XXXXXXXX)
git worktree add --quiet --detach "$work" "$CODEBUILD_RESOLVED_SOURCE_VERSION"
cd "$work"
failed=()
for target in fpga-image fpgatop-l2-16 fpgatop-l2-1024 fpgatop-l2-f2 slop-host-l2; do
  start=$SECONDS
  log=$target.log
  if make -C sim -j4 --output-sync=target "$target" 2>&1 | tee "$log" &&
     soc_results "$target" "$log"; then
    echo "slop-ci: PASS $target VECTOR=$VECTOR ($((SECONDS-start)) s)"
  else
    echo "slop-ci: FAIL $target VECTOR=$VECTOR ($((SECONDS-start)) s)" >&2
    failed+=("$target")
  fi
done
[[ ${#failed[@]} == 0 ]] || fail "failed SoC targets: ${failed[*]}"
echo "slop-ci: PASS soc $VECTOR"
