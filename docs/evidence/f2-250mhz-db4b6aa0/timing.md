# Routed F2 design at 250 MHz

Vivado 2025.2 reopened the [db4b6aa0](https://github.com/bubblebabyboi/slopcore/commit/db4b6aa0fe2e31bd49c81df834082e13b04bb919) AWS Small Shell checkpoint with a 4.000 ns core period. All nets were routed and the route had zero errors. The two-lane scalar design includes Sv39 and both translation caches. The L1 caches hold 64 KiB of instructions and 32 KiB of data. The 4 MiB L2 uses 128 UltraRAM blocks. The host selects it with `--l2`.

| Check | Worst margin | Failures |
|---|---:|---:|
| Setup | 0 ps | 0 |
| Hold | 5 ps | 0 |
| Pulse width | 0 ps | 0 |
| DDR4 minimum skew | 227 ps | 0 |

**Setup met the requirement at the precision of the report.** There is no demonstrated headroom above 250 MHz. The longest core path starts at instruction cache address bit 18 and ends at the fetch buffer RAM. Of its 3.812 ns data delay, 3.266 ns was routing and 0.546 ns was logic. The next path starts in the L2 controller and reaches an instruction cache write enable with 1 ps to spare.

The [100 lowest setup margins](core-paths.tsv) span 0–24 ps. Twenty-two are below 10 ps and twelve paths start or end in L2. The file lists one path per endpoint, relative to `WRAPPER/CL/SLOP/u_top`. To repeat the selection on the open checkpoint, run

```tcl
set clk [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]
report_timing -from $clk -to $clk -delay_type max -max_paths 100 -nworst 1 -path_type full_clock_expanded
```

## Routed resources

Rows overlap. Customer logic contains the SoC wrapper, which includes the CPU and L2.

| Scope | LUTs | Flip-flops | RAMB36 | RAMB18 | UltraRAM | DSP |
|---|---:|---:|---:|---:|---:|---:|
| Customer logic | 109,374 | 116,039 | 163 | 19 | 128 | 24 |
| SoC wrapper | 60,227 | 35,475 | 97 | 16 | 128 | 21 |
| CPU | 51,971 | 28,367 | 55 | 16 | 0 | 21 |
| L2 | 3,202 | 2,976 | 42 | 0 | 128 | 0 |

The [preceding image](../f2-250mhz-d75fbde8/placement.md) used 106,562 customer LUTs. The net change is +2,812 LUTs. Placement, optimization and other source changes also affect this comparison.

## What changed

[PR #560](https://github.com/bubblebabyboi/slopcore/pull/560) registers the command before the UltraRAM cascade and prepares enables for the local RAM banks. The existing uncontended L2 hit still returns its first beat in eight cycles. The passing implementation kept the CPU placement region and the existing clock settings. A separate MMU region, a different clock root and a retiming trial all missed 4.000 ns.

All 42 selected OCL address and write data destinations are in SLR2. The design rule report lists 58 findings and no errors or critical warnings. The two CDC-10 reset findings require separate review.

Developer CL archive SHA-256 `5b3a69e89dd80b1c42875972c062bc033e56214056aa99c0dbe07b42324b3c24`
Routed checkpoint SHA-256 `67bec4548142b151f05d2e33a8419f8a338cb11b7f075a173030a9faf403c5eb`

## Reset crossings

The clock crossing report shows two critical CDC-10 findings where multiple signals feed the asynchronous reset, and one CDC-6 warning on the separately synchronized status bits. In one CDC-10 row, Vivado selected the MMCM lock synchronizer as the source. The prior report selected the main SDK reset.

We reopened the previous checkpoint and this one in Vivado. Both reset sources were present in both designs. The reset logic, clocks, input assignments, LUT truth table, and synchronizer stages matched. The four-stage core and converter reset chains both receive the same signal. The [MMCM wrapper](../../../fpga/cl_slop/design/slop_mmcm.sv) combines the two SDK reset inputs with lock and restart state.

Keep the clocks fixed while the system runs. The comparison does not establish safe operation if lock is lost or the clock changes during a transfer.
