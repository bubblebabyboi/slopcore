# Sensitivity of a warm CoreMark loop to pipeline changes

The published [250 MHz board run](../f2-250mhz-f79d7c66/README.md#coremark)
measured **6.268471 CoreMark/MHz** with L2 enabled. These experiments
use the CPU model to vary one timing assumption at a time. They cannot
produce or replace an official score.

## Measured trace and model error

Both binaries come from the 25,000-iteration GCC 16.2.0 `-O3` profile-guided
kit. We recorded the first 1,200,000 testbench cycles on the released RTL,
with scalar FPGA timing, Sv39 present, a 4 ns RTC, 64/128 KiB L1, 4 MiB L2
and 38-cycle AXI responses without gaps. Bare-metal CoreMark runs with
address translation inactive. The two traces match all seven
[follow-up variants](https://github.com/bubblebabyboi/slopcore/blob/b5dd4851/docs/evidence/f2-266mhz-486/controls.md).
The model uses a longer external delay, but this warm measurement window
has zero modeled cache misses at either external latency.

The unmarked trace rule in `tools/core-model/trace.cpp` excludes the
first quarter. Subtract retirement cycles at zero-based indices
`floor(N/4)` and `N-1`, matching `tools/core-model/ooo.cpp`. The
cycle counts below all cover the same instructions within each seed set.

| Seed set | Trace records | Measured instructions | RTL cycles | Model cycles | Model shortfall |
|---|---:|---:|---:|---:|---:|
| Performance | 1,630,646 | 1,222,984 | 880,866 | 805,292 | 8.58% |
| Validation | 1,630,433 | 1,222,824 | 879,459 | 803,514 | 8.64% |

The model is optimistic. A fraction of a percent in this study does
not establish a real hardware difference. Compare the magnitude and
direction across both seeds before choosing an RTL experiment.

## Cycle estimates at 322.265625 MHz

The reference uses the `f2-v2-l2` preset with `lat=108`. A row that
changes multiple parameters is a joint replay. The table measures how
much **more time in cycles** each change would take at the same clock.
The integer latency trial exposes all affected dependencies. It does
not predict the cost of registering a rare operation on its own.

| Change to reference | Performance cycles | Extra | Validation cycles | Extra |
|---|---:|---:|---:|---:|
| `l2lat=12` | 805292 | +0.00% | 803514 | +0.00% |
| `front=6` | 806578 | +0.16% | 804468 | +0.12% |
| `recover=4` | 806301 | +0.13% | 804453 | +0.12% |
| `lag=5` | 809625 | +0.54% | 806802 | +0.41% |
| `load=4` | 888312 | +10.31% | 885055 | +10.15% |
| `alu=2` | 886520 | +10.09% | 883187 | +9.92% |
| `front=6 recover=4` | 807797 | +0.31% | 805579 | +0.26% |
| `front=6 l2lat=12` | 806578 | +0.16% | 804468 | +0.12% |
| `load=4 recover=4` | 889138 | +10.41% | 885929 | +10.26% |
| `load=4 front=6 recover=4 l2lat=12` | 890143 | +10.54% | 886907 | +10.38% |

Moving from 300 to 322.265625 MHz buys **7.42%** more cycles per second.
A change adding 10.31% more cycles for the same work would leave that
loop about 2.6% slower than an unchanged design at 300 MHz. This comparison
is conditional on both designs meeting timing. It favors local control
registers over adding a cycle to every ALU or load dependency.

## Reproduction

Use the `f2-v2-l2` build of the model at `652e2d5f`. For each saved
`+slop_trace` file, check its SHA-256 and pack it with the command
below. The [sweep](sweep.sh) lists the other ten configurations. Replace
the four-value latency list with the respective configuration to run
each test. The two external latencies at 250 and 322 MHz are 84 and
108 cycles. Check both traces against their own baseline.

```bash
build/core-model/core-model pack < pgo-performance.trace | gzip -1 > performance.trc.gz
build/core-model/core-model memory f2-v2-l2 lat=84,90,101,108 : performance.trc.gz
build/core-model/core-model memory f2-v2-l2 lat=108 load=4 : performance.trc.gz
```

```text
4d0580e1afd50f648baca80c5cba431f5d29d550d0d73cf51c9edd38394574d5  pgo-performance.trace
18227ac075d11586268ea60de9c8a6fc6718b835899dd37ae77d75ae392a39e1  pgo-validation.trace
```
