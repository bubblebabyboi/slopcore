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
# (default: the core as it is). Needs Verilator and a RISC-V GCC.
set -euo pipefail
cd "$(dirname "$0")/../.."
OUT=build/core-model
export L2_KIB=${L2_KIB:-0} MODEL=${MODEL:-} CORE=${CORE:-}
if [ -z "$MODEL" ]; then
  MODEL="lat=40 icache=64 iways=8 dcache=32 dways=8 used=1 tlb2=2048 fence=1"
  [ "$L2_KIB" = 0 ] || MODEL+=" l2=$L2_KIB l2lat=$((L2_KIB > 4096 ? 9 : L2_KIB > 1024 ? 8 : 7))"
  [ "$CORE" != ooo ] || MODEL="design $MODEL"
fi
SIM=build/sim/fpga_top_tb_f2_${CORE:+${CORE}_}fpga
RUN=$OUT/rtl/${CORE:+${CORE}_}l2_$L2_KIB
[ "$L2_KIB" = 0 ] || SIM+=_l2_$L2_KIB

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
if ! $SIM 2000000000 --axi-lat 38:38 --axi-gap 0 --axi-ready 100 --uart-pop 100 \
  --pages "$saved.pages" --load "0x8003c000=$run.bin" --boot 0x8003c000 --finisher \
  --fail-string "Kernel panic" "+slop_trace=$run.pipe" > "$run.log" 2>&1; then
  kill $packer 2> /dev/null || true
  tail -20 "$run.log" >&2
  exit 1
fi
wait $packer
rm -f "$run.pipe"

$OUT/core-model restored "$run.trc.gz" "$saved.trc.gz"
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
