**Stable source release from [main at b8b60669](https://github.com/bubblebabyboi/slopcore/commit/b8b6066909116ada156b32681098d1a31980eab7).** The two-lane out-of-order core scores **5.71 CoreMark/MHz** in a short RTL simulation, up from 5.48 in the [28 December release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-ooo-2026-12-28).

## Changes

- A 64 KiB instruction cache, a larger branch predictor, longer history tables and corrected prediction lookup after a redirect.
- Earlier data requests, up to four outstanding bus reads and four overlapping clean L2 fills. Next-line prefetch and the data copy predictor are optional and disabled by default.
- Sv39 stays enabled by default. Both CPU designs can also be built without the MMU.
- FPGA-only build and validation, shared simulator builds and more time for the uncached vector FPGA suite. The [full regression for #475](https://github.com/bubblebabyboi/slopcore/actions/runs/52660720465) passed all 34 jobs.

## Measurements

The 20-iteration scalar simulation with vectors off and the MMU on took 3,501,077 timed cycles. The final CRC was `0x4983`. This short test does not meet the official ten-second CoreMark requirement.

The [earlier standalone Vivado report](https://github.com/bubblebabyboi/slopcore/blob/b8b6066909116ada156b32681098d1a31980eab7/docs/evidence/scalar-route-2026-12-30.md) estimated 254.6 MHz on a different revision and missed the 266.7 MHz timing constraint. The [100 MHz F2 image for the earlier in-order core](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-2026-12-26) remains the hardware release. This source release contains no new AFI or bitstream.

## Downloads

- `slop-ooo-2026-12-30-main-source.tar.gz` contains the source tree, license and source revision.
- `slop-ooo-2026-12-30-main-examples-dtbs.tar.gz` includes 19 compiled RISC-V program binaries and 10 Linux device trees for scalar and vector configurations.
- Use `sha256sum -c SHA256SUMS` to verify the two archives.

[Build instructions](https://github.com/bubblebabyboi/slopcore/blob/b8b6066909116ada156b32681098d1a31980eab7/README.md) · [Changes since 28 December](https://github.com/bubblebabyboi/slopcore/compare/slop-ooo-2026-12-28...slop-ooo-2026-12-30-main)
