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
