# Is 128 KiB of instruction cache worth it? How much L2 should we keep?

See the [follow-up 8 MiB comparison](large/README.md) for longer runs with physical cache addresses. The sustained samples show a larger penalty for reducing L2 to 2 MiB than the short windows below.

**Try 128 KiB for both L1 caches and keep 4 MiB L2 first.** With unchanged hit latency and clock speed the model predicts 1.91% more throughput overall. GCC benefits most. If 4 MiB gets in the way of timing or another use for UltraRAM, 2 MiB keeps most of the gain. The 1 MiB option loses to the released layout even with a one-cycle advantage.

This is a CPU model study for [#557](https://github.com/bubblebabyboi/slopcore/issues/557). The [physical F2 baseline](../f2-250mhz-f79d7c66/README.md) has 64 KiB instruction, 128 KiB data and 4 MiB L2 enabled at 250 MHz. All other layouts here are estimates. There is no new bitstream, clock measurement or CoreMark score.

## Cycle change against the released layout

**Negative means fewer cycles.** Results use the FPGA's L2 replacement policy in the timed model. The last column converts the mean cycle ratio to throughput at the same clock. 1 MiB receives its potential one-cycle lookup advantage.

| L1 I/D (KiB) | L2 (MiB) | Linux boot | GCC | Python | gzip | SSH | Mean cycles | Throughput |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 64/128 | 4 | — | — | — | — | — | Baseline | Baseline |
| 64/128 | 2 | +0.79% | +0.87% | +0.81% | 0.00% | +0.89% | +0.67% | −0.67% |
| 64/128 | 1 | +1.84% | +6.60% | +2.97% | −0.25% | +2.94% | +2.80% | −2.72% |
| 128/128 | 4 | −0.97% | −4.37% | −1.72% | −0.09% | −2.15% | −1.87% | **+1.91%** |
| 128/128 | 2 | −0.17% | −3.52% | −0.93% | −0.09% | −1.35% | −1.22% | **+1.24%** |
| 128/128 | 1 | +0.84% | +2.10% | +1.22% | −0.34% | +0.63% | +0.89% | −0.88% |

- **Larger instruction cache alone.** 42 of 45 windows improved, three tied and none regressed. A drop below about 245.3 MHz erases the average gain over today's 250 MHz design. Keep the 250 MHz target and existing pipeline for an implementation trial.
- **L2 alone with both L1s at 128 KiB.** Relative to 4 MiB, 2 MiB costs 0.66% more cycles and 1 MiB costs 2.81% more. GCC takes 0.90% and 6.77% more cycles respectively. At unchanged pipeline latency the 2 MiB design would need about 251.7 MHz to match the 4 MiB design at 250 MHz.
- **Sensitivity.** The stock model predicts 1.93% higher throughput for 128/128 with 4 MiB. Its simpler replacement policy puts the cycle cost of cutting L2 at 1.21% for 2 MiB and 4.13% for 1 MiB, holding both L1s at 128 KiB. At equal lookup latency the 1 MiB penalty increases to 3.35% with tree replacement and 4.67% with stock replacement. See [all configurations](summary.tsv).

## Why the sizes matter

The [mapped replay](mapped-misses.tsv) helps explain the cycle changes. Each cell is misses per thousand instructions. The last three columns hold both L1s at 128 KiB.

| Workload | Instruction misses, 64 KiB | Instruction misses, 128 KiB | L2 misses, 4 MiB | 2 MiB | 1 MiB |
|---|---:|---:|---:|---:|---:|
| Linux boot | 2.90 | 1.67 | 11.77 | 11.91 | 12.54 |
| GCC | 6.37 | 3.54 | 1.71 | 1.85 | 2.84 |
| Python | 1.61 | 0.58 | 1.29 | 1.37 | 1.71 |
| gzip | 0.12 | 0.06 | 0.50 | 0.50 | 0.51 |
| SSH | 3.52 | 2.16 | 2.68 | 2.79 | 3.13 |

GCC saves 2.83 instruction misses per thousand instructions. The larger L1 leaves almost the same number of 4 MiB L2 misses, so it mostly avoids waiting for L2 hits. Cutting L2 to 1 MiB adds 1.13 lower-level misses per thousand instructions on GCC. Each one pays the much longer external-memory penalty. gzip already has very few instruction misses.

Counting only the [final quarter](tail-misses.tsv) after a longer warm-up still gives GCC 1.52, 1.72 and 2.97 L2 misses per thousand with 4, 2 and 1 MiB respectively. For Python those rates are 1.35, 1.56 and 2.23. These are separate miss counts, with no conversion to cycles.

### How much confidence to put in it

Only the released 64/128 KiB image with L2 enabled and bypassed has a [direct F2 comparison](../f2-250mhz-f79d7c66/workload-comparison.tsv) here. Enabling 4 MiB saved [9.2%, 36.3%, 18.9%, 12.5% and 20.3%](board.tsv) of modeled cycles for boot, GCC, Python, gzip and SSH. Measured median elapsed times fell 10.6%, 40.1%, 26.9%, 22.1% and 23.4%. The model gets the direction right and understates this effect for each program. This comparison cannot calibrate the difference between two nonzero L2 sizes. Boot uses time to login on hardware. Treat small differences as reasons to test a layout on the FPGA.

## What changes in hardware

The [released F2](../f2-250mhz-f79d7c66/README.md) uses 16 RAMB36E2s for the instruction data array, 32 for L1 data and 128 UltraRAMs for L2 data. The [instruction cache](../../../rtl/core/slop_icache.sv) uses physical indexing and tags. Going from 128 to 256 sets at eight ways and 64 bytes per line doubles each instruction way from 1,024 to 2,048 64-bit words.

[Isolated array synthesis](arrays.txt) with Yosys for UltraScale+ gives two versus four RAMB36E2s per instruction way when limited to block RAM. That suggests **16 additional RAMB36E2s** in total, excluding tags and control. With UltraRAM available the larger way mapped to a URAM288. Constrain L1 to block RAM in any trial and verify the actual primitives after Vivado synthesis.

The 512-bit L2 arrays inferred 29, 57 and 114 URAM288s for 1, 2 and 4 MiB in isolation. Vivado used 128 on the released 4 MiB design. Treat the isolated results as relative scaling. Shrinking L2 mainly frees a different kind of RAM from what L1 needs. Smaller L2 tag arrays may also save block RAM. Neither the isolated counts nor the model establish full-shell timing. The released [250 MHz timing report](../f2-250mhz-f79d7c66/timing.md) shows **0 ps worst setup slack**. Its floorplan groups the fetch logic and instruction cache.

## Method and limits

- Base revision `ca637917`. Replayed the [same hashed inputs](../l1-model-557/inputs.sha256) for every configuration. Nine disjoint windows per workload warm for about 3.33 million instructions each and then measure 10,000,001 each. Each configuration covers 450,000,045 measured instructions. These are different execution phases. Window variation cannot be read as measurement noise.
- The [F2 preset](../../../tools/core-model/config.cpp) models a two-lane out-of-order scalar CPU with translation enabled, eight-way caches, 64-byte lines and a three-cycle load. Override with `dcache=128 lat=84 l2lat=11 utlb2m=32` per the [earlier board calibration](../l1-model-557/calibration.md). This holds fetch latency and pipeline depth fixed. The calibration was performed on the previous 32 KiB L1D image.
- The [L2 RTL](../../../rtl/fpga/slop_l2cache.sv) gives an uncontended hit its first beat after seven cycles at 1 MiB and eight cycles at 2 or 4 MiB. The effective model cost includes more of the path. Grant the same one-cycle difference by using 10 instead of 11 cycles at 1 MiB. Also test 11 at every size. The [RAM wrapper](../../../rtl/fpga/slop_l2_ram.sv) omits input registers at its lowest latency, so even the smaller configuration needs timing verification.
- [Stock replay](stock.tsv) uses the existing global round-robin victim selection once an L2 set fills. Both 4 MiB layouts reproduce all 90 corresponding [published rows](../l1-model-557/windows.tsv) exactly. [Tree replay](tree.tsv) changes only L2 replacement to first invalid, then eight-way tree pseudo-LRU as in the FPGA. The study-only [patch](tree.patch) is applied to a local build copy. A deterministic 200,000-access check compares hits, tags and replacement state against the independent implementation in `misses.cpp`.
- Sum cycles across each program's nine windows, divide by that program's baseline, then take the geometric mean of the five ratios. For ratio `r`, cycle change is `100 × (r − 1)`, throughput change is `100 × (1/r − 1)` and the frequency that would match the old throughput is `250 × r` MHz. The [summary](summary.tsv) also compares every row against its own instruction size at 4 MiB. Each comparison uses the same replacement policy on both sides.
- The timed replay uses tagged virtual addresses and simplified memory timing. It lacks wrong-path cache traffic and complete RTL scheduling, contention and writeback behavior. [Independent counts](mapped.tsv) use recorded physical mappings where available, modeled page-walk reads, retirement order and tree pseudo-LRU. The 66 measured instruction accesses without explicit mappings used tagged virtual addresses. All measured data accesses had mappings. The [longer warm-up check](tail.tsv) counts only the final 3,333,333 instructions per window. Its phases overlap the primary sample. None of these short windows measures steady-state behavior across a whole application.
- The [older long traces](https://github.com/bubblebabyboi/slopcore/blob/ca637917fbe0a7c2813b0b89e98c7bed86e89558/docs/CORE_MODEL.md#L559-L567) used a different 32/32 KiB L1 pair. They show a larger gap between 2 and 4 MiB. Only their aggregate counters were available here, so these results exclude them. A long replay on the new geometry would be valuable before cutting capacity.

## Reproduce

Run from the repository root. The first command checks saved results without any trace archive. The remaining commands rebuild the study binaries, replay the 45 traces from the local archive, or synthesize the RAM arrays with Yosys including Slang support. The study does not edit the production model or RTL.

```bash
study=docs/evidence/cache-balance-557
bash "$study/verify.sh"
bash "$study/replay.sh" --build-only
bash "$study/replay.sh" /path/to/45-traces
bash "$study/infer.sh" build/cache-balance-arrays
```

The two timed sweeps ran concurrently on the local machine. The stock replay took 9 min 28 s and the tree replay took 8 min 33 s, each using two workers. The second started 101 seconds after the first. The reproduction script runs serially to keep memory usage low.
