#!/usr/bin/env bash
# Additional core-regression.yml suites. The buildspec installs both scripts
# in /tmp, outside the checkout. Run one suite per disposable worker.
set -euo pipefail
if [[ -z ${CODEBUILD_BUILD_ID:-} || $EUID != 0 ]]; then
  echo "slop-ci: use a disposable CodeBuild worker" >&2
  exit 1
fi
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh

unit() {
  # The FPU oracle is built from the same revision as on GitHub.
  local repo=third_party/berkeley-softfloat-3 pin=a0c6494cdc11865811dec815d5c0049fba9d82a8
  local extra=axibridge width
  git init -q "$repo"
  GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    git -C "$repo" fetch -q --depth=1 --no-tags https://github.com/ucb-bar/berkeley-softfloat-3.git "$pin"
  git -C "$repo" checkout -q --detach "$pin"
  [[ $(git -C "$repo" rev-parse HEAD) == "$pin" ]] || fail "SoftFloat revision"
  if [[ $VECTOR == 1 ]]; then extra=vec; fi
  make -C sim -j4 --output-sync=target BJOBS=1 alu muldiv muldiv_mc \
    decoder regfile csr plic tlb2 mmu mmu-random fpu bext crypto_pipe rvc bpred jpred \
    icache dcache l2cache bpred_16 jpred_16 ooo "$extra" 2>&1 | tee unit.log
  grep -q '^FPU TB PASS' unit.log
  if [[ $VECTOR == 1 ]]; then
    grep -q '^VEC TB PASS' unit.log
  else
    for width in 64 128 256 512; do
      grep -Fq "AXI BRIDGE TB PASS [$width-bit AXI," unit.log
    done
  fi
  scripts/ci_plan.sh --check unit
}

reference() {
  # Both quick suites use their own pool of four processes. Run them
  # sequentially. The random suite reuses both simulators and adds core_tb_single.
  local target tb
  for target in core-quick core-quick-fpga; do
    make -C sim -j4 CORE_JOBS=4 "$target" 2>&1 | tee "$target.log"
    awk '/^directed suite .*: [1-9][0-9]* of [1-9][0-9]* runs pass$/ && $(NF-4) == $(NF-2) { ok++ }
         END { exit ok != 1 }' "$target.log"
  done
  make -C sim -j4 MMU=0 nommu 2>&1 | tee bare.log
  for tb in core_tb_ooo core_tb_ooo_fpga core_tb core_tb_fpga; do
    grep -Fxq "Bare core tests passed on $tb (VECTOR=$VECTOR)" bare.log
  done
  make -C sim -j4 random-programs JOBS=4 2>&1 | tee random.log
  grep -Eq '^random programs: [1-9][0-9]* on 3 builds, 0 failed$' random.log
  scripts/ci_plan.sh --check code
}

# Use the crypto extensions of the Linux image, without executing shell
# statements from its boot script.
qemu_cpu() {
  local extensions line
  extensions=$(grep '^CPU+=,z[bk]' scripts/qemu_slop_boot.sh)
  CPU=rv64
  while IFS= read -r line; do CPU+=${line#CPU+=}; done <<< "$extensions"
}

sdk() {
  local micro=micro_units op=mul_dep result=build/perf/run bench=build/sim-v$VECTOR/benchmarks
  if [[ $VECTOR == 0 ]]; then
    bash sw/sdk/tests/timer_build.sh
  else
    micro=micro_vec
    op=vadd_e8_vl512
  fi
  make -C sim -j4 --output-sync=target examples socrtl socrtl-ram-range crypto-header 2>&1 | tee sdk.log
  grep -q 'SOC RTL TB PASS' sdk.log

  # The two cores must retire the same vector instructions, for every repeat.
  make -C sim perf BENCHES="dhrystone $micro" CONFIG="default inorder" MEM=soc ITER=16 REPEAT=2
  awk -F, 'NR == 1 { for (i = 1; i <= NF; i++) at[$i] = i; next }
    { run = $at["bench"] " " $at["variant"] " " $at["region"] " " $at["rep"]
      counts = $at["ret_vec"] " " $at["ret_vls"] " " $at["ret_vset"] }
    run in seen && counts != seen[run] { print run ": " counts " and " seen[run]; bad = 1 }
    { seen[run] = counts; n[run]++ }
    END { for (r in n) if (n[r] != 2) bad = 1; exit bad || NR < 3 }' "$result/results.csv"
  grep 'dhrystone.*DMIPS/MHz' "$result/report.md"
  "$bench" micro "$result" | grep "^| $op "
  "$bench" diff "$result" "$result" | grep "$op.*no change"

  bash sw/sdk/tests/crypto_header.sh riscv64-linux-gnu-gcc-14
  qemu_cpu
  local compiler
  for compiler in gcc-14 g++-14; do
    "riscv64-linux-gnu-$compiler" -O2 -static -march=rv64gc_zkn_zbc -Isw/sdk/include \
      sw/examples/crypto_instr/crypto_instr.c -o build/crypto_instr
    qemu-riscv64 -cpu "$CPU" build/crypto_instr
  done
}

crypto() {
  make -C sim -j4 --output-sync=target crypto-lib-1 crypto-lib-2 crypto-lib-3 \
    crypto-lib-secrets fpgatop-aes-reset 2>&1 | tee crypto.log
  grep -q 'FPGA TOP TB PASS' crypto.log
  qemu_cpu
  "build/examples-v$VECTOR/crypto_lib/cases" 5000 build/cases.bin
  local cc=(riscv64-linux-gnu-gcc-14 -Wall -Wextra -Wconversion -Wshadow -pedantic -Werror
            -march=rv64gc_zkn -Isw/sdk/include) opt flags
  for opt in -O0 -O1 -O2 -O3 -Os "-O2 -fsanitize=undefined -fsanitize-trap=undefined"; do
    echo "$opt"
    read -ra flags <<< "$opt"
    "${cc[@]}" "${flags[@]}" -c sw/sdk/lib/slop_crypto_lib.c -o build/crypto_lib.o
    riscv64-linux-gnu-objdump -r build/crypto_lib.o > build/relocs
    if grep RELAX build/relocs; then fail "linker relaxation in crypto library"; fi
    "${cc[@]}" "${flags[@]}" -static sw/sdk/tests/crypto_lib/crypto_lib_test.c build/crypto_lib.o -o build/crypto_lib_test
    qemu-riscv64 -cpu "$CPU" build/crypto_lib_test build/cases.bin
  done
  riscv64-linux-gnu-gcc-14 -O2 -static -march=rv64gc_zkn -Isw/sdk/include \
    sw/examples/aes/aes.c sw/sdk/lib/slop_crypto_lib.c -o build/aes
  qemu-riscv64 -cpu "$CPU" build/aes
}

[[ $# == 2 && ($2 == 0 || $2 == 1) ]] || fail "expected SUITE VECTOR (0 or 1)"
[[ -f sim/Makefile && -f rtl/core/slop_pkg.sv && $(git rev-parse --show-toplevel) == "$PWD" ]] ||
  fail "run from the Slopcore checkout root"
[[ ${CODEBUILD_RESOLVED_SOURCE_VERSION:-} =~ ^[0-9a-f]{40}$ &&
   $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] || fail "wrong checkout"
packages=(build-essential tcl verilator ccache clang gcc-riscv64-unknown-elf zlib1g-dev)
case $1 in
  unit|reference) ;;
  sdk|crypto) packages+=(g++-14-riscv64-linux-gnu libc6-dev-riscv64-cross qemu-user libssl-dev) ;;
  *) fail "expected unit, reference, sdk or crypto" ;;
esac
unset PART ONLY LIST MMU SEEDS BUILDS SPIKE CORE_TB REFERENCE VERILATOR_ROOT
export COV=0 BJOBS=4 VJOBS=1 VECTOR=$2 COMPILER=clang DEBIAN_FRONTEND=noninteractive
apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
"${apt[@]}" update -qq
"${apt[@]}" install -y --no-install-recommends "${packages[@]}"
dpkg-query -W "${packages[@]}"
guard_python
# ci_plan.sh reads access times, which the CodeBuild source mount does not preserve.
work=$(mktemp -d /tmp/slop-suites.XXXXXXXX)
git worktree add --quiet --detach "$work" "$CODEBUILD_RESOLVED_SOURCE_VERSION"
cd "$work"
"$1"
echo "slop-ci: PASS $*"
