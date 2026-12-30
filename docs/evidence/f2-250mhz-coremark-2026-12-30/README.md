# CoreMark on a 250 MHz AWS F2

The [release kit](../../../sw/bench/coremark/RELEASE.md) contains the two `frost-*.bin` programs identified by [these SHA-256 hashes](binaries.sha256). The performance run below is the release score.

SHA-256 for [`coremark-250-o3-frost.tar.gz`](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-2026-12-30/coremark-250-o3-frost.tar.gz) is `ba7e4bacbe60e600ff7134fb83e3f8c80a1f320fced0562a586ebdb89e5c6adb`.

On 2026-12-30, the same FPGA ran four 25,000-iteration CoreMark 1.0 workloads. The SDK default scored **5.767 CoreMark/MHz**. The build using FROST's compiler settings and branch profiles scored **6.269 CoreMark/MHz**, 8.70% higher. Only the programs changed. Each score comes from a single performance run. This comparison does not isolate the effect of any one flag or measure other workloads.

| Program | Cycles | Instructions retired | Seconds at nominal clock | Measured MHz | Host bound in ppm | CoreMark/s | CoreMark/MHz |
|---|---:|---:|---:|---:|---:|---:|---:|
| SDK validation | 4,347,651,288 | 6,567,479,849 | 17.390605 | 250.000070 | 679.921 | — | — |
| SDK performance | 4,334,848,159 | 6,557,729,359 | 17.339393 | 250.000150 | 969.450 | 1,441.805 | 5.767215 |
| FROST profile validation | 4,008,132,338 | 5,691,969,485 | 16.032529 | 250.000141 | 237.565 | — | — |
| FROST profile performance | 3,988,001,431 | 5,669,620,712 | 15.952006 | 250.000133 | 364.623 | 1,567.202 | 6.268804 |

The [hardware revision](https://github.com/bubblebabyboi/slopcore/tree/690a525eb5625c6b1488d08124267525d718f7cb) used the AWS Small Shell, a fixed 250 MHz MMCM, two scalar issue lanes and Sv39. One hardware thread ran bare metal in M-mode with translation inactive. L1 caches were enabled (64 KiB instruction, 32 KiB data), with L2 disabled. The program and stack were in DDR4. The routed checkpoint SHA-256 was `32e2b714444362312a7a408567db71e5a0254ce9dffe4b945fee9d39d42830e8`. The slot reset marker stayed intact. This comparison took place during a diagnostic session after a separate RAM boundary test failed. It establishes benchmark results only.

The [build and verification instructions](../../../sw/bench/coremark/README.md#scalar-f2-comparison-at-250-mhz-194) use bare-metal GCC 16.2.0, the same port, and the same seeds, iteration counts and stack allocation. The second build changes the ISA, compiler flags and branch profiles together. It retains strict alignment on Slopcore. See [the pinned FROST sources](https://github.com/twosigma/frost/tree/b19ce5990686354afcd169d1aa1e7ee79a63bce3/sw/apps/coremark) for the original Linux-toolchain recipe.

Both validation runs ended with CRC `0x80cd`. Both performance runs ended with `0xcc42`. All component CRCs matched, all four binary readbacks passed, and the host recorded zero traps and no reboots. The host compared the cycle counter with its synchronized clock. Even with the uncertainty bound, each timed region exceeded 10 s. CoreMark/MHz is 25,000 × 10⁶ divided by the timed cycle count. CoreMark/s uses the measured Hz in place of 10⁶. The UART prints the rate computed at nominal frequency.

## Run records

[Checker output](report.txt) · [Binary hashes](binaries.sha256) · [SDK validation](normal-validation.txt) · [SDK performance](normal-performance.txt) · [FROST validation](frost-validation.txt) · [FROST performance](frost-performance.txt)

The text records contain UART output and selected host lines. The full checker also requires the unabridged host log and image information from each run.
