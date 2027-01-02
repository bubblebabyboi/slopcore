# How much does a faster clock help if memory takes the same time?

These estimates use the [F2 v2 CPU model](../../CORE_MODEL.md#modeling-a-faster-core-clock).
The reference is the scalar 250 MHz configuration with two lanes, Sv39,
64 KiB L1I, 128 KiB L1D, 4 MiB L2 and a three-cycle load hit. Every row
uses nine matched windows of 10,000,001 instructions each. The percentage
columns give the change in throughput relative to the first column of cycles.

| Program | 250 MHz cycles | 266⅔ MHz cycles | 300 MHz cycles | 322.265625 MHz cycles | Gain at 266⅔ | Gain at 300 | Gain at 322.265625 |
|---|---:|---:|---:|---:|---:|---:|---:|
| boot | 184693967 | 191410274 | 203723639 | 211559314 | +2.92% | +8.79% | +12.54% |
| gcc | 105075109 | 106043004 | 107817801 | 108947529 | +5.69% | +16.95% | +24.32% |
| gzip | 76735745 | 77014896 | 77526707 | 77852426 | +6.28% | +18.78% | +27.06% |
| python | 95292759 | 96173379 | 97788380 | 98816486 | +5.69% | +16.94% | +24.31% |
| ssh | 100765359 | 102456672 | 105557588 | 107531084 | +4.91% | +14.55% | +20.80% |

We keep the L2 cost at 11 cycles and hold the external latency term at
roughly 336 ns. Rounding to whole cycles gives 84, 90, 101 and 108 cycles.
The calculation uses the sum of cycles for each program across all nine
windows. Relative throughput is the ratio of frequencies times the old cycle
total divided by the new cycle total. Keeping memory latency fixed in cycles
instead would give every program the clock gains of 6.67%, 20.00% and 28.91%.

The [latency calibration](../l1-model-557/calibration.md) used dependent
loads on an earlier 250 MHz F2 image. Some of that delay may scale with the
core clock. The table also assumes constant load-hit latency and omits
wrong-path traffic. The samples do not represent a whole boot or an entire
application run. Hardware acceptance still requires a routed design and
measurements on the FPGA.

## Reproduce the table

Run this in the repository root with `WINDOWS` pointing to the directory
of [45 original traces](../l1-model-557/inputs.sha256). Process one trace at
a time to bound memory usage.

```bash
set -euo pipefail
export LC_ALL=C
manifest=$PWD/docs/evidence/l1-model-557/inputs.sha256
(cd "$WINDOWS" && sha256sum -c "$manifest")
make -C tools/core-model
out=build/core-model/clock
mkdir -p "$out"
while read -r _ name; do
  build/core-model/core-model memory f2-v2-l2 lat=84,90,101,108 : "$WINDOWS/$name" >"$out/one.tsv"
  tail -n +2 "$out/one.tsv"
done <"$manifest" >"$out/rows.tsv"
head -n 1 "$out/one.tsv" >"$out/all.tsv"
cat "$out/rows.tsv" >>"$out/all.tsv"
awk -f tools/core-model/f2_clock_sweep.awk "$out/all.tsv"
```
