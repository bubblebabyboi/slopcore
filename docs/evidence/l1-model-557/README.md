# Where to put the next 64 KiB of L1

**Test 64 KiB of instructions and 128 KiB of data first if a larger cache can preserve the load latency.** This split took 11.87% fewer modeled cycles than the released 64/32 layout across the five programs. Increasing both caches to 128/128 gave the largest overall reduction, 13.53%, at the cost of a further 64 KiB on the side that already limits routed timing. These are projections for the two-lane CPU with 4 MiB of L2 enabled. The released FPGA is unchanged.

The preference depends on the workload. At the same 192 KiB total, more data capacity cut gzip cycles by 17.51% relative to more instruction capacity. GCC used 1.91% more cycles. The other three programs differed by less than 1%. With equal weight per program the data-heavy split saved 3.30% overall. **Leave out gzip and it costs 0.62%.** The data-heavy design won only 22 of 45 windows. It makes sense to prototype for compression, while a compiler-heavy system could make a different choice.

## Modeled cycles saved against 64/32

Sizes are instruction/data in KiB. All rows use eight ways, three cycles from load to use and the [board-derived latency settings](calibration.md). Each program has nine windows of 10,000,001 measured instructions. Positive numbers mean fewer cycles. The last row takes the geometric mean of the five candidate-to-reference cycle ratios, then subtracts it from one.

| Program | 64/64 | 64/128 | 128/32 | 128/64 | 128/128 |
|---|---:|---:|---:|---:|---:|
| boot | +8.05% | +9.35% | +0.85% | +8.94% | +10.26% |
| gcc | +2.94% | +5.23% | +3.88% | +7.00% | +9.37% |
| python | +2.64% | +3.93% | +1.31% | +4.16% | +5.58% |
| gzip | +19.02% | +33.25% | +0.05% | +19.08% | +33.31% |
| ssh | +2.15% | +3.49% | +1.97% | +4.23% | +5.63% |
| Geometric mean | +7.19% | +11.87% | +1.62% | +8.86% | +13.53% |

## Same 192 KiB total

The reference here is 128/64. Each column reports the result of moving 64 KiB from instruction to data storage. The median, worst and best apply to individual windows. The total uses summed cycles, so long stalls can have more influence than the median suggests.

| 64/128 vs 128/64 | Total cycles saved | Median | Worst | Best | Wins | Ties |
|---|---:|---:|---:|---:|---:|---:|
| boot | +0.45% | +0.00% | -3.00% | +3.20% | 5/9 | 0 |
| gcc | -1.91% | -0.71% | -11.14% | +3.72% | 4/9 | 0 |
| python | -0.24% | -0.59% | -1.38% | +1.85% | 3/9 | 0 |
| gzip | +17.51% | +19.35% | +2.94% | +22.11% | 9/9 | 0 |
| ssh | -0.77% | -0.62% | -2.43% | +1.14% | 1/9 | 0 |

In the timed replay, gzip data misses per thousand instructions fell from 24.84 to 12.07 to 2.19 as the data cache grew from 32 to 64 to 128 KiB. L2 demand misses stayed near 0.525 per thousand. The larger L1 mostly avoids repeated trips to L2. The independent replay using recorded page mappings also shows the drop, from 24.82 to 12.19 to 2.54. GCC had more to gain from extra instruction capacity. Its mapped instruction misses fell from 6.37 to 3.54 per thousand with the larger instruction cache.

## What could erase the benefit

The sensitivity sweeps below hold the instruction cache at 64 KiB and use eight data ways unless stated. Every percentage compares against the original three-cycle 64/32 design within the same sweep.

| Candidate | Load-use cycles | 40-cycle memory | 120-cycle memory |
|---|---:|---:|---:|
| 64/64 | 3 | +7.04% | +5.99% |
| 64/64 | 4 | +4.40% | +3.67% |
| 64/128 | 3 | +11.30% | +9.93% |
| 64/128 | 4 | +8.62% | +7.56% |
| 64/128, 32 ways | 3 | +11.40% | +10.02% |
| 64/128, 32 ways | 4 | +8.73% | +7.66% |

A fourth load cycle leaves only 0.39–0.43% projected gain for Python with 64/128. The 32-way option improves the mean by about 0.1 percentage point over eight ways at the same latency. That small difference gives little reason to add comparators solely for hit rate. Preserving a page-sized index is a separate hardware consideration.

## How well the model matches the board

The table compares L2 enabled with bypass on the original cache sizes. These application measurements were not used to fit the latency parameters. The model gets the direction right in every case, but overstates SSH data misses (7.19 vs 3.67 per thousand instructions), reverses the order of boot and Python gains, and underestimates the Python benefit by 7.3 percentage points. Small differences between designs remain inconclusive. Compare full programs on F2 before adopting a change.

| Program | Elapsed time saved on F2 | Modeled cycles saved |
|---|---:|---:|
| boot | 24.95% | 28.76% |
| gcc | 47.66% | 42.77% |
| python | 35.26% | 27.96% |
| gzip | 61.97% | 58.09% |
| ssh | 23.77% | 27.73% |

## What was measured

The [released FPGA](../f2-250mhz-db4b6aa0/README.md) runs two scalar lanes, 64 KiB of instruction cache, 32 KiB of data cache, Sv39 and two levels of translation caching. Its [250 MHz route](../f2-250mhz-db4b6aa0/timing.md) used 109,374 customer LUTs, 116,039 flip-flops, 163 RAMB36s, 19 RAMB18s, 128 UltraRAMs and 24 DSPs. The worst setup margin was 0 ps and hold was +5 ps. The longest path ran from the instruction cache to the fetch buffer. No frequency or resource estimate for a larger L1 is implied here.

All proposed L1 layouts are **C++ model experiments**. The only hardware measurements used the released image. [Six physical trials](calibration.md) fit the dependent load latency. The model uses `lat=84 l2lat=11 utlb2m=32` in the primary comparison. These are effective timing parameters. The 40- and 120-cycle sweeps use the original v1 settings with eight-cycle L2 lookup and no large data translation table, so differences between the primary and sensitivity runs include more than one parameter. The 40 versus 120 comparison changes only external latency.

[Inputs](inputs.sha256) identify nine evenly spaced QEMU trace windows for each of boot, GCC, Python, gzip and SSH. They come from the existing real-program archive. Each replay starts cold, warms the first quarter of the trace and measures 10,000,001 instructions. There are 450,000,045 measured instructions per configuration. The same windows are used for both sides of every pair. Disjoint windows measure different phases of execution. The spread describes workload variation across sections, not repeated-run noise or a confidence interval.

- [Raw counters](windows.tsv) include integer cycle totals, L1 misses, L2 demand hits and misses, dirty L1 evictions and modeled page walks. A dirty L1 eviction counts once. It does not measure external DDR writes.
- [Program totals](summary.tsv) sum the nine windows before dividing. `cycles_saved_pct` is 100 × (1 − candidate cycles / reference cycles). Positive means fewer cycles. The reference is always L2 enabled, eight ways, with instruction/data sizes and load latency given by `ref_i_d` and `ref_load`. Even the bypass rows use that enabled denominator. The min, median, max, win and tie columns apply to individual paired windows.
- [Board comparison](hardware.tsv) uses bypass as the denominator for both the modeled cycle reduction and measured elapsed time reduction. Hardware times are the medians of the nine runs per mode, or three boots. IPC and miss rates divide summed on-board counts by summed cycles or instructions. Boot has no matching application counter interval.
- [Address comparison](addressing.tsv) uses a separate replay in retirement order. The timed model uses tagged virtual addresses. The independent counter uses recorded page mappings when available and also repeats with virtual indexing. It includes modeled page-table accesses and does not reproduce out-of-order issue, wrong-path traffic or FPGA routing. The 45 streams contained 88,461 mapping records. Of the measured non-machine accesses, 66 instructions and zero data accesses lacked explicit mappings. QEMU can omit identity mappings.

## Can a load select a bank before translation?

For an eight-way 128 KiB data cache, split the 256 sets into four groups of 64. Physical address bits 13 and 12 identify the group. A load starts its RAM read with just the page offset in the current design. If it reads only one group early, how often will it need a different group after translation?

[Replaying the mappings](banks.cpp) gives the following **wrong-bank fractions**. Lower is better. The first column of percentages takes the two bits directly from the effective virtual address. The others use independent last-bank tables. Each entry holds only the two physical bits from a previous load. With 512 entries indexed by a folded virtual page number, 556,213 of 93,303,967 selections disagreed with the recorded mapping. The worst individual window was Python 6 at 1.78%.

| Program | Mapped loads | Virtual bits | PC 512 | Base page 512 | Effective page 512 | Folded 128 | Folded 512 |
|---|---:|---:|---:|---:|---:|---:|---:|
| boot | 16906170 | 43.81% | 20.67% | 2.34% | 0.60% | 2.17% | 0.60% |
| gcc | 21456843 | 81.80% | 22.21% | 1.57% | 0.68% | 2.21% | 0.77% |
| python | 21069462 | 79.87% | 30.83% | 6.32% | 5.33% | 3.95% | 0.81% |
| gzip | 15766586 | 72.47% | 10.43% | 6.19% | 0.03% | 0.79% | 0.05% |
| ssh | 18104906 | 55.52% | 20.09% | 2.22% | 0.53% | 3.23% | 0.62% |
| All | 93303967 | 67.80% | 21.48% | 3.69% | 1.58% | 2.55% | 0.60% |

[Raw counts](banks.tsv) also cover 64 KiB, which needs only physical bit 12. Each column names the index, data capacity and entry count. Entries start at zero and update eight retired instructions after each mapped load, including warm-up. This delay is an assumption. The index uses the low seven or nine bits of the following values.

- PC uses the instruction address shifted right by one bit.
- Base page uses the register value before adding the signed load offset, shifted right by 12. The base may be available earlier than the effective address.
- Effective page uses the virtual load address shifted right by 12.
- Folded uses the effective page number XOR the same number shifted right by nine. At 512 entries this is address bits 20 through 12 XOR bits 29 through 21. Total hint storage is 1,024 bits.

The denominator counts non-machine scalar loads with mappings in the same measured intervals. No measured load lacked a mapping. The total weights loads equally. This replay does not distinguish store forwarding, cache misses, wrong-path execution or out-of-order scheduling. It measures address agreement only. Wrong guesses are not included in the cycle projections above.

**Design comparison for the next prototype**

- **Translated index.** Use the translated physical bank on every read. This avoids guesses but puts translation before the RAM read. The four-cycle experiment above tests the cost if that adds one cycle.
- **Predicted index.** Compare the hint with the physical bank, permission result and full tag before returning data. On disagreement, discard the read and force a retry at the translated bank. A prediction must never trigger a fill, store, forwarding decision or replacement in the wrong bank. Check remapping and invalidation between attempts. The lookup needs an effective page and a table read before RAM address setup. Routing must establish whether that fits in the address generation cycle.
- **Read all four groups.** Use the 12-bit page offset for all four RAM reads, then select by physical bank. This preserves the address generation path but adds four-way selection and activates four times the read width. A 32-way cache with 64 sets also avoids a wider virtual index but needs more tag comparisons and different way selection.

All three designs need four times the current 32 KiB of data storage. With the present 512 by 64-bit [RAM organization](../../../rtl/ooo/slop_ooo_dcache.sv), that is 32 such data arrays instead of eight, before tags and metadata. Start by comparing the translated design and the folded hint with the same physical layout. Retain the translated retry even when hint accuracy is high. A new synthesis and route are needed to compare actual resources and timing.

## Implementation constraints

Eight ways with 64-byte lines give 64 sets for 32 KiB, 128 for 64 KiB and 256 for 128 KiB. The last two sizes need one or two index bits outside a 4 KiB page. The recorded mappings test how much that changes predicted misses. They do not solve the hardware alias problem.

The [current data cache](../../../rtl/ooo/slop_ooo_dcache.sv) ties the way count to the words in a line and restricts one way to one page. Simply raising a parameter changes the organization or fails elaboration. A design would need to validate physical index bits after translation and replay wrong-bank hits, wait for the translation before indexing, or separate associativity from line width. Sixteen- and 32-way model rows hold the set count to 64. Their tag comparisons and data selection are not free. The four-cycle load sensitivity approximates a later consumer wake-up. It does not model the RTL changes needed to reach it. Instruction-side latency and clock frequency stay fixed.

Before any release, verify aliases, remapping, fences, dirty evictions, atomics, refills and disk persistence. Repeat the full AWS regression, 250 MHz route with the shell, F2 workloads and validated CoreMark with matching inputs. The model alone cannot establish a hardware win.

## Reproduction

From the repository root run the following commands. The first verifies the published counts, recomputes summaries and exercises malformed-input cases. The second needs the original 45 compressed trace files from the [real-program recorder](../../../tools/core-model/record_qemu.sh) matching the published input hashes. The large trace archive is not included. A fresh Linux recording may contain different instructions and requires a new comparison.

```bash
d=docs/evidence/l1-model-557
bash "$d/check.sh"
bash "$d/replay.sh" build/core-model/real build/l1-replay
```
