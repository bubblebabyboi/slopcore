#!/usr/bin/env bash
# Check the model and the RTL replay selector without building a simulator.
set -euo pipefail
export LC_ALL=C
unset MODEL CORE MMU VECTOR L2_KIB
model=${1:-../../build/core-model/core-model}
case "$model" in /*) ;; *) model=$PWD/$model ;; esac
cd "$(dirname "$0")/.."
die() { echo "F2 preset test: $*" >&2; exit 1; }

# Effective settings, including inherited defaults. The near BTB and small
# TLB are only part of the RTL front end and memory path.
common='core=ooo pred=ahead4:8192+early width=2 alus=2 window=32 pregs=64
iqint=12 iqmem=8 iqmul=3 lq=32 sq=8 snaps=16 head=1 csr_head=1 utlb=128 sure=1
btb=256 fq=32 returns=8 indirect=3 clmul=4 clmulbusy=1
icache=64 iways=8 dcache=32 dways=8 used=1 tlb=32 tlb2=2048 fence=1
lat=40 misses=2 per_l1=1 cross_line=1 l2ways=8 l2lat=8'
check_pair() {
  local name=$1 installed=$2 active=$3 flag=$4 sim cfg key
  cfg=$("$model" config "$name")
  for key in "preset=$name" $common "l2=$active"; do
    grep -Fxq "$key" <<<"$cfg" || die "$name expected $key"
  done
  sim=build/sim-v0/fpga_top_tb_f2_ooo_fpga
  if [[ $installed != 0 ]]; then sim+=_l2_$installed; fi
  MODEL=$name ./replay_rtl.sh --show-config | diff -u - /dev/fd/3 3<<EOF
MODEL=$name
SIM=$sim
L2_KIB=$installed
CACHE_ARG=$flag
RUN=build/core-model/rtl/$name
EOF
}
check_pair f2-v1        0    0    ''
check_pair f2-v1-bypass 4096 0    --no-l2
check_pair f2-v1-l2     4096 4096 ''
"$model" config design | grep -Fx 'csr_head=0' >/dev/null

# A sweep may vary the C++ options freely. The paired replay must not
# silently run a different RTL image under the same name.
reject() {
  if env "$@" ./replay_rtl.sh --show-config >/dev/null 2>&1; then die "accepted $*"; fi
}
reject MODEL=f2-v1 CORE=inorder
reject MODEL=f2-v1 VECTOR=1
reject MODEL=f2-v1 MMU=0
reject MODEL=f2-v1 L2_KIB=4096
reject MODEL=f2-v1-l2 L2_KIB=0
reject MODEL=f2-v1-bypass L2_KIB=1024
reject MODEL='f2-v1-l2 l2=0'
reject MODEL=f2-v1-unknown
if "$model" config f2-v1-unknown >/dev/null 2>&1; then die "accepted unknown preset"; fi
CORE=ooo L2_KIB=1024 ./replay_rtl.sh --show-config |
  grep -Fx 'MODEL=design lat=40 icache=64 iways=8 dcache=32 dways=8 used=1 tlb2=2048 fence=1 l2=1024 l2lat=7' >/dev/null

# Signal a need to review the preset if the source defaults change.
rtl() {
  local file=../../rtl/$1 field
  local decl='^[[:space:]]*(localparam|parameter)[[:space:]]+(int[[:space:]]+unsigned|bit)[[:space:]]+'
  shift
  for field; do
    grep -Eq "$decl${field%=*}[[:space:]]*=[[:space:]]*${field#*=}[[:space:]]*([,;]|$)" "$file" ||
      die "$file changed, check $field against f2-v1"
  done
}
rtl ooo/slop_ooo_pkg.sv NUM_LANES=2 WINDOW=32 NUM_REGS=64 ALUQ=6 MEMQ=8 SLOWQ=3 \
  HEADQ=4 NUM_STORES=8 NUM_BRANCHES=16 NUM_PAGES=128 LINES_EARLY=1
rtl ooo/slop_ooo_fetch.sv NEAR=256 FAR=4096 PLACES=32
rtl core/slop_cache_pkg.sv BPRED_IW=13 BPRED_TABLES=4 JPRED_IW=9 TLB2_SETS=512
rtl core/slop_cpu.sv LINE_BYTES=64
rtl fpga/slop_fpga_top.sv IC_SETS=128 IC_WAYS=8 DC_SETS=64 DC_WAYS=8 L2_KIB=0 L2_WAYS=8
echo 'F2 presets and paired replay settings passed'
