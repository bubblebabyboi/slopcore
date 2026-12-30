#!/usr/bin/env bash
# random-programs.yml on a disposable worker: spike.sh VECTOR inorder|ooo|fpga
set -euo pipefail

# Each matrix entry needs the same rotation, including a retry after midnight.
# Use UTC days in place of GitHub's workflow run number. Only the explicit
# 1-200 preset can replace the two nightly ranges.
spike_plan() {
  [[ $# == 2 && ($1 == 0 || $1 == 1) ]] || return 1
  case $2 in
    inorder) builds=(core_tb core_tb_single core_tb_fpga) ;;
    ooo)     builds=(core_tb core_tb_ooo) ;;
    fpga)    builds=(core_tb core_tb_ooo_fpga) ;;
    *) return 1 ;;
  esac
  local day=${CI_DAY:-} utc fresh
  if [[ ${CI_SEEDS:-} == 1-200 && -z $day ]]; then day=$(date -u +%F); fi
  [[ $day =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}$ ]] || return 1
  # GNU date on the worker, BSD date for local checks.
  utc=$(date -u -d "$day" +%F:%s 2>/dev/null ||
        date -u -j -f %Y-%m-%d "$day" +%F:%s 2>/dev/null) || return 1
  [[ ${utc%:*} == "$day" ]] || return 1
  fresh=$((1100 + ${utc#*:} / 86400))
  case ${CI_SEEDS:-} in
    '') ranges=(1-100 "${fresh}00-${fresh}99") ;;
    1-200) ranges=(1-200) ;;
    *) return 1 ;;
  esac
  directed=(1 871849687 "$fresh")
}

# Require the exact program and build totals, actual Spike trace comparisons
# and, for each generated range, complete instruction and situation coverage.
spike_results() {
  awk -v summary="random programs: $2 on $3 builds and Spike, 0 failed" -v generated="$4" '
    /^FAIL |NEVER HAPPENED/ { bad = 1 }
    /^random programs:/ { if ($0 != summary) bad = 1; totals++ }
    /^ *[1-9][0-9]*  instructions compared with Spike$/ { traces++ }
    /^[0-9]+ of [0-9]+ kinds of instructions, CSRs and situations$/ {
      if (!$1 || $1 != $3) bad = 1
      coverage++
    }
    END { exit bad || totals != 1 || traces != 1 || coverage+0 != generated }
  ' "$1"
}

if [[ ${BASH_SOURCE[0]} != "$0" ]]; then return 0; fi
if [[ -z ${CODEBUILD_BUILD_ID:-} || $EUID != 0 ]]; then
  echo "slop-ci: use a disposable CodeBuild worker" >&2
  exit 1
fi
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh
spike_plan "$@" || fail "expected VECTOR, Spike mode and CI_DAY or CI_SEEDS=1-200"
[[ -f sim/Makefile && -f rtl/core/slop_pkg.sv && $(git rev-parse --show-toplevel) == "$PWD" ]] ||
  fail "run from the Slopcore checkout root"
[[ ${CODEBUILD_RESOLVED_SOURCE_VERSION:-} =~ ^[0-9a-f]{40}$ &&
   $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] || fail "wrong checkout"

unset MMU SPIKE SEEDS VERILATOR_ROOT
export VECTOR=$1 COMPILER=clang COV=0 VJOBS=1 BJOBS=4 DEBIAN_FRONTEND=noninteractive
packages=(build-essential git verilator ccache clang gcc-riscv64-unknown-elf zlib1g-dev
          device-tree-compiler libboost-regex-dev libboost-system-dev)
apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
"${apt[@]}" update -qq
"${apt[@]}" install -y --no-install-recommends "${packages[@]}"
dpkg-query -W "${packages[@]}"
guard_python

work=$(mktemp -d /tmp/slop-spike.XXXXXXXX)
git worktree add --quiet --detach "$work/src" "$CODEBUILD_RESOLVED_SOURCE_VERSION"
cd "$work/src"
GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
  SPIKE_SRC="$work/isa" JOBS=4 bash scripts/build_spike.sh "$work/spike"
[[ -x $work/spike/bin/spike && $(git -C "$work/isa" rev-parse HEAD) == "$(<"$work/spike/.spike-sha")" ]] ||
  fail "Spike installation or revision"

# Each of these Makefile targets enables SLOP_COMMIT_TRACE. Keep core_tb
# first: the test-device programs compare against that trace instead of Spike.
make -C sim -j4 "${builds[@]/#/../build/sim-v$VECTOR/}"
run_suite() {
  local target=$1 seeds=$2 expected=$3 generated=$4 log=$1-$2.log
  echo "slop-ci: $target VECTOR=$VECTOR SEEDS=$seeds BUILDS=${builds[*]}"
  make -C sim "$target" BUILDS="${builds[*]}" JOBS=4 SEEDS="$seeds" SPIKE="$work/spike/bin/spike" \
    2>&1 | tee "$log" || return 1
  spike_results "$log" "$expected" "${#builds[@]}" "$generated" || return 1
  if [[ $generated == 1 ]]; then
    local counts=build/random-programs-v$VECTOR/counts.txt
    [[ -s $counts ]] && mv "$counts" "$log.counts" || return 1
  fi
}

# Three generated programs per seed and either four or twelve hand-written
# programs per directed seed (tools/random-programs/main.cpp).
failed=()
for seeds in "${ranges[@]}"; do
  run_suite random-programs "$seeds" "$((3 * (${seeds#*-} - ${seeds%-*} + 1)))" 1 || failed+=("generated:$seeds")
done
for seed in "${directed[@]}"; do
  run_suite random-directed "$seed" "$((VECTOR ? 12 : 4))" 0 || failed+=("directed:$seed")
done
[[ ${#failed[@]} == 0 ]] || fail "failed Spike checks: ${failed[*]}"
echo "slop-ci: PASS spike $*"
