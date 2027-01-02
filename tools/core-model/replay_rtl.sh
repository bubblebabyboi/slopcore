#!/usr/bin/env bash
# Real programs in the RTL simulator (docs/CORE_MODEL.md, "Real programs in the
# RTL"): the simulated F2 goes on where QEMU stopped, and its own counters say
# how fast it is. A quarter of an hour for each program.
#
#   tools/core-model/record_qemu.sh memory    saves the programs (Linux and QEMU)
#   tools/core-model/replay_rtl.sh [NAME...]  runs them, or only these: boot gcc
#                                             python gzip ssh. JOBS=N at once
#
# CORE=ooo takes the out-of-order core, else it is the reference core.
# L2_KIB=1024 adds a second-level cache. MODEL="..." gives the options of the model
# (default: legacy replay). Needs Verilator and a RISC-V GCC.
# MODEL=f2-v1, f2-v1-bypass, f2-v1-l2 or f2-v2-l2 selects the scalar RTL and
# its model. Use --show-config to inspect the pairing without a build.
set -euo pipefail
cd "$(dirname "$0")/../.."
OUT=build/core-model
SIM_DIR=build/sim
cache_arg=
axi_lat=38:38
case ${MODEL:-} in
  f2-v1|f2-v1-bypass|f2-v1-l2|f2-v2-l2)
    size=4096
    data=32
    if [[ $MODEL == f2-v2-l2 ]]; then
      data=128
      axi_lat=82:82  # Keep the two-cycle offset used by the v1 testbench.
    fi
    if [[ $MODEL == f2-v1 ]]; then size=0; fi
    if [[ $MODEL == f2-v1-bypass ]]; then cache_arg=--no-l2; fi
    if [[ ${CORE:-ooo} != ooo || ${L2_KIB:-$size} != "$size" ||
          ${MMU:-1} != 1 || ${VECTOR:-0} != 0 || ${DCACHE_KIB:-$data} != "$data" ]]; then
      echo "$MODEL requires CORE=ooo L2_KIB=$size MMU=1 VECTOR=0 DCACHE_KIB=$data" >&2
      exit 2
    fi
    export CORE=ooo L2_KIB=$size MMU=1 VECTOR=0 DCACHE_KIB=$data
    SIM_DIR=build/sim-v0
    if [[ $data == 128 ]]; then SIM_DIR+=-d128; fi
    RUN=$OUT/rtl/$MODEL ;;
  f2-v*) echo "expected a single F2 replay preset" >&2; exit 2 ;;
  *)
    export L2_KIB=${L2_KIB:-0} MODEL=${MODEL:-} CORE=${CORE:-}
    RUN=$OUT/rtl/${CORE:+${CORE}_}l2_$L2_KIB ;;
esac
if [ -z "$MODEL" ]; then
  MODEL="lat=40 icache=64 iways=8 dcache=32 dways=8 used=1 tlb2=2048 fence=1"
  [ "$L2_KIB" = 0 ] || MODEL+=" l2=$L2_KIB l2lat=$((L2_KIB > 4096 ? 9 : L2_KIB > 1024 ? 8 : 7))"
  [ "$CORE" != ooo ] || MODEL="design $MODEL"
fi
SIM=$SIM_DIR/fpga_top_tb_f2_${CORE:+${CORE}_}fpga
[ "$L2_KIB" = 0 ] || SIM+=_l2_$L2_KIB

if [[ ${1:-} == --show-config ]]; then
  printf 'MODEL=%s\nSIM=%s\nL2_KIB=%s\nCACHE_ARG=%s\nRUN=%s\n' "$MODEL" "$SIM" "$L2_KIB" "$cache_arg" "$RUN"
  if [[ $MODEL == f2-v2-l2 ]]; then printf 'DCACHE_KIB=%s\nAXI_LAT=%s\n' "$data" "$axi_lat"; fi
  exit 0
fi

if [ "${1:-}" != one ]; then
  [ $# -gt 0 ] || set -- boot gcc python gzip ssh
  make -s -C tools/core-model
  make -s -C sim COV=0 L2_KIB="$L2_KIB" "../$SIM"
  mkdir -p "$RUN"
  printf '%s\n' "$@" | xargs -P "${JOBS:-2}" -I{} sh -c "tools/core-model/replay_rtl.sh one {} > $RUN/{}.txt" &&
    for name in "$@"; do cat "$RUN/$name.txt"; done
  exit
fi

name=$2 saved=$OUT/rtl/$2-1 run=$RUN/$2
CC=$(command -v riscv64-unknown-elf-gcc riscv64-elf-gcc | head -1)
# The last part of the window is left out: the RTL has other interrupts and
# must not need a page of the disk that QEMU did not read in the window.
n=$(($(gzip -dc "$saved.trc.gz" | wc -c) / 24))
"$CC" -nostdlib -march=rv64gc -mabi=lp64d -Wl,-Ttext=0x8003c000 -DWARM=$((n / 4)) \
  -DCOUNT=$((n * 6 / 10)) tools/core-model/restore.S -o "$run.elf"
"${CC%gcc}objcopy" -O binary "$run.elf" "$run.bin"

# The text of the trace is large and goes through a pipe.
rm -f "$run.pipe"
mkfifo "$run.pipe"
{ $OUT/core-model pack names="$name" | gzip -1; } < "$run.pipe" > "$run.trc.gz" &
packer=$!
: > "$run.log"
if [[ $MODEL == f2-v* ]]; then printf 'core-model preset=%s\n' "$MODEL" >> "$run.log"; fi
if ! $SIM 2000000000 ${cache_arg:+"$cache_arg"} --axi-lat "$axi_lat" --axi-gap 0 --axi-ready 100 --uart-pop 100 \
  --pages "$saved.pages" --load "0x8003c000=$run.bin" --boot 0x8003c000 --finisher \
  --fail-string "Kernel panic" "+slop_trace=$run.pipe" >> "$run.log" 2>&1; then
  kill $packer 2> /dev/null || true
  tail -20 "$run.log" >&2
  exit 1
fi
wait $packer
rm -f "$run.pipe"

$OUT/core-model restored "$run.trc.gz" "$saved.trc.gz"
if [[ $MODEL == f2-v* ]]; then echo 'core-model complete' >> "$run.log"; fi
grep -o 'SLOP_PERF v1.*' "$run.log" | tr ' ' '\n' | awk -F= -v name="$name" '
  { v[$1] = $2 }
  END { k = v["instret"] / 1000
    printf "%s: %d instructions, %.3f per cycle\n", name, v["instret"], v["instret"] / v["cycles"]
    printf "  per 1,000 instructions: %.2f I$ misses, %.2f D$ misses, %.2f wrong branches", \
      v["ic_miss"] / k, v["dc_miss"] / k, v["br_miss"] / k
    if ("jalr_redir" in v) printf ", %.2f JALR redirects", v["jalr_redir"] / k
    printf "\n"
    if (v["stk_flush"] != "")
      printf "  of all cycles: %.0f%% waiting for code, %.0f%% after a wrong guess, %.0f%% for a load\n", \
        100 * v["stk_fetch"] / v["cycles"], 100 * v["stk_flush"] / v["cycles"], \
        100 * v["stk_load"] / v["cycles"]
    else printf "  of all cycles: %.0f%% I$ misses, %.0f%% D$ misses, %.0f%% page walks, %.1f%% PMP verdicts\n", \
      100 * v["stk_fetch_miss"] / v["cycles"], 100 * v["stk_dc_miss"] / v["cycles"], \
      100 * (v["stk_fetch_itlb"] + v["stk_dtlb"]) / v["cycles"], \
      100 * (v["stk_fetch_pmp"] + v["stk_pmp"]) / v["cycles"] }'
# shellcheck disable=SC2086
$OUT/core-model rtl $MODEL : "$run.trc.gz"
