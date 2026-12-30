# Debian applications on the 250 MHz F2

On 2026-12-30 UTC the [public release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-30) ran all four workloads three times on a physical F2. Image `agfi-0137d4febc74b170c`, two lanes, Sv39 enabled, no vector unit or L2 data cache. All 12 commands produced checked, repeatable output. Each group of nine hardware counters ran for its entire enabled time. We kept the first pass in the results.

## Measurements

| Workload | Run 1 | Run 2 | Run 3 | Median | Spread | Median IPC | Wrong direction |
|---|---:|---:|---:|---:|---:|---:|---:|
| Compile C with GCC | 11.719 s | 11.627 s | 11.598 s | 11.627 s | 1.03% | 0.504 | 4.19% |
| Python text and JSON | 4.105 s | 3.998 s | 4.029 s | 4.029 s | 2.66% | 0.627 | 2.03% |
| gzip and round trip | 10.720 s | 10.783 s | 10.761 s | 10.761 s | 0.58% | 0.328 | 5.42% |
| SSH login on loopback | 1.717 s | 1.655 s | 1.678 s | 1.678 s | 3.66% | 0.886 | 1.69% |

Spread is the full range divided by the median, computed before rounding. IPC and the fraction of conditional branches with the wrong direction are medians of the three per-run ratios. The intervals include kernel work, process launch and exit, and other activity on the single hart. The input text has 4,000,000 bytes. The SSH server only listened on loopback.

| Median counts | GCC | Python | gzip | SSH |
|---|---:|---:|---:|---:|
| Cycles | 2,906,918,949 | 1,007,375,691 | 2,690,426,779 | 419,657,958 |
| Instructions | 1,465,441,041 | 632,481,496 | 883,151,633 | 368,182,180 |
| Conditional branches | 214,398,131 | 84,476,763 | 139,366,630 | 41,462,340 |
| Wrong direction | 8,979,205 | 1,716,021 | 7,548,762 | 703,730 |
| Jump target misses | 2,292,395 | 1,071,866 | 67,343 | 152,391 |
| Instruction cache misses | 8,242,008 | 1,209,229 | 155,803 | 778,005 |
| Data cache misses | 13,881,828 | 5,054,410 | 22,204,613 | 1,432,883 |
| Instruction translation waits | 73,381,294 | 33,007,999 | 13,666,254 | 7,513,779 |
| Data translation waits | 4,511,513 | 2,781,653 | 188,225 | 479,960 |

Events 21 and 22 count translation waits, which can resolve in a cache. Event 4 includes targets that arrive late. See [CSR events](../../CSRS.md#mhpmevent). GCC had the most direction misses by count. gzip had the highest fraction of wrong directions and the most data cache misses. These are workload measurements. A change to the predictor or memory system needs a paired hardware comparison.

**The 2% repeatability goal in #172 remains open.** Two wall-time spreads exceeded it. Several counters varied more, including data translation waits on Python (24.44%). Reporting only the warm runs would hide that variation. A follow-up should measure cold and warmed samples separately and repeat across boots.

## Boots, clock and source checks

The same F2 load started three fresh copies of the prepared disk. Times below come from the [host console summaries](boots.txt) and include no host image transfer in the last column. Each boot reached the Debian 13 prompt, accepted a login and powered off. The third ran the workloads after login. Boot counters are still unmeasured.

| Boot | CPU released | Login prompt | CPU release to prompt |
|---|---:|---:|---:|
| 1 | 29.9 s | 76.3 s | 46.4 s |
| 2 | 19.8 s | 66.4 s | 46.6 s |
| 3 | 19.8 s | 66.2 s | 46.4 s |

The [physical clock](clocks.txt) measured 250,000,182.1 Hz over 120 s before the boots. We supplied 250,000,182 Hz for conversion to wall cycles. The third boot measured 250,000,142.9 Hz over 258.2 s with an error bound below 7.386 ppm. The guest block timer and the Linux perf cycles are separate measurements.

We checked the boot assets and uncompressed disk against the release hashes. The [14 workload inputs](inputs.sha256) were written to a disposable copy and verified by readback. The test harness also supplied a short wrapper to set the calibrated frequency, launch the benchmark and signal its exit status to the host. The [runner instructions](../../../tools/core-model/f2/README.md) explain how to repeat the workload. The [guest records](measurements.txt) contain only measurement and validation lines. Reproduce the [full summary](summary.tsv) from the repository root.

```sh
d=docs/evidence/f2-250mhz-workloads-2026-12-30
LC_ALL=C awk -f tools/core-model/f2/summarize.awk < "$d/measurements.txt" | cmp - "$d/summary.tsv"
```
