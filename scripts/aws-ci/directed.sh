#!/usr/bin/env bash
# Scheduled equivalent of directed.yml suites=all. One worker per VECTOR.
set -euo pipefail

# run_directed_par.sh records the complete command list before any QUICK
# filtering. Compare every argument, then check the per-program pass counts
# and each numbered log. The runner records a binary name for every pass.
# The uncached suites intentionally leave out jump_level_directed.
check_directed() {
  local dir=build/sim-v$VECTOR/par_$1
  awk -v tag="$1" -v vector="$VECTOR" '
    FILENAME == ARGV[1] {
      if ($1 == "[" tag "]" && $2 == "core_tb") {
        sub(/^[^ ]+ core_tb /, "")
        planned[++total] = $0
      }
      next
    }
    FILENAME == ARGV[2] {
      sub(/^[^ ]+ /, "")    # coverage file
      if ($0 != planned[++jobs]) bad = 1
      expected[$1]++
      path = ARGV[2]
      sub(/jobs$/, jobs ".log", path)
      ok = 0
      while ((getline line < path) > 0)
        if (index(line, "CORE TB PASS " $1 " ") == 1) ok = 1
      close(path)
      if (!ok) bad = 1
      if (tag ~ /^xinit/ && !index($0, "+verilator+rand+reset+2 +verilator+seed+" substr(tag,6) " ")) bad = 1
      if ((tag ~ /nocache$/) != (index($0," --no-cache ") > 0)) bad = 1
      if (tag !~ /nocache$/ && !index($0," --mem-lat 1:6 --mem-gap 2 --mem-ready 70 ")) bad = 1
      next
    }
    FILENAME == ARGV[3] {
      if (NF != 2 || $1 != "PASS" || --expected[$2] < 0) bad = 1
      results++
      next
    }
    $0 == "directed suite [" tag ", VECTOR=" vector "]: " total " of " total " runs pass" { summaries++ }
    END { exit bad || !total || jobs != total || results != total || summaries != 1 }
  ' "$dir/list.log" "$dir/jobs" "$dir/results" "$2"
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

unset QUICK CORE_TB COV_PREFIX MMU VERILATOR_ROOT
export VECTOR=$1 COMPILER=clang COV=0 BJOBS=4 VJOBS=1 DEBIAN_FRONTEND=noninteractive
packages=(build-essential tcl verilator ccache clang gcc-riscv64-unknown-elf zlib1g-dev)
apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
"${apt[@]}" update -qq
"${apt[@]}" install -y --no-install-recommends "${packages[@]}"
dpkg-query -W "${packages[@]}"
guard_python

# ci_plan.sh needs a fresh checkout on a filesystem recording access times.
work=$(mktemp -d /tmp/slop-directed.XXXXXXXX)
git worktree add --quiet --detach "$work" "$CODEBUILD_RESOLVED_SOURCE_VERSION"
cd "$work"

# Give each suite four processes. As in the matrix, finish the other suites
# after a failure. core-xinit runs both reset seeds in the same make target.
status=0
for target in core-par-rand core-par-nocache core-par-fpga core-par-fpga-nocache core-xinit; do
  echo "slop-ci: starting $target VECTOR=$VECTOR"
  if ! make -C sim -j4 CORE_JOBS=4 "$target" 2>&1 | tee "$target.log"; then
    status=1
    continue
  fi
  tags=("${target#core-par-}")
  if [[ $target == core-xinit ]]; then tags=(xinit1 xinit2); fi
  for tag in "${tags[@]}"; do
    if ! check_directed "$tag" "$target.log"; then
      echo "slop-ci: incomplete directed suite $tag" >&2
      status=1
    fi
  done
done
scripts/ci_plan.sh --check code
[[ $status == 0 ]] || fail "directed suite failed"
echo "slop-ci: PASS directed $VECTOR"
