# 250 MHz F2 with a 4 MiB L2

The same physical F2 ran [db4b6aa0](https://github.com/bubblebabyboi/slopcore/commit/db4b6aa0fe2e31bd49c81df834082e13b04bb919) in both cache modes. The two-lane scalar core has Sv39, a 64 KiB instruction cache and a 32 KiB data cache. With the same image loaded, the host selects the 4 MiB L2 with `--l2`.

## CoreMark

With L2 enabled, the performance run scored **6.268671 CoreMark/MHz** (+0.009% versus bypass). This difference is small. Both runs used the same GCC 16.2.0 binaries compiled with `-O3` and profile-guided optimization. The benchmark ran bare metal with translation inactive. Both seed sets passed in each mode.

| L2 | Cycles | Instructions | Measured Hz | CoreMark/MHz | CoreMark/s |
|---|---:|---:|---:|---:|---:|
| Bypassed | 3988435835 | 5669620712 | 249999927.1 | 6.268121 | 1567.029892 |
| Enabled | 3988085930 | 5669620712 | 249999923.3 | 6.268671 | 1567.167356 |

For each performance run, divide 25,000 iterations by the cycle count and multiply by one million for CoreMark/MHz or by measured Hz for CoreMark/s. [Bypassed](coremark-off.txt) · [Enabled](coremark-on.txt)

## Debian workloads

Six boots used the same starting Debian 13 disk, in order off, on, on, off, off, on. Each cell gives the median seconds across three boots for that mode and pass. Linux login starts when the host releases the SoC. Each program ran three times per boot. Negative time changes and positive throughput changes indicate faster execution. The [raw summary](application-times.tsv) includes ranges and spread.

| Workload | Pass | Bypassed (s) | Enabled (s) | Time change | Throughput change |
|---|---|---:|---:|---:|---:|
| Linux login | boot | 46.5 | 34.9 | -24.95% | +33.24% |
| GCC | 1 | 11.793598 | 6.091369 | -48.35% | +93.61% |
| GCC | 2 | 11.627478 | 6.036388 | -48.09% | +92.62% |
| GCC | 3 | 11.608071 | 6.121445 | -47.27% | +89.63% |
| Python | 1 | 4.175187 | 2.661412 | -36.26% | +56.88% |
| Python | 2 | 3.971272 | 2.547818 | -35.84% | +55.87% |
| Python | 3 | 3.966297 | 2.573521 | -35.12% | +54.12% |
| gzip | 1 | 10.749746 | 4.090532 | -61.95% | +162.80% |
| gzip | 2 | 10.755566 | 4.144902 | -61.46% | +159.49% |
| gzip | 3 | 10.781612 | 4.081279 | -62.15% | +164.17% |
| SSH | 1 | 1.714033 | 1.265692 | -26.16% | +35.42% |
| SSH | 2 | 1.652635 | 1.230302 | -25.55% | +34.33% |
| SSH | 3 | 1.646794 | 1.212686 | -26.36% | +35.80% |

### What each program does

- **GCC** compiles and links the C guest checker with `-O2`.
- **Python** indexes words from 12,000 lines of text, sorts them and round-trips a JSON document.
- **gzip** compresses 4,000,000 bytes, decompresses them and compares the output with the input.
- **SSH** starts a fresh login to the guest over loopback, runs `id -un` and checks the response. Connection setup is part of this measurement.

The [guest workloads](../../../tools/core-model/guest.sh), [measurement harness](../../../tools/core-model/f2/bench.sh) and benchmark inputs match across modes. The [72 samples](samples.tsv) retain the first pass on every boot. The main README reports the median of all nine elapsed times per program and mode and three time-to-login measurements per mode. A median of nine may differ from the median of the three pass medians above. The [per-boot log](boots.tsv) includes clock readings and whole-boot L2 activity. The host only records L2 counters in enabled mode.

[Bypassed counters](counters-off.tsv) and [enabled counters](counters-on.tsv) include the range and median across three boots for each pass. Spread is the full range divided by the median. The counters include kernel and other activity on this hart. Translation waits can resolve in a translation cache. Use the [counter definitions](../../CSRS.md#mhpmevent) when interpreting them. SSH had the largest spread with L2 enabled, up to 4.43%. GCC and gzip stayed below 1.6% in every pass with either setting.

## Hardware checks

On 2026-12-31 UTC, slot 0 of an AWS F2 loaded the [250 MHz image](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-l2-2026-12-31) in us-east-1. The 120-second clock calibration measured **249,999,429.5 Hz**. Linux uses a 250,000,000 Hz device-tree timebase. Readback reported 4,096 KiB of L2. The enabled runs required nonzero hits, misses and write-backs. The reset marker stayed intact. The L2 recorded 327,783,082 hits, 155,109,297 misses and 137,720,585 line write-backs on the disk-save boot.

Debian 13 on Linux 6.12.114 passed 23 guest checks with L2 enabled. The guest wrote a marker file, powered off and flushed the L2. The host saved the 8 GiB filesystem, verified it offline and booted the saved disk. The guest read back the same marker. The workload boots used separate identical starting disks.

The released [source](https://github.com/bubblebabyboi/slopcore/tree/dd64013da876a1be16c3675ed96b2fa813267c79) and [routed revision](https://github.com/bubblebabyboi/slopcore/tree/db4b6aa0fe2e31bd49c81df834082e13b04bb919) have the same Git tree. The [timing report](timing.md) includes the two remaining reset warnings and their review.

## Run it again

Use a dedicated F2 with the AWS FPGA runtime. The loadable Amazon FPGA Image has global ID `agfi-0fc649bfee983c436` and regional ID `afi-021011af5be5f3594` in us-east-1. The [release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-l2-2026-12-31) includes the exact Developer CL submission archive, boot firmware, Debian disk, Linux kernel, host source, [CoreMark kit](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-l2-2026-12-31/coremark-250-o3-pgo.tar.gz) and [SHA-256 checksums](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-l2-2026-12-31/SHA256SUMS). The Developer CL archive holds the routed checkpoint submitted to AWS. Load the managed image using its global ID.

[Boot instructions](../../../README.md#boot-debian-on-your-own-f2) pair the tag with the image. Pass `-- --l2` to `slop-linux` or `--l2` directly to `slop_host`. Omit the switch for the control. To reproduce CoreMark, verify and unpack the kit, then follow its README. Each performance and validation run exceeded ten seconds and passed readback, CRC and trap checks.
