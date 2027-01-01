# 250 MHz AWS F2 with a 128 KiB data cache

We compared the [previous 32 KiB data cache image](../f2-250mhz-db4b6aa0/README.md) and the new 128 KiB image on the physical F2. Both have 64 KiB of instruction cache and an optional 4 MiB L2. Both run the two-lane scalar CPU at 250 MHz with Sv39 available. Branch prediction, instruction fetch, memory controls and placement can affect timing. The comparison covers the two complete builds.

## CoreMark

| L2 | Cycles | Retired instructions | Measured Hz | CoreMark/MHz | CoreMark/s |
|---|---:|---:|---:|---:|---:|
| off | 3988039007 | 5669620712 | 249999816.1 | 6.268745 | 1567.185123 |
| on | 3988213390 | 5669620712 | 249999748.2 | 6.268471 | 1567.116173 |

The enabled score moved from 6.268671 to **6.268471 CoreMark/MHz**, a change of −0.0032%. Each image has one performance run per mode. This difference is too small to support a speedup or slowdown claim.

GCC 16.2.0 compiled the same binaries with `-O3` and profile-guided optimization. Both validation and performance seeds passed in each mode. Each run used 25,000 iterations on one bare-metal scalar core with translation inactive. Divide iterations by measured cycles and multiply by one million for CoreMark/MHz or by that run’s measured Hz for CoreMark/s. [L2 off](coremark-off.txt) · [L2 on](coremark-on.txt) · [Both scores](coremark.tsv) · [Compared to the previous image](coremark-comparison.tsv)

## Debian workloads

| Workload | Previous 32 KiB, L2 on | 128 KiB, L2 on | Time change | 128 KiB, L2 off |
|---|---:|---:|---:|---:|
| Debian login | 34.9 s | 32.9 s | -5.73% | 36.8 s |
| GCC | 6.086 s | 5.779 s | -5.05% | 9.641 s |
| Python | 2.589 s | 2.499 s | -3.44% | 3.418 s |
| gzip | 4.091 s | 2.957 s | -27.71% | 3.796 s |
| SSH | 1.261 s | 1.191 s | -5.54% | 1.554 s |

With L2 enabled, gzip showed the largest change. Its median time fell from 4.091 to 2.957 seconds (27.7% less time), while L1 data misses per thousand retired instructions fell from 25.02 to 3.30. Python and SSH had lower medians, though their observed ranges overlapped across the two builds.

The time change compares the two images with L2 enabled. A negative number means a shorter run. We used three boots per mode in order off, on, on, off, off, on. Each started from the same disk. Login spans CPU release to the login prompt. Program medians include the first pass of three on each boot, nine runs per mode. The [comparison](workload-comparison.tsv) includes ranges, overlap, retired instructions per cycle and misses per thousand instructions. Small changes can fall within trial variation.

### L2 on and off on the 128 KiB image

| Workload | Pass | Bypassed (s) | Enabled (s) | Time change | Throughput change |
|---|---|---:|---:|---:|---:|
| Linux login | boot | 36.800000 | 32.900000 | -10.60% | +11.85% |
| GCC | 1 | 9.640867 | 5.786453 | -39.98% | +66.61% |
| GCC | 2 | 9.650848 | 5.735636 | -40.57% | +68.26% |
| GCC | 3 | 9.619102 | 5.799829 | -39.70% | +65.85% |
| Python | 1 | 3.564898 | 2.566230 | -28.01% | +38.92% |
| Python | 2 | 3.401556 | 2.492985 | -26.71% | +36.45% |
| Python | 3 | 3.404884 | 2.473446 | -27.36% | +37.66% |
| gzip | 1 | 3.635631 | 2.957127 | -18.66% | +22.95% |
| gzip | 2 | 3.972809 | 2.963372 | -25.41% | +34.06% |
| gzip | 3 | 3.883602 | 2.952809 | -23.97% | +31.52% |
| SSH | 1 | 1.591920 | 1.235565 | -22.39% | +28.84% |
| SSH | 2 | 1.535736 | 1.181883 | -23.04% | +29.94% |
| SSH | 3 | 1.533370 | 1.179433 | -23.08% | +30.01% |

Each row is the median for one pass across the three corresponding boots. [Pass ranges](application-times.tsv) · [All 72 samples](samples.tsv) · [Six boots](boots.tsv) · [L2 bypassed counters](counters-off.tsv) · [L2 enabled counters](counters-on.tsv)

- GCC compiles and links the guest checker with `-O2`.
- Python indexes words in 12,000 lines, sorts them and round-trips JSON.
- gzip compresses and decompresses four million bytes and checks the result.
- SSH opens a loopback login, runs `id -un` and verifies the response.

The [guest](../../../tools/core-model/guest.sh) and [harness](../../../tools/core-model/f2/bench.sh) are the same across modes. Counters include kernel activity. The [paired comparison](comparison.md) flags changes under 1% and overlapping observations.

## Hardware checks

The host loaded `agfi-0baa841917b700cf5` in F2 slot 0 and read the same ID back. A 120-second calibration measured 249,999,781.4 Hz. The [timing report](timing.md) shows zero setup, hold or pulse width violations and no demonstrated headroom. The two reset crossing findings remain as in the prior release.

Debian 13 running Linux 6.12.114 passed 23 guest checks. The guest wrote a marker, powered off and flushed L2. The host saved the 8 GiB filesystem and checked it before a fresh reload. The guest read the marker back. Separate Sv39 alias and memory range tests ran after the benchmarks in both modes. The range test checks selected boundaries.

The [routed source](https://github.com/bubblebabyboi/slopcore/tree/f79d7c6629b566ab6571833fe3d335692de27ca0) and [merged revision](https://github.com/bubblebabyboi/slopcore/tree/9137ae7ce8b8faa9ad2c768de70c78f239351edb) have identical RTL and FPGA files. The hardware uses 16 RAMB36E2 blocks for instructions, 32 for L1 data and 128 UltraRAM blocks for L2 data. [PR #563](https://github.com/bubblebabyboi/slopcore/pull/563) and [PR #566](https://github.com/bubblebabyboi/slopcore/pull/566) describe the implementation.

## Regression checks

[PR #563](https://github.com/bubblebabyboi/slopcore/pull/563) passed 35 AWS CodeBuild jobs on [the proposed merge](https://github.com/bubblebabyboi/slopcore/commit/e3e3229f2c06fd20a3d6d77b85a3e25be434529e). The merged commit has the same Git tree. The [CI summary](ci.tsv) records 980 directed cases per mode with vectors off and 1,027 with vectors on, including the cache index test. Formal verification passed 483 steps across 27 units. The Linux simulation counts are separate from the physical boot times.

## Run it again

Pair the global image ID `agfi-0baa841917b700cf5` in us-east-1 (regional ID `afi-0ae3e9abf6c5a83fd`) with [this release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-d128-2027-01-01). The [boot commands](../../../README.md#boot-debian-on-your-own-f2) select a fresh disk and enable L2. Omit `-- --l2` for the control. The [CoreMark kit](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-d128-2027-01-01/coremark-250-o3-pgo.tar.gz) includes the binaries. Check the [file digests](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-d128-2027-01-01/SHA256SUMS) before use.
