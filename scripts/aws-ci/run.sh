#!/usr/bin/env bash
# Run from a fresh checkout on a disposable Ubuntu 24.04 CodeBuild worker.
# No GitHub Actions context, credentials or simulator cache.
#   bash /tmp/run.sh rtl                 # regression.yml
#   bash /tmp/run.sh vector              # all PR vector cases including #505
#   bash /tmp/run.sh scalar              # open, FPGA, random and smoke, VECTOR=0
#   bash /tmp/run.sh scalar 1            # same full lists with vectors enabled
#   bash /tmp/run.sh ooo 1 vector2       # one other core-regression.yml shard
set -euo pipefail

fail() { echo "slop-ci: $*" >&2; exit 1; }
riscv_pin=eeacd5507db7a0f50ca8c4f27aff220fcbb60bdf

# Require both suites, including the reference-core trace comparison, and
# exactly one extra FPGA job. Do not pin cycle counts or the growing list size.
check_vector() {
  local replay='PASS [vector-fpga] trap_misalign.bin 100000 --expect-trap 4 --mem-lat 1:6 --mem-gap 2 --mem-ready 70'
  replay+=' +slop_slower_random +verilator+seed+1 --mem-seed 197: '
  awk -v replay="$replay" '
    /^FAIL / { bad = 1 }
    index($0, replay) == 1 && substr($0, length(replay)+1) ~ /^[0-9]+ cycles, [0-9]+ on the in-order core \([0-9.]+ s\)$/ { seed++ }
    /^PASS \[vector\] / { normal++ }
    /^PASS \[vector-fpga\] / { fpga++ }
    /^directed tests of the out-of-order core \[vector(-fpga)?, VECTOR=1\]: [0-9]+ of [0-9]+ runs pass$/ {
      if ($(NF-4) != $(NF-2)) bad = 1
      if ($0 ~ /vector-fpga/) { f++; fn = $(NF-2) } else { n++; nn = $(NF-2) }
    }
    END { exit bad || seed != 1 || n != 1 || f != 1 || !normal || normal != nn || fpga != fn || fpga != normal+1 }
  ' "$1"
}

# The full lists have consecutive memory seeds in their PASS lines. Timer
# offsets can differ, but a seed must select the same program in both lists.
check_scalar() {
  awk -v vector="$1" '
    /^FAIL / { bad = 1 }
    /^PASS \[(open|fpga)\] / {
      fpga = ($2 == "[fpga]")
      seed = ++count[fpga]
      flags = "--mem-lat 1:6 --mem-gap 2 --mem-ready 70"
      if (fpga) flags = flags " +slop_slower_random +verilator+seed+1"
      if (!index($0, flags " --mem-seed " seed ": ")) bad = 1
      if (!fpga) program[seed] = $3
      else if (program[seed] != $3) bad = 1
    }
    /^directed tests of the out-of-order core / {
      fpga = ($7 == "[fpga,")
      title = "directed tests of the out-of-order core [" (fpga ? "fpga" : "open") ", VECTOR=" vector "]: "
      if ($0 != title count[fpga] " of " count[fpga] " runs pass" || ++summaries[fpga] != 1) bad = 1
    }
    /^riscv-tests rv64ui\+um\+ua\+uf\+ud\+uc\+mi\+si: 123\/123 PASS, 0 FAIL$/ { isa++ }
    /^random programs: 30 on 5 builds, 0 failed$/ { randoms++ }
    /^run_ooo\.sh: every run is in exactly one part$/ { parts++ }
    END { exit bad || isa != 1 || randoms != 1 || parts != 1 ||
               summaries[0] != 1 || summaries[1] != 1 || count[0] != count[1] ||
               count[0] < (vector ? 1026 : 979) }
  ' "$2"
}

check_smoke() {
  awk -F, '
    NR == FNR { if (want[$1]++) bad = 1; total++; next }
    FNR == 1 { if ($0 != "test,result,cycles") bad = 1; next }
    { if ($2 != "PASS" || !want[$1]) bad = 1; delete want[$1]; passed++ }
    END { exit bad || total < 26 || total != passed }
  ' "$1" "$2"
}

# On full runs, retire instructions one at a time too. Compare the program
# and seed of every invocation against the already checked open list.
check_alone() {
  awk -v vector="$1" '
    NR == FNR { if (/^PASS \[open\] /) program[++total] = $3; next }
    /^PASS \[alone\] / {
      if ($3 != program[++n] || !index($0, " +slop_slower=ff --mem-seed " n ": ")) bad = 1
    }
    /^FAIL / { bad = 1 }
    $0 == "directed tests of the out-of-order core [alone, VECTOR=" vector "]: " total " of " total " runs pass" { summaries++ }
    END { exit bad || !total || n != total || summaries != 1 }
  ' "$2" "$3"
}

# CodeBuild mounts its source directory without access times. The plan audit
# needs a clean checkout on a filesystem that records the first read.
code_checkout() {
  local base
  base=$(mktemp -d /tmp/slop-ci.XXXXXXXX)
  git worktree add --quiet --detach "$base/src" HEAD
  cd "$base/src"
  echo probe > "$base/probe"
  touch -d @1 "$base/probe"
  cat "$base/probe" >/dev/null
  [[ $(stat -c %X "$base/probe") -gt 1 ]] || fail "no access times on /tmp"
  export RISCV_TESTS_DIR="$base/riscv-tests"
}

# Fetch only the public pin and the submodules it names. No credential helper.
fetch_riscv_tests() (
  export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  git init -q "$RISCV_TESTS_DIR"
  cd "$RISCV_TESTS_DIR"
  git remote add origin https://github.com/riscv-software-src/riscv-tests.git
  git fetch --depth=1 --no-tags origin "$riscv_pin"
  git checkout --quiet --detach "$riscv_pin"
  git submodule update --init --recursive
  [[ -f env/p/riscv_test.h ]] || fail "missing riscv-tests environment"
)

scalar_tests() {
  local logs=$PWD
  code_checkout
  fetch_riscv_tests
  unset SIM_BUILD SIM_MMU BUILD_ONLY FPGA_TB RISCV_TESTS_LIST CORE_TB_ARGS
  # ooo-random builds the FPGA simulator too. Run the full FPGA list
  # afterward so two sets of four processes do not compete for four CPUs.
  make -C sim -j4 --output-sync=target ooo-open ooo-random SEEDS=1-10 JOBS=4 2>&1 | tee "$logs/build-ci-ooo.log"
  make -C sim -j4 ooo-fpga JOBS=4 2>&1 | tee -a "$logs/build-ci-ooo.log"
  check_scalar "$VECTOR" "$logs/build-ci-ooo.log" || fail "incomplete open, FPGA or random suite"
  if [[ ${CI_COMPLETE:-0} == 1 ]]; then
    make -C sim -j4 ooo-alone JOBS=4 2>&1 | tee "$logs/alone.log"
    check_alone "$VECTOR" "$logs/build-ci-ooo.log" "$logs/alone.log" || fail "incomplete ooo-alone"
  fi
  # Reuse the in-order reference simulator and the same 123 pinned ELFs.
  SIM_BUILD=build/sim-v$VECTOR RISCV_TESTS_LIST=sim/riscv_tests_smoke.txt \
    bash sim/run_riscv_tests.sh "$logs/build-ci-riscv-tests.csv" 2>&1 | tee "$logs/build-ci-riscv-tests.log"
  check_smoke sim/riscv_tests_smoke.txt "$logs/build-ci-riscv-tests.csv" || fail "incorrect smoke subset"
  scripts/ci_plan.sh --check code
}

# Like .github/actions/no-python, including the absolute path used by
# Ubuntu Verilator. Restore the original on exit, before artifact collection.
guard_python() {
  guard=$(mktemp -d)
  printf '#!/bin/sh\necho "Python disabled (#247)" >&2\nexit 1\n' > "$guard/python3"
  chmod +x "$guard/python3"
  if [[ -e /usr/bin/python3 || -L /usr/bin/python3 ]]; then
    cp -a /usr/bin/python3 "$guard/original"
  fi
  trap 'if [[ -e $guard/original || -L $guard/original ]]; then
          mv -Tf "$guard/original" /usr/bin/python3
        else rm -f /usr/bin/python3; fi
        rm -rf "$guard"' EXIT
  ln -sfn "$guard/python3" /usr/bin/python3
  export PATH="$guard:$PATH"
}

main() {
  [[ -n ${CODEBUILD_BUILD_ID:-} && $EUID == 0 ]] || fail "use a disposable CodeBuild worker"
  [[ -f sim/Makefile && -f rtl/core/slop_pkg.sv ]] || fail "run from the Slopcore checkout root"
  local lane=${1:-} shard='' packages=(build-essential tcl verilator ccache) targets=()
  unset VECTOR COMPILER PART ONLY LIST MMU SEEDS CORE_TB REFERENCE VERILATOR_ROOT
  export COV=0 BJOBS=4 VJOBS=1 DEBIAN_FRONTEND=noninteractive
  case "$lane:$#" in
    rtl:1) packages+=(yosys jq libssl-dev zlib1g-dev)
           if [[ -d scripts/aws-ci/native ]]; then packages+=(libcurl4-openssl-dev nlohmann-json3-dev); fi ;;
    vector:1) export VECTOR=1; shard=vector-all ;;
    scalar:1|scalar:2) [[ ${2-0} == 0 || ${2-0} == 1 ]] || fail "VECTOR must be 0 or 1"
                       export VECTOR=${2-0}; shard=scalar ;;
    ooo:3) [[ $2 == 0 || $2 == 1 ]] || fail "VECTOR must be 0 or 1"
           export VECTOR="$2"; shard=$3 ;;
    *) fail "expected rtl | vector | scalar [VECTOR] | ooo VECTOR SHARD" ;;
  esac
  if [[ $lane != rtl ]]; then
    packages+=(clang gcc-riscv64-unknown-elf)
    export COMPILER=clang
    case "$VECTOR:$shard" in
      ?:scalar) [[ $lane == scalar ]] || fail "use scalar [VECTOR]" ;;
      # Run all three parts together. The compiled cores are reused, and
      # run_ooo.sh assigns seeds before splitting so the workloads match.
      1:vector-all) targets=(ooo-vector vec ooo-random SEEDS=1-4) ;;
      1:vector1) targets=(ooo-vector PART=1/3) ;;
      1:vector2) targets=(ooo-vector PART=2/3 vec) ;;
      1:vector3) targets=(ooo-vector PART=3/3 ooo-random SEEDS=1-4) ;;
      ?:nommu) targets=(MMU=0 nommu) ;;
      ?:open|?:alone|?:fpga[1-4])
        # These shards also need the recursive pinned checkout used by CI.
        export RISCV_TESTS_DIR=${RISCV_TESTS_DIR:-$PWD/third_party/riscv-tests-ci}
        [[ -f "$RISCV_TESTS_DIR/env/p/riscv_test.h" &&
           $(git -C "$RISCV_TESTS_DIR" rev-parse HEAD) == "$riscv_pin" ]] ||
          fail "missing pinned riscv-tests with submodules"
        case $shard in
          open) targets=(ooo-open ooo-random) ;;
          alone) targets=(ooo-alone) ;;
          fpga*) targets=(ooo-fpga PART="${shard#fpga}/4") ;;
        esac ;;
      *) fail "unknown shard or incompatible vector setting" ;;
    esac
  fi
  local apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
  "${apt[@]}" update -qq
  "${apt[@]}" install -y --no-install-recommends "${packages[@]}"
  dpkg-query -W "${packages[@]}"
  guard_python
  if [[ $lane == rtl ]]; then
    local files
    files=$(git ls-files '*.py')
    [[ -z $files ]] || fail "tracked Python files (#247): $files"
    git ls-files -z '*.sh' | xargs -0 -n1 bash -n
    if [[ -d scripts/aws-ci/native ]]; then
      bash scripts/aws-ci/test.sh
      bash scripts/aws-ci/act_test.sh
      make -f scripts/aws-ci/native/Makefile -j3 CXXFLAGS="-O0 -g0" check client
    fi
    bash scripts/ci_test_clean_caches.sh
    make test 2>&1 | tee build-ci-test.log
    grep -Fxq 'ALL TESTS PASS' build-ci-test.log
    make regs-check
    make constants-check
    make host-tools-check
    make lint
    yosys -Q -p 'read_verilog -sv rtl/soc/slop_soc_fabric.sv; hierarchy -check -top slop_soc_fabric; proc; opt; stat' \
      2>&1 | tee build-ci-yosys.log
  elif [[ $lane == scalar ]]; then
    scalar_tests
  else
    if [[ $shard == vector-all ]]; then code_checkout; fi
    make -C sim -j4 "${targets[@]}" JOBS=4 2>&1 | tee build-ci-ooo.log
    grep -E '^(directed tests of|riscv-tests|random programs|VEC TB PASS|Bare core tests passed)' build-ci-ooo.log
    if [[ $shard == vector1 || $shard == vector-all ]]; then
      check_vector build-ci-ooo.log || fail "missing or inconsistent seed 197 trace and vector results"
    fi
    if [[ $shard == vector-all ]]; then
      grep -q '^VEC TB PASS' build-ci-ooo.log
      grep -Fxq 'random programs: 12 on 5 builds, 0 failed' build-ci-ooo.log
      scripts/ci_plan.sh --check code
    fi
  fi
  echo "slop-ci: PASS $*"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
