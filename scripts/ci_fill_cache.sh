#!/usr/bin/env bash
# Compiles the simulators of a pull request's jobs, for .github/workflows/build-cache.yml:
#   scripts/ci_fill_cache.sh DIR
# DIR has what ccache kept of the last commit, and afterwards what it keeps of this one.
# A simulator that is missing here is compiled in the jobs that need it, nothing else.
set -euo pipefail
dir=$(realpath "$1")
cd "$(dirname "$0")/.."
export OBJCACHE=$PWD/scripts/ci_ccache.sh CCACHE_SLOPPINESS=pch_defines,time_macros
export CCACHE_DIR=$PWD/build/ccache CCACHE_REMOTE_STORAGE="file:$dir|update-mtime=true"
# With the compiler of the jobs, or they find nothing here
COMPILER=$(sed -n 's/^  COMPILER: *\([a-z]*\).*/\1/p' .github/workflows/core-regression.yml)
export COMPILER
mkdir -p build
touch build/started

status=0
sims() {  # VECTOR, L2_KIB, names
  local vector=$1 l2=$2
  shift 2
  make -C sim -k -j4 --output-sync=target BJOBS=1 COV=0 VECTOR="$vector" L2_KIB="$l2" \
    "${@/#/../build/sim-v$vector/}" || status=1
}
sims 0 0 core_tb core_tb_single core_tb_fpga core_tb_ooo core_tb_ooo_fpga \
  soc_rtl_tb soc_rtl_tb_inorder soc_rtl_tb_fpga fpga_ocl_tb fpga_ocl_tb_image fpu_tb \
  fpga_top_tb_fpga fpga_top_tb_ooo_fpga fpga_top_tb_f2_ooo_fpga
sims 0 16 slop_host_tb_l2_16 fpga_top_tb{,_w512,_fpga,_ooo_fpga}_l2_16
sims 0 1024 slop_host_tb_l2_1024 slop_host_tb_inorder_l2_1024 fpga_top_tb_f2{,_fpga}_l2_1024
sims 1 0 core_tb core_tb_ooo core_tb_ooo_fpga vec_tb

# The unit benches, without running them: what `make -n` says it would build. fpu_tb is above,
# `make -n` stops at the library that it needs.
mapfile -t units < <(
  make -C sim -n -k BJOBS=1 COV=0 VECTOR=0 alu muldiv muldiv_mc decoder regfile csr plic tlb2 \
    mmu mmu-random bext crypto_pipe rvc bpred jpred icache dcache l2cache axibridge bpred_16 jpred_16 ooo |
    grep -oE -- "-o $PWD/build/sim-v0/[a-z0-9_]*_tb[a-z0-9_]*" | sed 's/.*\///' | sort -u)
[ "${#units[@]}" -ge 60 ] || { echo "only ${#units[@]} unit benches: ${units[*]}"; status=1; }
sims 0 0 "${units[@]}"

# Match the coverage setting of the job that runs `make test`. Without an
# override, use the default in sim/Makefile.
cov=$(sed -nE 's/^  COV: *"?([01])"?.*/\1/p' .github/workflows/regression.yml)
make -C sim -k -j4 --output-sync=target BJOBS=1 ${cov:+COV="$cov"} \
  ../build/sim/{bext,crypto_pipe,bpred,jpred}_tb ../build/sim/crypto_pipe_tb_fpga || status=1

ccache -s
find "$dir" -type f ! -newer build/started -delete  # what nothing used
du -sh "$dir"
exit $status
