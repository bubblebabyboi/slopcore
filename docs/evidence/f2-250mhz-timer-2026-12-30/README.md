# Bare-metal and Debian timers on the physical 250 MHz F2

On December 30, 2026 the [public release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-30) ran the same C program on bare metal and in Debian 13. The image was `agfi-0137d4febc74b170c`, with two lanes, Sv39 and both translation caches enabled, vectors off and no L2. A scratch marker survived every processor restart and the final clock reading. The FPGA image did not change.

**All 600 timed samples matched the expected cycle count.** In both environments the timer measured a 10-cycle cost for two adjacent reads. The SDK subtracted that cost. All 120 empty blocks reported zero. Each of the following rows combines 60 bare-metal and 60 Linux samples.

| Dependent additions | Bare-metal cycles | Linux cycles | Time at nominal 250 MHz |
|---:|---:|---:|---:|
| 0 | 0 | 0 | 0 ns |
| 1 | 1 | 1 | 4 ns |
| 25 | 25 | 25 | 100 ns |
| 100 | 100 | 100 | 400 ns |
| 1,000 | 1,000 | 1,000 | 4,000 ns |

## What changed

The first platform session used the generic bare-metal default of 100 MHz. Its timer example passed its cycle assertions, but printed 7,200 ns for 720 cycles and 21,440 ns for 2,144 cycles. At the nominal 250 MHz these intervals are 2,880 ns and 8,576 ns. The example also left a 100 MHz rate active after testing conversion. A new build could reuse the old binary when only the clock flag changed.

[PR #524](https://github.com/bubblebabyboi/slopcore/pull/524) corrected those problems and made the platform check compare the timer frequency with the image rate. The original [release CoreMark result](../f2-250mhz-release-2026-12-30/#coremark-on-the-fpga) used its own cycle interval and measured frequency. Rebuilding both 25,000-iteration binaries from the current SDK reproduced the released performance and validation binaries byte for byte.

## Repeat the tests

Follow the [build and launch instructions](https://github.com/bubblebabyboi/slopcore/blob/87477fc9386e46d0fd6c38aa2d85c07c535d94db/docs/PROGRAMMING.md#timing-a-block-of-code). The same [C source](https://github.com/bubblebabyboi/slopcore/blob/87477fc9386e46d0fd6c38aa2d85c07c535d94db/sw/sdk/tests/timer_pair.c) and [header](https://github.com/bubblebabyboi/slopcore/blob/87477fc9386e46d0fd6c38aa2d85c07c535d94db/sw/sdk/include/slop_time.h) were used in each environment. See [checksums](inputs.sha256).

- Bare metal used GCC 16.2.0, `VECTOR=0` and `SLOP_CORE_HZ=250000000`. Run the example and paired test three times each. The host checked every payload on transfer.
- Boot [Debian](boot.txt) on a disposable copy of the release disk. Use the unmodified 250 MHz device tree. Build both the paired test and [Linux example](https://github.com/bubblebabyboi/slopcore/blob/87477fc9386e46d0fd6c38aa2d85c07c535d94db/sw/linux/debian/examples/block_timer.c) with `gcc -O2 -Wall -Wextra -Werror -I.` inside the guest. Run both three times.
- Each paired run warmed each chain four times and measured it 20 more times. No timed chain reported an interrupt or trap. The standalone bare-metal example deliberately caused one timer interrupt per invocation. All three were reported. See [bare-metal output](bare-metal.txt) and [Linux output](linux.txt).

## Linux clock comparison

The Linux example brackets two `CLOCK_MONOTONIC_RAW` reads with the hardware timer. Its interval includes parts of both clock calls. All nine measurements were within the program's 200 µs allowance. The first interval in each new process had higher overhead.

| Requested duration | Extra time measured by timer | Interrupts per interval |
|---|---:|---:|
| 10 ms | 59,936–63,660 ns | 2 |
| 100 ms | 524–1,376 ns | 20 |
| 1 s | 404–692 ns | 200 |

This tests agreement inside the guest at the same nominal rate. Both clocks use the FPGA timebase. The test does not independently verify absolute nanosecond accuracy or isolate time spent executing the current process. Interrupt and trap counts cannot identify every context switch.

## Host calibration

The [host measurements](clocks.txt) on this physical load were

| Interval | Measured frequency | Difference from nominal | Reported error below |
|---|---:|---:|---:|
| Before the tests, 120.0 s | 249,999,709.7 Hz | −1.161 ppm | 91.290 ppm |
| During the guest run, 71.5 s | 249,999,711.5 Hz | −1.154 ppm | 71.635 ppm |
| After power-off, 600.0 s | 249,999,723.9 Hz | −1.104 ppm | 11.958 ppm |

The last measurement used `sudo ./fpga/host/slop_host --info --calibrate 600`.
It returned `core_clk_hz=249999724` rounded to whole hertz. The first and last
estimates differ by 14.2 Hz (0.057 ppm). This is smaller than the uncertainty
in either estimate. The ten-minute measurement cannot establish the 1 ppm
goal in #119. The host exposed no `/dev/ptp*` clock device in this session.
The guest used its nominal device tree. The later calibration did not adjust
the guest timebase.

The [host tool](https://github.com/bubblebabyboi/slopcore/blob/87477fc9386e46d0fd6c38aa2d85c07c535d94db/fpga/host/slop_host.c#L593-L653) brackets FPGA counter reads with host real-time clock reads. Its reported bound includes the sampling intervals and the host time service's maximum error. The measured difference between runs includes uncertainty in both measurements. These figures are specific to this host session. Comparing the counters on the FPGA does not establish a 100 ns host timing bound.
