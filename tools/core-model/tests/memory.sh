#!/usr/bin/env bash
# Aggregate marked regions without averaging miss rates or counting retries.
set -euo pipefail
export LC_ALL=C
model=$1
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
"$model" memory f2-v1-bypass + f2-v1-l2 + f2-v1-l2 dcache=1,2 dways=2 \
  : tests/coremark.trc.gz tests/sort.trc.gz >"$t/counts"
diff -u - "$t/counts" <<'EXPECTED'
configuration	trace	instructions	cycles	icache_misses	dcache_misses	l2_hits	l2_misses	dirty_l1_evictions	walks
f2-v1-bypass	coremark	8999	7936	23	18	0	0	0	0
f2-v1-bypass	sort	8999	15370	0	41	0	0	0	0
f2-v1-l2	coremark	8999	8200	23	18	0	41	0	0
f2-v1-l2	sort	8999	15698	0	41	0	41	0	0
f2-v1-l2 dcache=1 dways=2	coremark	8999	8218	23	19	1	41	4	0
f2-v1-l2 dcache=1 dways=2	sort	8999	15852	0	54	13	41	47	0
f2-v1-l2 dcache=2 dways=2	coremark	8999	8200	23	18	0	41	1	0
f2-v1-l2 dcache=2 dways=2	sort	8999	15761	0	48	7	41	26	0
EXPECTED
if "$model" memory f2-v1-l2 + today : tests/coremark.trc.gz >"$t/bad" 2>/dev/null; then
  echo "memory accepted an in-order configuration" >&2
  exit 1
fi
test ! -s "$t/bad"
echo 'memory totals: OK'

# If the total cycles stay fixed, throughput should scale with frequency.
# Use different cycle counts for each region to catch accidental averaging.
head -n 1 "$t/counts" >"$t/windows"
for name in boot gcc gzip python ssh; do
  for n in {1..9}; do
    for latency in 84 90 101 108; do
      printf 'f2-v2-l2 lat=%s\t%s-%s\t10000001\t%d\t0\t0\t0\t0\t0\t0\n' \
        "$latency" "$name" "$n" "$((10000000 + n))"
    done
  done
done >>"$t/windows"
awk -f f2_clock_sweep.awk "$t/windows" >"$t/table"
test "$(grep -cF '| 90000045 | 90000045 | 90000045 | 90000045 | +6.67% | +20.00% | +28.91% |' "$t/table")" = 5
for edit in '2d' '2p' '2s/lat=84/lat=80/' '2s/10000001/10000000/'; do
  sed "$edit" "$t/windows" >"$t/bad"
  if awk -f f2_clock_sweep.awk "$t/bad" >/dev/null 2>&1; then
    echo "accepted malformed clock sweep for $edit" >&2
    exit 1
  fi
done
