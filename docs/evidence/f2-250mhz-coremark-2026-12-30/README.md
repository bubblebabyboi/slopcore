# CoreMark on a 250 MHz AWS F2

On December 30, 2026, the optimized build scored **6.269 CoreMark/MHz** on AWS F2, **8.70% higher** than the SDK default of **5.767 CoreMark/MHz**. Both builds ran on the same FPGA at 250 MHz. Each ran CoreMark 1.0 twice, once for validation and once for performance, with 25,000 iterations per run. Only the performance runs contribute to the scores.

## What the compiler changed

Both builds used bare-metal GCC 16.2.0, the same CoreMark port, seeds and stack allocation. The SDK default used `-O2`. The optimized build changed three things together.

- **Loops and function calls.** GCC used `-O3`, enabled loop unrolling with `-funroll-loops` and set `--param max-inline-insns-auto=200`. Unrolling lets one loop branch cover several iterations. Inlining can remove calls and expose more code to the optimizer.
- **Profile-guided optimization (PGO).** GCC used `-fbranch-probabilities` and `-fprofile-correction` with five profiles recorded on CoreMark’s 1,200-byte training data set. These counts tell GCC which paths run most often so it can arrange the code around them. The build checks that GCC read the counts for all five benchmark source files.
- **Instruction selection and scheduling.** The optimized build targeted uncompressed RV64 instructions, used `-mtune=generic-ooo` and enabled selective instruction scheduling. Both builds kept `-mstrict-align` because misaligned accesses trap on this core.

The optimized performance run retired **13.54% fewer instructions** and used **8.00% fewer cycles**. The comparison measures the combined effect of the build settings on CoreMark. A single performance run per build cannot establish how much each setting contributed.

## Measurements

| Program | Cycles | Instructions retired | Seconds at nominal clock | Measured MHz | Host bound in ppm | CoreMark/s | CoreMark/MHz |
|---|---:|---:|---:|---:|---:|---:|---:|
| SDK validation | 4,347,651,288 | 6,567,479,849 | 17.390605 | 250.000070 | 679.921 | — | — |
| SDK performance | 4,334,848,159 | 6,557,729,359 | 17.339393 | 250.000150 | 969.450 | 1,441.805 | 5.767215 |
| Optimized validation | 4,008,132,338 | 5,691,969,485 | 16.032529 | 250.000141 | 237.565 | — | — |
| Optimized performance | 3,988,001,431 | 5,669,620,712 | 15.952006 | 250.000133 | 364.623 | 1,567.202 | 6.268804 |

The [hardware revision](https://github.com/bubblebabyboi/slopcore/tree/690a525eb5625c6b1488d08124267525d718f7cb) used the AWS Small Shell, a fixed 250 MHz MMCM, two scalar issue lanes and Sv39. One hardware thread ran bare metal in M-mode with translation inactive. L1 caches were enabled (64 KiB instruction, 32 KiB data), with L2 disabled. The program and stack were in DDR4. The routed checkpoint SHA-256 was `32e2b714444362312a7a408567db71e5a0254ce9dffe4b945fee9d39d42830e8`. The slot reset marker stayed intact. This comparison took place during a diagnostic session after a separate RAM boundary test failed. It establishes benchmark results only.

Both validation runs ended with CRC `0x80cd`. Both performance runs ended with `0xcc42`. All component CRCs matched, all four binary readbacks passed, and the host recorded zero traps and no reboots. The host compared the cycle counter with its synchronized clock. Even with the uncertainty bound, each timed region exceeded 10 s. CoreMark/MHz is 25,000 × 10⁶ divided by the timed cycle count. CoreMark/s uses the measured Hz in place of 10⁶. The UART prints the rate computed at nominal frequency.

## Run records

The [250 MHz release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-30) includes the optimized validation and performance binaries. The CoreMark archive has SHA-256 `ba7e4bacbe60e600ff7134fb83e3f8c80a1f320fced0562a586ebdb89e5c6adb`.

[Build and verification instructions](../../../sw/bench/coremark/README.md#scalar-f2-comparison-at-250-mhz-194) · [Release kit instructions](../../../sw/bench/coremark/RELEASE.md) · [Checker output](report.txt) · [Binary hashes](binaries.sha256) · [All four run logs](./)

The text records contain UART output and selected host lines. The full checker also requires the unabridged host log and image information from each run.
