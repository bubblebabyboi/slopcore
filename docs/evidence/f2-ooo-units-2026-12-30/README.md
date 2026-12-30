# Two-lane circuits placed and routed on the F2 part

On 2026-12-30 UTC, Vivado 2025.2 build 6299465 placed and routed the four original circuits in #187 individually at 3.333 ns on `xcvu47p-fsvh2892-2-e`. Each completed with positive setup slack and no critical warnings or errors. The execution unit had the least margin.

| Two-lane wrapper | Setup slack | Data delay | Routing | Levels | LUTs | LUTs as memory | Registers |
|---|---:|---:|---:|---:|---:|---:|---:|
| [Issue queues](iq_2.txt) | +0.468 ns | 2.846 ns | 2.074 ns | 6 | 2,719 | 0 | 3,342 |
| [Rename](rename_2.txt) | +0.516 ns | 2.615 ns | 2.037 ns | 5 | 880 | 230 | 1,416 |
| [Store queue](sq_8.txt) | +1.041 ns | 2.174 ns | 1.795 ns | 2 | 552 | 156 | 531 |
| [Execution](exec_2.txt) | +0.248 ns | 3.065 ns | 2.058 ns | 12 | 5,355 | 1,554 | 1,392 |

The execution path runs between operand registers through five CARRY8s and seven LUTs. Routing accounts for 67% of its data delay. The other three circuits spend 73–83% of their worst path delay in routing. Memory LUTs are already included in the LUT totals. These are stand-alone wrappers with boundary registers, so adding their resources would give a misleading core size.

The clock source location (`HD.CLK_SRC`) is unspecified. The test excludes port timing and does not measure integrated clock skew, interconnect or hold closure. The MHz column in each script excerpt is a period-minus-slack estimate. The [full 250 MHz route](../f2-250mhz-release-2026-12-30/README.md) and [integrated path list](../f2-250mhz-acceptance-2026-12-30/README.md) remain the baseline for the real processor. The separate [arithmetic wrapper](../f2-250mhz-acceptance-2026-12-30/README.md#separate-3333-ns-arithmetic-unit-test) also passed at 3.333 ns.

## Repeating the checks

Save [the source hashes](used.sha256) outside the checkout. Use [the released hardware source](https://github.com/bubblebabyboi/slopcore/tree/690a525eb5625c6b1488d08124267525d718f7cb). The [source list](source-list.txt) records the wrappers, parameters and RTL used by [the timing script](../../../fpga/scripts/ooo_clock.tcl). Each invocation gets a fresh Vivado process. The independent runs on the AWS builder took 164–280 seconds each when run concurrently in separate directories.

```sh
sha256sum -c /path/to/used.sha256
for unit in iq_2 rename_2 sq_8 exec_2
do
  vivado -mode batch -nojournal -log "$unit.log" -source fpga/scripts/ooo_clock.tcl \
    -tclargs "build/ooo-clock/$unit" 3.333 "$unit"
done
```

Inspect each table for a numeric row and the timing report for its worst endpoint. The script can record a failed design in its table even if the process exits successfully. Only the present two-lane implementations were measured. The earlier wider prototypes use different circuits and remain outside this qualification.
