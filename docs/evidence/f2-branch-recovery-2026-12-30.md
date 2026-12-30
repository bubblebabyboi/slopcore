# Branch recovery on the 250 MHz F2, 2026-12-30

The sparse test measured **exactly 11 extra cycles per additional committed
branch miss** in all six comparisons. Three board runs each used two seeds.
For each seed, subtract the zero-mask row from the test row in that run,
then divide the difference in cycles by the difference in misses. For
example, run 1 with seed `129da5` and mask `00010000` gives
(321,242 − 299,022) / (2,021 − 1) = 11.

| Mask | Variable sites out of 62 | Minimum cycles per extra miss | Maximum cycles per extra miss |
| --- | ---: | ---: | ---: |
| `00010000` | 2 | 11 | 11 |
| `01010100` | 6 | 66,909 / 6,083 ≈ 10.999342 | 11 |
| `fffffffe` | 62 | 1,243,971 / 127,556 ≈ 9.752352 | 1,216,854 / 124,537 ≈ 9.771024 |

These are inclusive extrema from the integer differences. All 18 differences
and their three-decimal UART ratios agree with the raw counts. Each of the
24 samples retired 557,059 instructions and 258,048 conditional branches
with zero instruction-cache misses, exceptions or interrupts.

The [probe](../../sw/bench/micro_recovery/README.md) changes the direction
pattern while preserving the instruction addresses and taken count. Both
outcomes lead to PC+4. The sparse mask varies only sites 16 and 47.
The lower cost when every site varies shows that one constant does not fit
all three patterns. Queue effects and the loop branch count here. The
counters cannot time the individual issue events in the [nine-cycle
schedule](../OOO_DESIGN.md), separate map restoration from other costs,
or establish an application slowdown. Nested wrong guesses and traps need
separate correctness checks.

## Hardware and inputs

- [Released F2 image](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-30)
  `agfi-0137d4febc74b170c`, source `690a525eb5625c6b1488d08124267525d718f7cb`.
  Two lanes, Sv39 present, scalar, L1 on, no L2. The program ran in M-mode.
- Nominal 250 MHz. A separate 120-second calibration measured 249,999,471 Hz
  with reported error below 116.301 ppm. The ratios use hardware cycles directly.
- Probe source `e9b025e2bcd9a27c03ac5738a6a332792d9d7cfd`, GCC 16.2.0
  `-O2`, 4,096 trips after 256 warm-up trips. The host verified all 5,488
  loaded bytes each time. All three runs returned PASS with zero traps.
- `micro_recovery.bin` SHA-256
  `5a83313fbfe4a7077b60aa144f40146e6bf3ba3f87b50b902e43ff1ce0b5e64e`.

## Raw UART

Each SHA-256 covers the original 15 lines with CRLF after every line,
including the last. The blocks below use LF.

### Run 1

`e158613d6c441d64e2e404ec67c9f8967b210ff0964a8db71daef7ea6c15792d`

```text
RECOVERY seed=129da5 mask=00000000 cycles=299022 instret=557059 branches=258048 misses=1 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=00010000 cycles=321242 instret=557059 branches=258048 misses=2021 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=00010000 extra_cycles=22220 extra_misses=2020 cycles_per_extra_miss=11.000
RECOVERY seed=129da5 mask=01010100 cycles=366617 instret=557059 branches=258048 misses=6146 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=01010100 extra_cycles=67595 extra_misses=6145 cycles_per_extra_miss=11.000
RECOVERY seed=129da5 mask=fffffffe cycles=1535990 instret=557059 branches=258048 misses=126760 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=fffffffe extra_cycles=1236968 extra_misses=126759 cycles_per_extra_miss=9.758
RECOVERY seed=631e7b mask=00000000 cycles=299055 instret=557059 branches=258048 misses=4 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=fffffffe cycles=1543026 instret=557059 branches=258048 misses=127560 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=fffffffe extra_cycles=1243971 extra_misses=127556 cycles_per_extra_miss=9.752
RECOVERY seed=631e7b mask=01010100 cycles=366173 instret=557059 branches=258048 misses=6106 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=01010100 extra_cycles=67118 extra_misses=6102 cycles_per_extra_miss=10.999
RECOVERY seed=631e7b mask=00010000 cycles=321286 instret=557059 branches=258048 misses=2025 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=00010000 extra_cycles=22231 extra_misses=2021 cycles_per_extra_miss=11.000
SLOP TEST PASS micro_recovery
```

### Run 2

`e893e279aecf402c3d6defb60a0c8793222370afb19cd039c17c9a9652b8092b`

```text
RECOVERY seed=129da5 mask=00000000 cycles=299044 instret=557059 branches=258048 misses=3 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=00010000 cycles=321715 instret=557059 branches=258048 misses=2064 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=00010000 extra_cycles=22671 extra_misses=2061 cycles_per_extra_miss=11.000
RECOVERY seed=129da5 mask=01010100 cycles=366441 instret=557059 branches=258048 misses=6130 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=01010100 extra_cycles=67397 extra_misses=6127 cycles_per_extra_miss=11.000
RECOVERY seed=129da5 mask=fffffffe cycles=1527775 instret=557059 branches=258048 misses=125842 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=fffffffe extra_cycles=1228731 extra_misses=125839 cycles_per_extra_miss=9.764
RECOVERY seed=631e7b mask=00000000 cycles=299055 instret=557059 branches=258048 misses=4 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=fffffffe cycles=1524699 instret=557059 branches=258048 misses=125524 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=fffffffe extra_cycles=1225644 extra_misses=125520 cycles_per_extra_miss=9.765
RECOVERY seed=631e7b mask=01010100 cycles=365964 instret=557059 branches=258048 misses=6087 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=01010100 extra_cycles=66909 extra_misses=6083 cycles_per_extra_miss=10.999
RECOVERY seed=631e7b mask=00010000 cycles=321594 instret=557059 branches=258048 misses=2053 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=00010000 extra_cycles=22539 extra_misses=2049 cycles_per_extra_miss=11.000
SLOP TEST PASS micro_recovery
```

### Run 3

`135017a648d0cbf49713f8a704d5b55e623391222f28a11becaac84fbee02ca5`

```text
RECOVERY seed=129da5 mask=00000000 cycles=299044 instret=557059 branches=258048 misses=3 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=00010000 cycles=321231 instret=557059 branches=258048 misses=2020 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=00010000 extra_cycles=22187 extra_misses=2017 cycles_per_extra_miss=11.000
RECOVERY seed=129da5 mask=01010100 cycles=366243 instret=557059 branches=258048 misses=6112 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=01010100 extra_cycles=67199 extra_misses=6109 cycles_per_extra_miss=11.000
RECOVERY seed=129da5 mask=fffffffe cycles=1515898 instret=557059 branches=258048 misses=124540 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=129da5 mask=fffffffe extra_cycles=1216854 extra_misses=124537 cycles_per_extra_miss=9.771
RECOVERY seed=631e7b mask=00000000 cycles=299055 instret=557059 branches=258048 misses=4 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=fffffffe cycles=1519567 instret=557059 branches=258048 misses=124962 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=fffffffe extra_cycles=1220512 extra_misses=124958 cycles_per_extra_miss=9.767
RECOVERY seed=631e7b mask=01010100 cycles=366096 instret=557059 branches=258048 misses=6099 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=01010100 extra_cycles=67041 extra_misses=6095 cycles_per_extra_miss=10.999
RECOVERY seed=631e7b mask=00010000 cycles=321594 instret=557059 branches=258048 misses=2053 imiss=0 exceptions=0 interrupts=0
RECOVERY seed=631e7b mask=00010000 extra_cycles=22539 extra_misses=2049 cycles_per_extra_miss=11.000
SLOP TEST PASS micro_recovery
```
