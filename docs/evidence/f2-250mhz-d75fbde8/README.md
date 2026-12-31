# 250 MHz on AWS F2 after #539

On December 31, 2026 UTC, a physical F2 in us-east-1 ran the second implementation of [d75fbde8](https://github.com/bubblebabyboi/slopcore/commit/d75fbde88df64f3dbc24f4701df27317ed479962). The [release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-31) includes the Linux images, firmware, disk, benchmark kit, routing scripts and the developer checkpoint submitted to AWS. Load the AWS-managed bitstream with global image ID `agfi-09bbc3030af35cb71`. Use the release tag and image ID together.

The [first implementation](timing.md) passed static timing and [failed register writes on F2](board.md). For this [second implementation](placement.md), Vivado placed the 42 destination registers for the host write address and data in SLR2. The host wrote `0x250000a5` to BAR0 offset `0x03c` and read it back. We checked the marker again throughout the run. The success of this route does not isolate a root cause.

## Clock

Both out-of-order lanes, Sv39, the page walker and both translation caches were present. The core used a fixed 250 MHz MMCM with L1 caches enabled, L2 off and vectors off. Vivado 2025.2 with HDK 2.3.5 and Small Shell `0x10212415` met the 4 ns constraint with 4 ps setup and 9 ps hold slack. The [timing report](placement.md) records two existing critical reset crossing diagnostics. These margins apply only to this implementation.

The host compared the core cycle counter with elapsed time on the F2 instance. The host error bounds are in parts per million.

| Measurement | Seconds | Hz | Host bound (ppm) |
|---|---:|---:|---:|
| Before initramfs | 120.0 | 249,999,494.3 | 29.652 |
| During initramfs | 26.1 | 249,999,498.3 | 269.788 |
| Before Debian | 120.0 | 249,999,476.1 | 37.842 |
| During Debian | 206.8 | 249,999,532.2 | 66.244 |

## Linux and memory

OpenSBI 1.9 handed control to Linux 6.12.114 with a 250,000,000 Hz device-tree timebase. The platform boot reached `LINUX_BOOT_OK` after 6,525,712,121 cycles (26.103 s). A separate initramfs boot checked `uname` and `/proc/version`.

- The memory engine reported zero errors on 64 GiB DDR4 and 16 GiB HBM. The CPU walk passed.
- A 4 GiB random buffer made round trips through DDR4 and HBM using one host thread and then eight. All four copies matched the original SHA-256.
- All nine scalar examples passed, including the block timer and interrupt tests. The deliberate failure returned the expected error code.
- Debian 13 reached the login prompt in 68.8 s including host setup. The guest and host both measured 152.9 s across the logged-in checks. All 23 guest checks passed through clean shutdown. This run did not test a reboot or disk persistence.

The [guest check log](debian.txt) shows the first result for each check. The [board log](hardware.txt) includes both clock calibrations, memory tests and benchmark results.

## CoreMark

CoreMark 1.0 ran on one hart in M-mode with translation inactive. GCC 16.2.0 used `-O3`, loop unrolling and profile-guided optimization. The [compiler settings](../f2-250mhz-coremark-2026-12-30/README.md) explain the flags and branch profiles. The host read back both programs. Both 25,000-iteration runs passed their CRC and trap checks and exceeded ten seconds including the host clock uncertainty.

| Run | Cycles | Instructions retired | Seconds at 250 MHz | Measured Hz | Bound (ppm) | Final CRC |
|---|---:|---:|---:|---:|---:|---|
| Validation | 4,008,059,866 | 5,691,969,485 | 16.032239 | 249,999,490.7 | 532.954 | `0x80cd` |
| Performance | 3,988,039,997 | 5,669,620,712 | 15.952160 | 249,999,471.9 | 817.930 | `0xcc42` |

Only the performance run counts toward the score.

- 25,000 × 1,000,000 / 3,988,039,997 = **6.268744 CoreMark/MHz**.
- 25,000 × 249,999,471.9 / 3,988,039,997 = **1,567.182576 CoreMark/s**.

The [December 30 optimized run](../f2-250mhz-coremark-2026-12-30/README.md) took 3,988,001,431 cycles, or 6.268804 CoreMark/MHz. This run took 38,566 more cycles, about 0.001%. The benchmark programs and flag files match and the retired instruction counts agree. The sessions were separate and the earlier benchmark record lacks a host executable digest. These measurements show essentially unchanged performance.

## Reproduce the run

Download [the benchmark kit](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-2026-12-31/coremark-250-o3-pgo.tar.gz) and [its checksum](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-2026-12-31/coremark-250-o3-pgo.tar.gz.sha256). Verify the archive with `sha256sum -c coremark-250-o3-pgo.tar.gz.sha256`, unpack it and follow its README on a dedicated F2. The release manifest binds the source, checkpoint and firmware to these measurements. The disk is the saved pre-login image. The benchmark kit uses the original bytes of both tested binaries and their compiler flags.

| Tested file | SHA-256 |
|---|---|
| `pgo-validation.bin` | `839e7368a50bb6dd0c9cc9cd59e6c494717b492262f712123d4e3efb1d57ee78` |
| `pgo-performance.bin` | `0945133935c653556d1798c82f4e42caa6cc4418fbcba2de5eb10379143aaa57` |
| Both compiler flag files | `5c09c2f5032a5fd2ee34f9023574f7adcd46c5b385a458f912ad5f5dc8849e1b` |
| Debian image before boot, compressed | `27b349477d41569ec41c7f2e15f412a4829f98ba61dc195a4649997baff8aff0` |
| Debian image before boot, 8 GiB | `8f635e0214ac9381a878b482180789a8b79ccc19181ad037353beff50df51a35` |
