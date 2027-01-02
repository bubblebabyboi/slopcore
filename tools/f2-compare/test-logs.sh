#!/usr/bin/env bash
# Synthetic host and payload fixtures exercise the transcript parser.
# The UART records are from a release whose firmware reports time at 250 MHz.
set -euo pipefail
export LC_ALL=C
root=$(cd "$(dirname "$0")/../.." && pwd)
check=$root/sw/bench/coremark/check_f2.sh
records=$root/docs/evidence/f2-250mhz-coremark-2026-12-30
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir logs
afi=agfi-00000000000000001
for mode in validation performance; do
  saved=$records/frost-$mode.txt
  name=pgo-$mode
  sed -n 's/^Compiler flags   : //p' "$saved" >"$name.flags"
  printf 'test' >"$name.bin"
  sed '/^\[slop_host\]/,$d' "$saved" >"logs/$name.uart"
  cat >"logs/$name.info" <<EOF
slot=0
afi=$afi
shell=0x10212415
vector_bits=0
l2_kib=4096
build_clk_khz=266667
core_clk_hz=266666667
core_clk_khz=266667
EOF
  cat >"logs/$name.host" <<EOF
[slop_host] slot 0: AFI $afi, shell 0x10212415
[slop_host] no vector unit: a vector instruction is an illegal instruction
[slop_host] second-level cache: 4096 KiB, on
[slop_host] core clock 266.666667 MHz (fixed MMCM, OCL CLK_KHZ=266667)
[slop_host] loaded $name.bin: 4 bytes at 0x80000000 (PCIS 0x0), fully verified in 0.000 s
[slop_host] SoC released: boot PC 0x1000, caches on, timeout 120 s
[slop_host] result: PASS (SLOP TEST PASS coremark) after 15.100 s, 4026666672 core cycles
[slop_host] measured core clock: 266.667 MHz (cycle counter / wall time; expected 266.666667 MHz)
[slop_host] core clock during the run: 266666667.0 Hz over 15.1 s (+0.000 ppm from nominal; error below 400.000 ppm)
[slop_host] traps: 0, STATUS 0x00000000
[slop_host] second-level cache written back and SoC held in 0.099 ms
[slop_host] second-level cache: 0 hits, 400 misses, 0 lines written back
EOF
done
sha256sum -- *.bin *.flags >SHA256SUMS
reject() {
  if bash "$check" --release "$@" "$afi" logs >out 2>err || grep -q mcycle= out; then
    echo "accepted inconsistent transcript for $*" >&2
    exit 1
  fi
}
args=(on --clock-hz 266666667)
bash "$check" --release "${args[@]}" "$afi" logs >out
grep -Fq 'CoreMark/MHz=6.268804 CoreMark/s=1671.681114' out
reject
reject on
reject off --clock-hz 266666667
reject on --clock-hz 266667000
for mutation in 'info:s/266667/266666/g' 'host:/CLK_KHZ/d' 'host:/expected/s/266.666667/250.000000/' \
  'host:s/266666667.0 Hz/249999999.0 Hz/' 'host:s/400.000 ppm/1100.000 ppm/' \
  'host:/hits/d' 'host:/hits/s/400/0/' 'host:/KiB/p' 'host:/traps/s/0,/1,/' \
  'uart:/Total time/s/15.952006/14.955005/' 'uart:s/0xcc42/0xcc41/'; do
  file=logs/pgo-performance.${mutation%%:*}
  sed "${mutation#*:}" "$file" >bad
  if cmp -s "$file" bad; then echo "ineffective mutation $mutation" >&2; exit 1; fi
  mv "$file" good
  mv bad "$file"
  reject "${args[@]}"
  mv good "$file"
done
for file in logs/*.host; do
  sed -e '/second-level cache written/d' -e '/ hits, /d' -e 's/KiB, on/KiB, off (--l2 switches it on)/' "$file" >off
  mv off "$file"
done
bash "$check" --release off --clock-hz 266666667 "$afi" logs >out
grep -q '^pgo-performance ' out
echo 'Checked synthetic MMCM, cache mode, host clock and UART reports'
