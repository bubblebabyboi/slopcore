**Source release candidate.** This snapshot combines [#471](https://github.com/bubblebabyboi/slopcore/pull/471) and [#474](https://github.com/bubblebabyboi/slopcore/pull/474) through [#479](https://github.com/bubblebabyboi/slopcore/pull/479) on [f31b8ec5](https://github.com/bubblebabyboi/slopcore/commit/f31b8ec582c95a2cefecbfd1094ed20d53edc815). Full regression and merges were pending at packaging. The [pull requests](https://github.com/bubblebabyboi/slopcore/pulls) track the remaining checks.

**Two simulated runs of the combined two-lane core scored 5.71 CoreMark/MHz**, up from 5.48 in the [previous source release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-ooo-2026-12-28). The 20-iteration scalar test took 3,501,077 timed cycles with GCC 16.2, Sv39 enabled and vectors off. The final CRC was `0x4983`. This is a short RTL benchmark. It does not satisfy the official ten-second run requirement.

## Changes

- A 64 KiB instruction cache, a larger branch predictor and longer branch histories. The predictor now preserves the older lookup address across a redirect.
- Earlier data requests, up to four outstanding bus reads and four overlapping clean L2 fills. The optional copy predictor and next-line prefetch remain disabled by default.
- The page walker takes permitted reads directly from the existing data-cache response register. The floating-point unit computes conversion sticky bits in parallel and isolates the low multiplier input from the shared shift control.
- The MMU can be omitted at build time. Sv39 remains enabled by default. FPGA builds can select the experimental 322.265625 MHz MMCM clock explicitly. The default clock is unchanged.
- The FPGA-only build checks the chosen image, Linux device tree and clock calibration. CI now shares simulator builds and allows more time for the full uncached vector tests.

## What ran

The combined source passed 107 mock host checks, the MMCM reset and recovery simulation, and all eight combinations of Linux clock and vector settings. Both CoreMark repeats matched the earlier main branch cycle for cycle. The floating-point changes together with the page-walker patch passed 3,057,222 checks against SoftFloat. The page-walker branch passed all 147 directed FPGA simulations and all 63 local cache proof steps.

## Hardware status

The [earlier standalone route](https://github.com/bubblebabyboi/slopcore/blob/22bfb82d5cbc6ad2ecfa921d4ae2a03468fa98ed/docs/evidence/scalar-route-2026-12-30.md) on e3dac3a0 estimated **254.6 MHz** and missed the 266.7 MHz constraint by 0.177 ns. This candidate has no measured routed frequency. The complete F2 Shell has yet to meet the 322 MHz target.

The [100 MHz F2 release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-2026-12-26) remains available for the earlier in-order core. No new bitstream, AFI, kernel or disk image is included.

## Files

- `slop-ooo-2026-12-30-source.tar.gz` contains the source, licence and revision for [22bfb82d](https://github.com/bubblebabyboi/slopcore/commit/22bfb82d5cbc6ad2ecfa921d4ae2a03468fa98ed).
- `slop-ooo-2026-12-30-examples-dtbs.tar.gz` contains 19 newly built RISC-V program binaries and 12 device trees for scalar and vector configurations. These binaries have been compiled and have no new board validation.
- Verify the downloaded archives with `sha256sum -c SHA256SUMS`. See the [README](https://github.com/bubblebabyboi/slopcore/blob/22bfb82d5cbc6ad2ecfa921d4ae2a03468fa98ed/README.md) for build instructions.
