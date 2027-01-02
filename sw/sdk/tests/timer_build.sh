#!/usr/bin/env bash
# Use one output directory. A stale 100 MHz binary passes its cycle
# assertions while printing wall times 2.5 times too high at 250 MHz.
set -euo pipefail
cd "$(dirname "$0")/../../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

build_timer() {
  make -s -C sw/examples/block_timer OUT="$out/example" SLOP_CORE_HZ="$1" VECTOR=0
}

bin=$out/example/block_timer.bin
build_timer 100000000
cp "$bin" "$out/100.bin"
previous=$out/100.bin
for hz in 250000000 266666667 300000000; do
  build_timer "$hz"
  if cmp -s "$bin" "$previous"; then
    echo "Clock change to $hz Hz did not update block_timer.bin" >&2
    exit 1
  fi
  previous=$out/$hz.bin
  cp "$bin" "$previous"
done
build_timer 100000000
cmp "$bin" "$out/100.bin"

make -s -C sw/sdk/tests -f ../sdk.mk PROG=timer_pair SRCS=timer_pair.c \
  SLOP_SDK=.. SLOP_CORE_HZ=250000000 VECTOR=0 OUT="$out/pair"
test -s "$out/pair/timer_pair.bin"
cc -O2 -std=gnu11 -Wall -Wextra -Werror -Isw/sdk/include sw/sdk/tests/timer_process.c -o "$out/process"
"$out/process"
echo 'Timer build checks passed'
