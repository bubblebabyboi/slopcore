#!/usr/bin/env bash
# Records the traces the core model replays (docs/CORE_MODEL.md): builds the
# test programs and the simulator, runs them and writes
# build/core-model/traces/NAME.trc.gz.
#
#   tools/core-model/record.sh              everything but linux, minutes
#   tools/core-model/record.sh NAME...      only these: coremark dhrystone
#                                           kernels programs large large40 linux
#
# Needs Verilator and a RISC-V GCC. CoreMark is fetched on first use, the
# Linux images come from a release of this repository.
set -euo pipefail
cd "$(dirname "$0")/../.."

LINUX_URL=https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-2026-12-26
SCALAR=rv64gc_zba_zbb_zbc_zbs_zcb_zicond_zbkb_zbkx_zkne_zknd_zknh
OUT=build/core-model
TRACES=$OUT/traces
MODEL=$OUT/core-model
# The core of the preset `today`, with the vector unit: some kernels need it, and
# the device tree of the released Linux names it.
SIM=build/sim-v1/soc_rtl_tb_inorder

# build BENCH DIR [make variables]: builds a benchmark, sets $image
build() {
  make -s -C "sw/bench/$1" OUT="$PWD/$OUT/$2" "${@:3}"
  image=0x80000000=$OUT/$2/$1.bin
}

# record NAME LATENCY PACK_OPTIONS EXIT_STRING IMAGE...
# The text trace is large, so it goes through a pipe and never to the disk.
record() {
  local name=$1 lat=$2 pack=$3 exit_string=$4 load=() file status=0
  for file in "${@:5}"; do load+=(--load "$file"); done
  local pipe=$TRACES/$name.pipe
  rm -f "$pipe"
  mkfifo "$pipe"
  # shellcheck disable=SC2086
  { "$MODEL" pack $pack | gzip -1; } < "$pipe" > "$TRACES/$name.part" &
  local packer=$!
  $SIM 4000000000 --mem-lat "$lat:$lat" --mem-gap 0 --mem-ready 100 "${load[@]}" \
    --exit-string "$exit_string" --fail-string "SLOP TEST FAIL" \
    "+slop_trace=$pipe" > "$TRACES/$name.log" 2>&1 || status=$?
  # 141: the packer has all it wants and closed the pipe.
  if [ $status = 0 ] || [ $status = 141 ]; then
    status=0
    wait $packer || status=1
  else
    kill $packer 2> /dev/null || true  # it may still wait for the pipe
  fi
  rm -f "$pipe"
  if [ $status != 0 ]; then
    tail -5 "$TRACES/$name.log" >&2
    echo "record.sh: $name failed, see $TRACES/$name.log" >&2
    exit 1
  fi
  mv "$TRACES/$name.part" "$TRACES/$name.trc.gz"
}

# fetch FILE SHA256
fetch() {
  mkdir -p $OUT/linux
  local file=$OUT/linux/$1
  [ -f "$file" ] || curl -fsSL -o "$file" "$LINUX_URL/$1"
  echo "$2  $file" | shasum -a 256 -c - >&2
}

mkdir -p $TRACES
make -s -C tools/core-model
make -s -C sim VECTOR=1 COV=0 ../$SIM

[ $# -gt 0 ] || set -- coremark dhrystone kernels programs large large40
for name in "$@"; do
  echo "== $name"
  case $name in
    coremark | dhrystone)
      build "$name" "$name" SLOP_MARCH=$SCALAR
      record "$name" 1 names="$name" "SLOP TEST PASS" "$image" ;;
    kernels)
      build kernels kernels VECTOR=1
      record "$name" 1 "" "SLOP TEST PASS" "$image" ;;
    programs)
      build programs programs SLOP_MARCH=$SCALAR
      record "$name" 1 names=sort,tree,interp,lz,hash "SLOP TEST PASS" "$image" ;;
    # 10 to 20 times more data than the D$ holds, with fast and slow memory.
    large | large40)
      build programs large SLOP_MARCH=$SCALAR PROGRAMS_SCALE=24 BENCH_ITERATIONS=1
      lat=1
      [ "$name" = large ] || lat=40
      record "$name" $lat names=sort.l,tree.l,interp.l,lz.l,hash.l "SLOP TEST PASS" "$image" ;;
    linux)
      fetch fw_jump.bin d98908b4ce2187b3a7e26b27f78747b03eb9bd2ee457e4e974d05a49649cacbf
      fetch Image-initramfs 2e55185b25b8abb67318d24f86f455ad2ae259a22528f478303072e148d03aac
      fetch slop-sim.dtb 211402571939496908467c5fbe6f4a814bfa8939bf77b0bd51de4a2db7616e07
      record "$name" 40 "skip=60000000 count=4000000" SLOP_LINUX_BOOT_OK 0x80000000=$OUT/linux/fw_jump.bin \
        0x80200000=$OUT/linux/Image-initramfs 0x83000000=$OUT/linux/slop-sim.dtb ;;
    *) echo "record.sh: no program $name" >&2; exit 1 ;;
  esac
done
ls -l $TRACES/*.trc.gz
