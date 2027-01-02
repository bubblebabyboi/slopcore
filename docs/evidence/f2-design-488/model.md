# How much latency can a higher clock afford?

The least disruptive option worth exploring is localized retiming along
the refill and correction paths. In a more expansive sensitivity test we
added a cycle to **every fetch-to-rename path and every L2 access**.
At 322.265625 MHz those changes together cost 0.71–1.44% more cycles
than the unchanged pipeline at the same frequency. This estimates
the cost of extra latency. Timing closure still requires routing.
Moving a register only on a rare path may have a different cost.

## A decision at 300 MHz

Use the unchanged design at 300 MHz as a hypothetical next-best option.
The last step to 322.265625 MHz gives 7.42% more cycles per second.
Memory already takes more core cycles at the faster clock. For a fixed
instruction trace, the percentage below is
`100 × ((322.265625 / 300) × cycles300 / cycles322 − 1)`.

| 322.265625 MHz scenario vs unchanged 300 MHz | Boot | GCC | gzip | Python | SSH |
|---|---:|---:|---:|---:|---:|
| Extra fetch and L2 cycle | +2.61% | +4.80% | +6.06% | +5.56% | +4.51% |
| Four-cycle load hit | +2.63% | +3.77% | +1.65% | +3.28% | +3.53% |
| Two-cycle integer ALU | +0.75% | +1.91% | −8.97% | +1.61% | −1.23% |

The [warm CoreMark trace](coremark.md) is more sensitive to an extra load
cycle than any of these windows. This makes an across-the-board switch to
four-cycle loads unattractive even though it still gives positive results
here. The two-cycle ALU loses useful work on gzip and SSH relative to
the 300 MHz alternative. No 300 MHz or 322 MHz result has been measured
on the FPGA.

## Inputs and interpretation

The CPU model at [652e2d5f](https://github.com/bubblebabyboi/slopcore/commit/652e2d5fb942a8694e703f9d89b248e49fa2e8ee)
uses the `f2-v2-l2` preset. It represents the released two-lane scalar
configuration with Sv39, 64 KiB L1I, 128 KiB L1D and 4 MiB L2. We replayed
nine 10,000,001-instruction regions per workload. We summed cycles before
computing ratios. The 45 windows cover 450,000,045 measured instructions
per configuration. Each of 14 configurations used identical inputs.
All 180 baseline rows reproduced the prior four-clock study, including
the cache and walk counters. Running three trace workers took 17m 45s.

- `lat` is external memory delay. The four base settings, 84, 90, 101 and
  108 cycles, correspond to 250, 266⅔, 300 and 322.265625 MHz. They keep
  the [external term](../l1-model-557/calibration.md) near 336 ns.
- `front` changes fetch-to-rename latency from 5 to 6. `recover` changes
  wrong-branch recovery from 3 to 4. `lag` changes the minimum delay
  from result to retirement from 4 to 5.
- `l2lat` changes the model's **effective** L2 term from 11 to 12.
  The RTL's uncontended L2 controller returns its first word after
  eight cycles. These have different measurement boundaries.
- `load` changes dependent load latency from 3 to 4. `alu` changes integer
  result latency from 1 to 2. Joint cases were replayed directly.

The trace model omits wrong-path memory traffic and some branch and
translation details. It does not simulate net delays or a new handshake.
The regions exclude most of a complete program and are not independent
random trials. Repeat RTL and physical F2 measurements before using a
small modeled advantage to justify a change.

## Reproduce

[Saved results](windows.tsv) contain all rows in configuration, trace,
instructions, cycles, I misses, D misses, L2 hits, L2 misses, dirty L1
evictions and page walks order. Run these commands at the repository
root. The optional rerun requires the original [trace files](../l1-model-557/inputs.sha256)
and the model revision above. The script processes one window at a time.

```sh
d=docs/evidence/f2-design-488
awk -f "$d/summary.awk" "$d/windows.tsv"
mkdir -p build
bash "$d/sweep.sh" "$WINDOWS" > build/latency.tsv
awk -f "$d/summary.awk" build/latency.tsv
```

## Cycle totals and comparisons

| Model settings | Boot | GCC | gzip | Python | SSH |
|---|---:|---:|---:|---:|---:|
| `lat=84` | 184693967 | 105075109 | 76735745 | 95292759 | 100765359 |
| `lat=90` | 191410274 | 106043004 | 77014896 | 96173379 | 102456672 |
| `lat=101` | 203723639 | 107817801 | 77526707 | 97788380 | 105557588 |
| `lat=108` | 211559314 | 108947529 | 77852426 | 98816486 | 107531084 |
| `lat=108 l2lat=12` | 213045536 | 109939966 | 78057221 | 99277409 | 108200855 |
| `lat=108 front=6` | 211784849 | 109519376 | 78320221 | 99055917 | 107826819 |
| `lat=108 recover=4` | 211787334 | 109508809 | 78318265 | 99090948 | 107825387 |
| `lat=108 lag=5` | 212636615 | 109858168 | 78451000 | 99745480 | 108408732 |
| `lat=108 load=4` | 213238574 | 111610922 | 81931147 | 101710277 | 109522241 |
| `lat=108 alu=2` | 217215691 | 113654480 | 91484312 | 103379786 | 114805373 |
| `lat=108 front=6 recover=4` | 212029017 | 110124845 | 78842597 | 99343319 | 108144210 |
| `lat=108 front=6 l2lat=12` | 213271247 | 110511223 | 78520192 | 99517081 | 108496099 |
| `lat=108 load=4 recover=4` | 213465560 | 112172013 | 82421610 | 101986834 | 109814873 |
| `lat=108 load=4 front=6 recover=4 l2lat=12` | 215189554 | 113773606 | 83182951 | 102715143 | 110800661 |

| Throughput vs 250 MHz | Boot | GCC | gzip | Python | SSH |
|---|---:|---:|---:|---:|---:|
| `lat=90` | +2.92% | +5.69% | +6.28% | +5.69% | +4.91% |
| `lat=101` | +8.79% | +16.95% | +18.78% | +16.94% | +14.55% |
| `lat=108` | +12.54% | +24.32% | +27.06% | +24.31% | +20.80% |
| `lat=108 l2lat=12` | +11.75% | +23.20% | +26.72% | +23.73% | +20.05% |
| `lat=108 front=6` | +12.42% | +23.68% | +26.30% | +24.01% | +20.46% |
| `lat=108 recover=4` | +12.42% | +23.69% | +26.30% | +23.97% | +20.47% |
| `lat=108 lag=5` | +11.97% | +23.29% | +26.09% | +23.15% | +19.82% |
| `lat=108 load=4` | +11.65% | +21.36% | +20.73% | +20.77% | +18.60% |
| `lat=108 alu=2` | +9.61% | +19.18% | +8.12% | +18.82% | +13.14% |
| `lat=108 front=6 recover=4` | +12.29% | +23.00% | +25.46% | +23.65% | +20.11% |
| `lat=108 front=6 l2lat=12` | +11.63% | +22.57% | +25.98% | +23.43% | +19.72% |
| `lat=108 load=4 recover=4` | +11.53% | +20.75% | +20.01% | +20.45% | +18.28% |
| `lat=108 load=4 front=6 recover=4 l2lat=12` | +10.64% | +19.05% | +18.92% | +19.59% | +17.23% |

| Change in cycles vs 322 MHz with unchanged pipeline | Boot | GCC | gzip | Python | SSH |
|---|---:|---:|---:|---:|---:|
| `l2lat=12` | +0.70% | +0.91% | +0.26% | +0.47% | +0.62% |
| `front=6` | +0.11% | +0.52% | +0.60% | +0.24% | +0.28% |
| `recover=4` | +0.11% | +0.52% | +0.60% | +0.28% | +0.27% |
| `lag=5` | +0.51% | +0.84% | +0.77% | +0.94% | +0.82% |
| `load=4` | +0.79% | +2.44% | +5.24% | +2.93% | +1.85% |
| `alu=2` | +2.67% | +4.32% | +17.51% | +4.62% | +6.76% |
| `front=6 recover=4` | +0.22% | +1.08% | +1.27% | +0.53% | +0.57% |
| `front=6 l2lat=12` | +0.81% | +1.44% | +0.86% | +0.71% | +0.90% |
| `load=4 recover=4` | +0.90% | +2.96% | +5.87% | +3.21% | +2.12% |
| `load=4 front=6 recover=4 l2lat=12` | +1.72% | +4.43% | +6.85% | +3.95% | +3.04% |
