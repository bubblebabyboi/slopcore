#!/usr/bin/env bash
# Replay one window at a time to bound peak memory. Supply a fresh output path.
set -euo pipefail
export LC_ALL=C
[[ $# == 2 ]] || { echo "usage: $0 TRACE_DIRECTORY NEW_DIRECTORY" >&2; exit 2; }
d=$(cd "$(dirname "$0")" && pwd)
input=$(cd "$1" && pwd)
mkdir "$2"
out=$(cd "$2" && pwd)
cd "$d/../../.."
make -C tools/core-model all
(cd "$input"; shasum -a 256 -c "$d/inputs.sha256")
m=build/core-model
for name in boot gcc gzip python ssh; do
  for i in {1..9}; do
    k=$name-$i
    t=$input/$k.trc.gz
    "$m/core-model" memory f2-v1-bypass lat=40,120 \
      + f2-v1-l2 lat=40,120 + f2-v1-l2 dcache=64 dways=8,16 load=3,4 lat=40,120 \
      + f2-v1-l2 icache=64 dcache=128 dways=8,32 load=3,4 lat=40,120 \
      + f2-v1-l2 icache=128 dcache=32,64,128 dways=8 load=3 lat=40,120 \
      + f2-v1-l2 icache=128 dcache=64 dways=8 load=4 lat=40,120 \
      + f2-v1-bypass lat=84 l2lat=11 utlb2m=32 \
      + f2-v1-l2 icache=64,128 dcache=32,64,128 lat=84 l2lat=11 utlb2m=32 \
      : "$t" >"$out/$k.tsv"
    "$m/misses" l1 "$t" >"$out/recorded-$k.counts"
    "$m/misses" l1 virtual "$t" >"$out/virtual-$k.counts"
  done
done
awk 'FNR>1 || NR==1' "$out"/*.tsv >"$out/windows.tmp"
mv "$out/windows.tmp" "$out/windows.tsv"
awk -f "$d/maps.awk" "$out"/*.counts >"$out/addressing.tsv"
cmp "$d/addressing.tsv" "$out/addressing.tsv"
cmp "$d/windows.tsv" "$out/windows.tsv"

src=tools/core-model
"${CXX:-c++}" -std=c++17 -O2 -I"$src" "$d/banks.cpp" "$src/trace.cpp" -o "$out/banks"
"$out/banks" "$input"/{boot,gcc,gzip,python,ssh}-[1-9].trc.gz >"$out/banks.tsv"
cmp "$d/banks.tsv" "$out/banks.tsv"
