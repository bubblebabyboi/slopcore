# Physical implementation and board boundary

## Clock and constraints

At `d81b2586`, `fpga/cl_slop/design/slop_mmcm.sv` generates the fixed
profiles from the 250 MHz Shell input. The 322.265625 MHz setting uses a
divider of 4, a multiplier of 20.625 and an output divider of 4. One
BUFG distributes the result. `cl_timing_user.xdc` preserves the derived
relationship with the Shell clock. A global phase shift advances the
launch and capture edges together for same-clock paths. Moving just one
edge can take margin from hold or the neighboring path. Keep the real
waveform and analyze setup and hold together.

| Nominal MHz | Core period (ns) | Hz in timer and Linux | Host kHz | CoreMark/s if 6.268471/MHz holds |
|---:|---:|---:|---:|---:|
| 250 | 4.000000 | 250000000 | 250000 | 1567.12 |
| 266⅔ | 3.750000 | 266666667 | 266667 | 1671.59 |
| 300 | 3.333333 | 300000000 | 300000 | 1880.54 |
| 322.265625 | 3.103030 | 322265625 | 322266 | 2020.11 |

Only the first row has been measured on this hardware configuration.
Rounded kHz multiplied by 1,000 would be wrong for the fractional clocks.
Check the derived period both after synthesis and after reopening the
routed design. Use the nominal frequency for the device tree, timer and
SDK binaries. Measure actual frequency for throughput. Confirm UART baud
and the block timer on the board.

## Floorplan and interfaces

The [250 MHz route](../f2-250mhz-f79d7c66/timing.md) reported 0 ps of
worst setup and hold margin. Across its 100 tightest setup paths, total
wire delay divided by total data delay was 79.7%. Ninety-five had negative
clock skew. The best slack within those 100 was only 15 ps. The sample
does not say how many more paths lie just outside that range.

The first six 3.750 ns trials used the same soft core region X0Y9 through
X3Y10 and nested frontend region X1Y9 through X2Y10. One experiment
constrained the MMU more tightly at X2Y10. Worst slack improved, but total
negative slack and failing endpoint count rose. Adding a fanout constraint
to 33 nets made all three metrics worse. A single hard enclosure for the
core would also tie its arithmetic logic to distributed memory columns.
Instead test short control networks beside the RAMs and queues they serve.
Check the worst path in **both** directions across every boundary. Repeat
the most promising placement on unchanged RTL before treating it as robust.

For `mmu-cache`, Vivado reported 3.70% global horizontal and 4.03% global
vertical routing use, yet peak east and west 1×1 areas reached 91.35%
and 90.38%. This points to local wiring pressure. Low whole-device use
does not guarantee free routes near a memory bank or inside the Shell
partition. Collect a congestion map, register locations and clock-skew
distribution before attributing a failure to memory size.

Keep all 42 OCL write-address and data destinations in SLR2. Check the
OCL and DDR AXI clock converters and the HBM connections separately from
core timing. The [last release](../f2-250mhz-f79d7c66/timing.md#checks-and-identity)
met all 43 bus skew checks but retained two critical CDC-10 reset findings
and a CDC-6 status warning. Review the actual crossing signatures and all
DRCs for a candidate. Preserve synchronized reset release, lock sequencing
and transaction draining. The previous evidence does not cover loss of
MMCM lock in flight. Keep frequency fixed in operation.

## Hardware acceptance

1. Pass the complete AWS regression at the proposed merge, plus formal
   checks on changed queues and interfaces. Reconcile all waivers.
2. Reopen the exact routed checkpoint. Require fully routed nets, zero
   routing errors and zero setup, hold, pulse-width and bus skew failures.
   Review unconstrained paths, clocks, CDC and DRC before packaging.
3. Verify the checkpoint, package, AGFI and regional AFI belong to the
   candidate. Load that image on F2. Check DDR4, HBM, timer, UART,
   the Linux timebase, Debian boot and persistence through reboot.
4. Run both 25,000-iteration CoreMark seed sets with the original binaries
   and profile inputs. Compare with L2 enabled and bypassed separately.
   Validate CRCs, traps, instructions, mcycle and independent frequency
   calibration. Repeat boot, GCC, gzip, Python and SSH with the same images,
   inputs and repetition counts. Include ranges as well as medians.
5. Compare against the last measured good release. Publish the new score
   and README only after the image passes hardware qualification. Stop
   and review at 322.265625 MHz before changing issue width.
