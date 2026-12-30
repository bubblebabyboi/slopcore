# Slopcore at 250 MHz on AWS F2

**2026-12-30** · [Release assets](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-30) · [Load the FPGA](../../FPGA_F2.md#flash-slopcore-on-your-own-f2) · [Boot Debian](../../LINUX.md)

The loadable bitstream for this AWS F2 release is the Amazon FPGA Image `agfi-0137d4febc74b170c`. Use the global image ID with the AWS FPGA SDK. The matching `slop_f2_250_690a525e.Developer_CL.tar` contains the routed design checkpoint, probes and HDK manifest for creating an image in your account. AWS distributes the programmed image through the AFI service. There is no raw `.bit` file in this release.

The core issues up to two instructions per cycle. Both translation caches and the page walker remain enabled. The vector unit is off. Programs that execute vector instructions will receive `SIGILL` on Linux. Recompile without `v` for this target. `vector_dot`, `rvv_vadd` and `autovec` require a [vector image](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-2026-12-26).

## Verification on a physical f2.6xlarge

A fresh load on slot 0 used the fixed MMCM. A scratch register held its marker from before the memory tests through Linux and CoreMark. The host counter measured **250,000,150.4 Hz over 120 seconds** with an error bound under 7.792 ppm. This qualifies the nominal 250 MHz clock. A different target frequency requires a new full-shell route.

| Check | Result |
|---|---|
| DDR4 | Host scrubbed 64 GiB in 5.0 s. Four pattern passes in 19.5 s, zero errors |
| HBM | 16 GiB, four pattern passes in 8.6 s, zero errors |
| CPU memory walk | Zero errors at 1,048,576 DDR4 and 262,144 HBM addresses |
| CPU and platform | CPU passed before and after scrub. Intentional bad address and failure code detected. Firmware reboot preserved the expected disk marker |
| RAM boundaries | Cold and warm probes passed. The first outside-window error was at `0x1480000000` |
| SDK and console | All nine scalar programs passed, including AES, SHA-256, event counters and the block timer. Console input and detach worked |
| File transfers | Matched SHA-256 after writing, verifying and saving a 4 GiB file in each memory with both one and eight threads |
| Linux | OpenSBI v1.9 and Linux 6.12.114. Userspace printed `SLOP_LINUX_BOOT_OK` in 26.136 s. A second boot with the unmodified scalar DTB also reached userspace |

Two changes to the test software are included. [#510](https://github.com/bubblebabyboi/slopcore/pull/510) distinguishes a clean first read from a reproduced ECC failure and checks the mandatory scrub. [#511](https://github.com/bubblebabyboi/slopcore/pull/511) isolates the cache probe from the previous program and checks warm hits. The FPGA image stayed the same.

## Debian 13 on real hardware

The boot used the unmodified `slop-f2-250.dtb` with a 250,000,000 Hz timebase, OpenSBI 1.9, Linux 6.12.114 and an 8 GiB ext4 disk in the persistent-memory window. The host fully verified the disk transfer. The clock measured 250,000,194.6 Hz over a second 120 s calibration and 250,000,231.0 Hz during the 205.1 s guest run. The uncertainty bounds were 32.709 and 28.877 ppm, respectively.

The checker saw the login prompt after 67.6 s including the upload, about 47 s after releasing the core. The host opened its log at 13:06:37.329917 UTC. At 13:06:58.379471 UTC the last write contained the SoC release marker. These timestamps were sampled while the guest was starting. Subtracting about 21.05 s of host setup from the console checker's elapsed time gives the approximate time from core release to the login prompt.

[All 23 checks passed](debian.txt). Debian logged in, ran systemd without failed services, compiled C and the examples, checked DDR4 and HBM placement, detected the absence of vector hardware and powered off cleanly. The guest and host clocks agreed to within 0.001% over 151.3 s at the precision of the log. This run wrote a file on the guest disk. It did not save and reboot that disk. The earlier reboot check used bare-metal firmware.

The disk asset is a preboot copy. It contains the scalar-aware example sources before the test session. The kernel and OpenSBI binaries match the hardware tests.

| Disk | SHA-256 |
|---|---|
| Compressed asset | `7d0cac92690d97000c65d41c6653b2296c8738a3d837cdbbd21049bce36adbb5` |
| 8,589,934,592 uncompressed bytes | `dbbca94fc37ffcdde8f3483f5e4cdfa77c30fd8cabc2b6a41a7679afcff6c2f7` |

[Platform results](platform.txt) · [Clock measurements](clocks.txt) · [Release checksums](SHA256SUMS)

## CoreMark on the FPGA

The release run used the default scalar SDK settings and GCC 16.2.0 on the same FPGA after the Linux initramfs checks. Each 25,000-iteration run used a single hardware thread, stack data in DDR4, L1 caches enabled and no L2. Each binary passed full readback. The bitstream includes Sv39. Bare-metal code runs in M-mode without address translation.

| Seed set | Timed cycles | Instructions | Time at 250 MHz | Final CRC | Traps |
|---|---:|---:|---:|---:|---:|
| Validation | 4,348,812,070 | 6,567,479,849 | 17.395248 s | `0x80cd` | 0 |
| Performance | 4,335,770,453 | 6,557,729,359 | 17.343082 s | `0xcc42` | 0 |

The performance run measured **5.765988 CoreMark/MHz** and **1,441.498 CoreMark/s**. Divide 25,000 × 10⁶ by 4,335,770,453 for the normalized result. For the absolute rate use 250,000,156.8 Hz measured during the run. The host timing bound was 514.817 ppm. The UART reports throughput using the nominal clock. Validation is a separate correctness test. See [the performance output](performance.txt) and [the validation output](validation.txt) for the compiler flags and component CRCs. The release asset `f2-coremark250.tar.gz` includes the normal binaries, their build recipe and the checker.

In a [separate four-run comparison](../f2-250mhz-coremark-2026-12-30/README.md) on an earlier load of this same FPGA image, the SDK scored 5.767215 per MHz and the FROST-profile build scored 6.268804 per MHz (1,567.202/s). The normal builds in both sessions have identical binary hashes. The [release kit](../../../sw/bench/coremark/RELEASE.md) ships the `-O3` FROST-profile pair from that comparison. The original `f2-coremark250.tar.gz` remains available for SDK comparisons.

[FROST at b19ce599](https://github.com/twosigma/frost/blob/b19ce5990686354afcd169d1aa1e7ee79a63bce3/sw/apps/coremark/README.md) reports 1,076.870 CoreMark/s and 6.683119 per MHz. The two Slopcore builds deliver higher total throughput at 250 MHz. Both have lower throughput per MHz. The memory systems and toolchains differ, so this is a comparison of published configurations.

## Full F2 timing

[Source at 690a525e](https://github.com/bubblebabyboi/slopcore/tree/690a525eb5625c6b1488d08124267525d718f7cb) from [#503](https://github.com/bubblebabyboi/slopcore/pull/503) used two out-of-order lanes, the scalar ISA, Sv39, both translation caches and the page walker. The fixed MMCM produces a 4.000 ns core clock. Vivado 2025.2 build 6299465 targeted the XCVU47P on the AWS F2 Small Shell 0x10212415 with [HDK 2.3.5](https://github.com/aws/aws-fpga/tree/c34f88e97eaf8a9b6ea7a3516ab65ee64690ab82).

| Post-route check | Worst slack | Failed | Checked |
|---|---:|---:|---:|
| Setup | +0.019 ns | 0 | 365,708 |
| Hold | +0.007 ns | 0 | 364,684 |
| Pulse width | 0.000 ns | 0 | 138,942 |
| Core setup | +0.019 ns | 0 | 122,329 |
| Core hold | +0.007 ns | 0 | 122,329 |
| Core pulse width | +1.458 ns | 0 | 42,402 |
| Bus skew | +2.821 ns | 0 | 43 |

The slowest path runs from the head queue index to CSR read data. Its setup margin is 19 ps. These figures apply to the released checkpoint at 250 MHz.

| Hierarchy | LUTs | Flip-flops | RAMB36 | RAMB18 | DSPs |
|---|---:|---:|---:|---:|---:|
| Full customer logic | 106,578 | 113,031 | 121 | 19 | 24 |
| SoC and host registers | 57,578 | 32,455 | 55 | 16 | 21 |
| SoC | 54,229 | 29,387 | 55 | 16 | 21 |
| CPU | 51,116 | 27,745 | 39 | 16 | 21 |

The rows are nested. The customer logic includes memory controllers and clock crossings. The processor accounts for about 48% of its LUTs.

### Reproducing the route

Use the source revision above and HDK clock recipes A1, B1, C0 and H0. Run the normal build through the optimized checkpoint with `--mmcm-250 --timing-placement --no-vector --mmu --recipe-hbm H0`. The winning variant diverges from the default flow after `opt_design`. Use the release asset `slop-f2-250-route.tcl` in a new empty directory. Set `REPO` to the absolute checkout path and `TAG` to the timestamp of the HDK checkpoint.

```sh
vivado -mode batch -source slop-f2-250-route.tcl -tclargs "$REPO" "$TAG"
```

The script places the CPU in a soft region from CLOCKREGION_X0Y9 to CLOCKREGION_X3Y10 inside SLR2, places with ExtraTimingOpt, runs AggressiveFanoutOpt followed by AggressiveExplore and routes with AggressiveExplore and TNS cleanup. Keep only a fully routed checkpoint. Reopen it and run [the fixed-clock checks](../../../fpga/cl_slop/build/scripts/check_fixed_route.tcl) and [report checks](../../../fpga/scripts/check_fixed_reports.sh) before packaging. A successful Tcl exit alone does not establish timing closure.

### Audit and limitations

A fresh Vivado session reopened the identical routed checkpoint and confirmed a complete route without routing errors. The SoC timing diagnostic was clean. The fixed shell's 35 no-clock pins and one clock warning, and 11 constant-clock diagnostics at the DDR interface, match the reviewed vendor baseline. All pulse widths passed.

The separate clock crossing report flags two SDK reset sources feeding the core reset synchronizer (CDC-10) and two independently synchronized status bits (CDC-6). The hardware procedure uses a fresh load, fixed clocks and a reset marker. Do not change clock recipes or drop MMCM lock during an active transfer. The design rule report lists 56 DSP pipeline warnings, one no-routable-loads warning and one floorplan advisory, with zero errors.

| Artifact | SHA-256 |
|---|---|
| Optimized HDK checkpoint | `d43ced8f2cdfa539259ce569760e6f5d30bc52582bcd9c7bf88308377e40e34c` |
| Routing Tcl | `1f53c9399b1ec2b736dc64387fc2a1ff23670f6d36bc9420352369e7cf5c86b0` |
| Routed checkpoint | `32e2b714444362312a7a408567db71e5a0254ce9dffe4b945fee9d39d42830e8` |
| Developer CL package | `24ef59efe4aa7f746046d9a0a294a67c0cfddb86ff761dfa5424ea50dd1a774c` |
