# GCC branch misses and the fallback counters (#171)

On the saved GCC run with the 4 MiB L2, the simulated core missed 75,474
conditional branches. The timed model missed 74,525 on those retired
instructions. The gap was **949 misses in 8,045,472 instructions**, or
0.118 per thousand. With L2 bypassed the gap was 300 in 8,199,251.

The older two-table GCC result in [the core model notes](../../CORE_MODEL.md)
was a different comparison. Replaying that archived stream reproduces
107,004 RTL misses and 86,064 misses with immediate training on 8,237,673
instructions. The RTL has since gained four direction tables and a fix to
keep the block address when a redirect delays a lookup. On the 4 MiB run,
immediate training with the four-table predictor gives 73,371 misses.
The timed model accounts for 1,154 more. Retirement traces omit wrong-path
fetches, so these totals cannot attribute the remaining gap to a particular
hardware event.

## Would trusting a weakly taken row help?

A confident tagged entry wins first. Otherwise the core trusts a row of
two-bit counters at 0 or 3. At 1 or 2 it falls back to one of 64 fast
counters. The trial lets state 2 say taken. Both four-table policies train
independently on the same retired stream, including warmup. Different
mistakes can change which tagged entries they allocate later.

In the GCC run with L2, this corrected 18,815 predictions and spoiled
17,574 others. The net saving was 1,241 misses, or 1.69% of the untimed
baseline. Across the five L2 streams the saving was 2,527 of 228,358
(1.11%). On the seven short traces in the repository the trial lost
9 predictions (1,388 versus 1,379). The default predictor stays unchanged.
A decision to change hardware needs fresh RTL measurements of misses and
cycles across more windows.

## Saved replay results

These are Verilator runs of the scalar, two-lane F2 configuration with the
MMU on, a 4 MiB L2 enabled or bypassed, and fixed AXI latency of 38 cycles.
The capture and timed model used commit `0c2c7365`. The two untimed
columns come from `misses rows` built on `e0b5c336` with this change.
Each row uses the same packed trace for all models and the matching
`SLOP_PERF` counters. Instruction and branch totals matched the logs.
Timer interrupts differ between runs, so the two settings describe
different streams. The trial is an untimed model experiment only.

| L2 | Program | Instructions | Branches | Before trap | RTL misses | Timed model | Untimed four | Untimed trial | Net saved |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4 MiB | GCC | 8,045,472 | 1,230,036 | 7 | 75,474 | 74,525 | 73,371 | 72,130 | 1,241 |
| 4 MiB | Linux boot | 8,227,994 | 1,147,214 | 144 | 40,554 | 40,720 | 39,814 | 38,984 | 830 |
| 4 MiB | Python | 8,001,075 | 949,871 | 1,163 | 9,724 | 9,728 | 9,480 | 9,401 | 79 |
| 4 MiB | gzip | 8,445,026 | 1,470,694 | 7 | 68,119 | 68,018 | 67,304 | 67,098 | 206 |
| 4 MiB | SSH | 8,024,571 | 1,018,546 | 355 | 39,635 | 39,105 | 38,389 | 38,218 | 171 |
| Bypassed | GCC | 8,199,251 | 1,250,040 | 12 | 76,344 | 76,044 | 74,526 | 73,113 | 1,413 |
| Bypassed | Linux boot | 8,061,484 | 1,126,722 | 175 | 38,417 | 38,746 | 38,130 | 37,562 | 568 |
| Bypassed | Python | 8,011,886 | 950,644 | 1,156 | 9,718 | 9,744 | 9,477 | 9,382 | 95 |
| Bypassed | gzip | 8,082,655 | 1,403,406 | 10 | 65,025 | 64,807 | 64,203 | 64,069 | 134 |
| Bypassed | SSH | 8,001,993 | 1,006,307 | 343 | 39,291 | 39,130 | 38,363 | 37,936 | 427 |

“Before trap” counts conditional branches whose next recorded PC is a
trap handler. The untimed models omit these branches from prediction
and training because the trace hides their direction. RTL counters can
still include them. The timed model also represents timing and training
differently from the immediate-update sweep.

## Reproduce

Run from the repository root. The first command builds and checks the
model. The second uses the small tracked fixtures. The third needs saved
`replay_rtl.sh` captures, which are local build artifacts.

```bash
make -C tools/core-model check
build/core-model/misses rows tools/core-model/tests/*.trc.gz
for preset in f2-v1-l2 f2-v1-bypass; do
  for program in gcc boot python gzip ssh; do
    p=build/core-model/rtl/$preset/$program
    grep '^SLOP_PERF ' "$p.log"
    build/core-model/misses rows "$p.trc.gz"
  done
done
```

For the timed comparison, use `build/core-model/core-model accuracy "$preset" : "$p"`
from the capture revision. Read `model_direction_misses` alongside
`rtl_br_miss`. Indirect jumps and returns have separate counters.
`misses rows` reports `two_wrong` for the historical two-table design,
`four_wrong` for the baseline and `weak_taken_wrong` for the trial.
`corrected - regressed` must equal `four_wrong - weak_taken_wrong`.
The optional `cold` flag resets predictor state at each region start.

GCC trace identifiers are SHA-256 digests of the compressed files.

| Capture | Digest |
|---|---|
| historical | `fc0b6707bb1e8390749833c69f00658780313cd5da5e41a4d603e42a90c0bd29` |
| f2-v1-l2 | `203f3bf1fce37e3d9e884f0874a036e17abaa0cd6e1da0b12d2ea6fd2c932ccf` |
| f2-v1-bypass | `90db53e89c0d3c5558a14d0fecdf4fec77979eae2edb283b4515f677c22c6b60` |
