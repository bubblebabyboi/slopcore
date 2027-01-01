# Would Slopcore benefit from an 8 MiB L2?

**8 MiB helps sustained workloads with substantial reuse. Keep 4 MiB as the released default pending a hardware comparison.** The five long samples predict **3.48% higher** throughput for 8 MiB with the current L1s. The short samples predict a 0.50% loss. The strongest reason to keep at least 4 MiB is that dropping to 2 MiB **lost 4.49%** in the long physical-address run.

This is an extension of the [L1 and L2 study for #557](../README.md) at revision `4d6fe8b0`. The numbers below are CPU model estimates at a fixed clock. Only the 64/128 KiB design with a 4 MiB L2 has [measurements on the released 250 MHz F2](../../f2-250mhz-f79d7c66/README.md).

## Throughput relative to today's 64/128 KiB L1s and 4 MiB L2

Every column uses its own run of today's layout as the baseline. A positive percentage means faster. The short and long virtual-address runs use the same replay model. The long physical-address run changes how cache lines are identified, so it gives the closest comparison to the physically indexed caches in the FPGA.

| L1 I/D (KiB) | L2 (MiB) | Short, virtual | Long, virtual | Long, physical |
|---|---:|---:|---:|---:|
| 64/128 | 2 | −0.67% | −3.41% | −4.49% |
| 64/128 | 4 | 0.00% | 0.00% | 0.00% |
| 64/128 | 8 | −0.50% | +3.07% | +3.48% |
| 128/128 | 2 | +1.24% | −1.53% | −2.46% |
| 128/128 | 4 | +1.91% | +1.98% | +2.19% |
| 128/128 | 8 | +1.49% | +5.31% | +5.96% |

## Changing only L2

Each row below compares to **4 MiB at the same L1 sizes**, using long traces and physical cache addresses. The 8 MiB results include one extra cycle of lookup time.

| L1 I/D (KiB) | L2 (MiB) | Boot | GCC | Python | gzip | SSH | Geometric mean |
|---|---:|---:|---:|---:|---:|---:|---:|
| 64/128 | 2 | −6.26% | −4.60% | −4.18% | −0.34% | −6.95% | −4.49% |
| 64/128 | 8 | +1.33% | +0.97% | +6.16% | −0.60% | +9.92% | +3.48% |
| 128/128 | 2 | −6.16% | −4.75% | −4.21% | −0.31% | −7.18% | −4.55% |
| 128/128 | 8 | +1.38% | +1.21% | +6.33% | −0.58% | +10.51% | +3.69% |

An independent address replay counts the following L2 misses per thousand instructions with 64/128 KiB L1. Python and SSH eliminate many demand misses. gzip already makes very few L2 misses, so the extra cycle costs more than it saves.

| Workload | 2 MiB | 4 MiB | 8 MiB |
|---|---:|---:|---:|
| Linux boot | 2.223 | 1.386 | 1.129 |
| GCC | 1.070 | 0.460 | 0.229 |
| Python | 1.771 | 1.258 | 0.518 |
| gzip | 0.243 | 0.205 | 0.200 |
| SSH | 4.073 | 2.938 | 1.465 |

Across all 30 long cases the physical timing run and the independent replay differed by at most 0.0069 L2 misses per thousand instructions. Agreement checks the cache behavior on these traces. The CPU timing assumptions still need hardware validation.

## Design decision

Test 8 MiB with the existing L1 caches first if the target is throughput on sustained Linux workloads. Keep the same clock, pipeline depth and MMU settings. For a compiler-heavy workload, doubling L1I at 4 MiB gained 3.78% on the long GCC trace, compared with 0.97% from doubling L2 alone. With 128/128 KiB L1, the 8 MiB change adds 3.69% over 4 MiB. At the same clock, the two upgrades together gain 5.96% on the long samples.

A hardware trial should compare complete applications and verify placement and timing. The [current route](../../f2-250mhz-f79d7c66/timing.md) has zero worst setup slack. Shrinking to 2 MiB remains an option when resource constraints justify the predicted workload cost.

## Why the sample length matters

The [original 45 windows](../../l1-model-557/inputs.sha256) span nine phases of each program. The model starts each phase cold, warms for about 3.33 million instructions and measures 10,000,001 instructions. That is 450,000,045 measured instructions per configuration. The [independent replay](short-mapped.tsv) with 64/128 KiB L1 found 1,615,961 misses at 4 MiB and 1,611,686 at 8 MiB. Only 4,275 misses disappeared (0.26%). In these windows most of the remaining misses at 4 MiB are first touches. More capacity cannot eliminate those.

For the [new long inputs](long.sha256) I recorded a continuous 300-million-instruction section centered in each of the five programs. The initial 75 million instructions warm the model. That leaves 225 million measured per program and **1.125 billion measured instructions per configuration**. Each program runs in its own trace. These windows sample sustained reuse, but represent only one phase per program. Both sets come from the same workloads, with overlapping time intervals. The results are reported separately. Combining them would double-count some instructions and obscure the warm-up effect.

The [RTL](../../../../rtl/fpga/slop_l2cache.sv) uses three data-array cycles at 2 and 4 MiB, four at 8 MiB. An uncontended read returns its first beat after eight and nine cycles respectively. Starting with the [existing calibration](../../l1-model-557/calibration.md), the timed replay uses effective L2 costs of 11 and 12 cycles, plus 84 cycles on a miss. The short study also runs 8 MiB at 11 cycles to isolate capacity. At 64/128 KiB, removing the extra cycle changes the short-window throughput effect from −0.50% to +0.13%. At 128/128 KiB it goes from −0.41% to +0.13%.

## How to read the data

- The [short](short-summary.tsv), [long](long-summary.tsv) and [long with physical addresses](physical-summary.tsv) summaries use higher-is-better throughput. For each program, divide total reference cycles by total candidate cycles, then subtract one and multiply by 100. The overall result uses the geometric mean of the five ratios. Program columns and `vs_same_i_4m_pct` compare to 4 MiB with the same L1 sizes. The `vs_64_4m_pct` column always compares to 64/128 KiB and 4 MiB. Win, tie and loss counts compare individual windows with the same L1 sizes.
- [Short 8 MiB](tree8.tsv), [prior short 2/4 MiB](../tree.tsv) and [long](long.tsv) cycle totals all use the two-lane F2 preset with translation, three-cycle loads, 128 KiB L1D, eight-way 64-byte-line caches and [tree pseudo-LRU](../tree.patch) in L2. The default model uses tagged virtual cache addresses. The [physical-address timing pass](physical.tsv) feeds the model cache lines resolved from the recorded mapping at each instruction, including the second parcel of an instruction that crosses a line. Translation timing and store forwarding still use virtual addresses. Both passes approximate traffic, writebacks and contention, and omit wrong-path cache effects.
- [Short](short-misses.tsv), [long virtual](long-misses.tsv) and [long physical](physical-misses.tsv) tables give misses per thousand instructions for timed demand misses alongside an independent [address replay](long-mapped.tsv). The address replay uses physical mappings where available, retirement order and modeled page-walk reads. It uses tagged virtual addresses for missing mappings. These are diagnostics. Both long physical passes encountered 12 measured instruction accesses without explicit mappings and zero such data accesses. Missing mappings can include identity mappings. The timing calculations do not substitute one replay's misses into the other.
- [Streaming](stream.cpp) keeps the timing loop, predictor, TLB, cache contents, store history and outstanding transactions live as input advances. The producer decodes and links instructions once. Six model configurations read bounded blocks of the same stream. With the original address mode, the test compares all eight numerical columns with the ordinary whole-trace implementation on all 45 short windows at both L1 sizes and all three capacities. All 270 rows agreed exactly before the optional address mapping was added. After adding it, the original mode reproduced the six configurations on GCC window 1 again. The model sources and RTL in the main source tree are unchanged.
- Isolated synthesis of the [L2 data array](../../../../rtl/fpga/slop_l2_ram.sv) for UltraScale+ used 114 URAM288 blocks at 4 MiB and 228 at 8 MiB under the [same Yosys version and settings](../arrays.txt). The [released Vivado build](../../f2-250mhz-f79d7c66/README.md) used 128 at 4 MiB. A doubled footprint is a planning estimate. Resource usage, timing at 250 MHz, performance on the real F2 and CoreMark for 8 MiB are unverified.

## Reproduce

Run from the repository root. The first command verifies the saved results. Rebuilding the study binaries needs a C++17 compiler. Full replay also requires the original trace archives. The binaries and modified model sources are written under `build/`.

```bash
study=docs/evidence/cache-balance-557/large
bash "$study/verify.sh"
bash "$study/replay.sh" --build-only
bash "$study/replay.sh" /path/to/short-traces /path/to/long-traces
```

The [recorder](../../../../tools/core-model/record_qemu.sh) ran on Debian 13 arm64 with QEMU 10.0.13 and the pinned guest inputs. The Debian snapshot URL used HTTPS. To collect the longer windows on a Linux machine with the recorder's dependencies, choose a fresh output directory and run the following.

```bash
COUNT=300000000 WINDOWS=1 REAL=build/core-model/long8 bash tools/core-model/record_qemu.sh
(cd build/core-model/long8 && shasum -a 256 -c ../../../docs/evidence/cache-balance-557/large/long.sha256)
```

The standalone RAM check used the following command. Its 4 MiB counterpart uses depth 65536 and latency 3.

```bash
yosys -Q -p 'read_verilog -sv rtl/fpga/slop_l2_ram.sv; chparam -set WIDTH 512 -set LANES 64 -set LAT 4 -set DEPTH 131072 slop_l2_ram; synth_xilinx -family xcup -uram -top slop_l2_ram -noiopad -noclkbuf'
```

The short 8 MiB sweep took 2 min 42 s, and the long trace capture took 10 min 28 s including guest preparation. The long virtual timing job ran for 12 min 59 s including its wait for the first trace. The physical timing pass took 10 min 9 s. These jobs overlapped on the same Mac.
