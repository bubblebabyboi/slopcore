#!/usr/bin/env bash
# Run from a fresh checkout on a disposable Ubuntu 24.04 CodeBuild worker.
# No GitHub Actions context, credentials, simulator cache or helper checkout.
#   bash /tmp/run.sh rtl                 # regression.yml
#   bash /tmp/run.sh vector              # all PR vector cases including #505
#   bash /tmp/run.sh ooo 1 vector2       # one other core-regression.yml shard
set -euo pipefail

fail() { echo "slop-ci: $*" >&2; exit 1; }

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
    rtl:1) packages+=(yosys jq libssl-dev zlib1g-dev) ;;
    vector:1) export VECTOR=1; shard=vector-all ;;
    ooo:3) [[ $2 == 0 || $2 == 1 ]] || fail "VECTOR must be 0 or 1"
           export VECTOR="$2"; shard=$3 ;;
    *) fail "expected rtl | vector | ooo VECTOR SHARD" ;;
  esac
  if [[ $lane != rtl ]]; then
    packages+=(clang gcc-riscv64-unknown-elf)
    export COMPILER=clang
    case "$VECTOR:$shard" in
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
           $(git -C "$RISCV_TESTS_DIR" rev-parse HEAD) == eeacd5507db7a0f50ca8c4f27aff220fcbb60bdf ]] ||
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
    bash scripts/ci_test_clean_caches.sh
    make test 2>&1 | tee build-ci-test.log
    grep -Fxq 'ALL TESTS PASS' build-ci-test.log
    make regs-check
    make constants-check
    make host-tools-check
    make lint
    yosys -Q -p 'read_verilog -sv rtl/soc/slop_soc_fabric.sv; hierarchy -check -top slop_soc_fabric; proc; opt; stat' \
      2>&1 | tee build-ci-yosys.log
  else
    make -C sim -j4 "${targets[@]}" JOBS=4 2>&1 | tee build-ci-ooo.log
    grep -E '^(directed tests of|riscv-tests|random programs|VEC TB PASS|Bare core tests passed)' build-ci-ooo.log
    if [[ $shard == vector1 || $shard == vector-all ]]; then
      check_vector build-ci-ooo.log || fail "missing or inconsistent seed 197 trace and vector results"
    fi
    if [[ $shard == vector-all ]]; then
      grep -q '^VEC TB PASS' build-ci-ooo.log
      grep -Eq '^random programs: [1-9][0-9]* on 5 builds, 0 failed$' build-ci-ooo.log
    fi
  fi
  echo "slop-ci: PASS $*"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
