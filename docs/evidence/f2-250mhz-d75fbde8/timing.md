# F2 timing at 250 MHz after #539

**The full design met the 4.000 ns core period with 26 ps of setup margin.** Vivado reopened the routed checkpoint and found a complete route with zero routing errors. These are static timing results from 2026-12-31 UTC. The [physical F2 register test](board.md) subsequently failed. This image cannot be released.

## Timing and resources

The [new build at d75fbde8](https://github.com/bubblebabyboi/slopcore/tree/d75fbde88df64f3dbc24f4701df27317ed479962) and the [release at 690a525e](../f2-250mhz-release-2026-12-30/README.md#full-f2-timing) both use two out-of-order lanes, Sv39 with both translation caches and the walker, a fixed 250 MHz MMCM and no vector unit. All checks in the table had zero failures.

| Check | 690a525e worst slack | d75fbde8 worst slack | d75fbde8 checks |
|---|---:|---:|---:|
| Full design setup | +0.019 ns | +0.026 ns | 364,502 |
| Full design hold | +0.007 ns | +0.010 ns | 363,478 |
| Full design pulse width | 0.000 ns | 0.000 ns | 137,860 |
| Core setup | +0.019 ns | +0.026 ns | 121,226 |
| Core hold | +0.007 ns | +0.011 ns | 121,226 |
| Core pulse width | +1.458 ns | +1.458 ns | 41,388 |
| Bus skew | +2.821 ns | +2.515 ns | 43 |

The tightest hold check is in DDR4. The HBM reference clock has zero pulse width margin. The results apply to this placement and clock configuration.

| Routed hierarchy | 690a525e LUTs | d75fbde8 LUTs | 690a525e flip-flops | d75fbde8 flip-flops |
|---|---:|---:|---:|---:|
| Customer logic | 106,578 | 106,354 | 113,031 | 111,958 |
| SoC and host registers | 57,578 | 57,174 | 32,455 | 31,411 |
| SoC | 54,229 | 53,830 | 29,387 | 28,371 |
| Core (`u_core`) | 51,116 | 50,676 | 27,745 | 26,730 |

The rows are nested. The core uses 440 fewer LUTs and 1,015 fewer flip-flops. Its 39 RAMB36, 16 RAMB18 and 21 DSP blocks are unchanged.

## Slowest core paths

The first five endpoints all depend on D-cache tag bit `u_dcache/m2_tags_q_reg[6][tag][2]`. Its path to `u_mem/u_queue/data_valid_q_reg[0]` goes through the cache hit decision and load completion signal. Ten logic levels take 0.787 ns and routing takes 3.120 ns, or 79.9% of the 3.907 ns data delay. Clock skew is −0.036 ns and clock uncertainty is 0.056 ns.

The [100 lowest setup slacks](core-paths.tsv) span 26–125 ps. Six are below 50 ps, down from 61 in the [previous 100](../f2-250mhz-acceptance-2026-12-30/core-paths.tsv). The previous worst path from the head queue index to CSR read data is absent from this sample. Placement can change the ordering.

The TSV gives one path per endpoint, relative to `u_core` except for one UART source shown as `u_soc/u_uart`. To repeat the selection in the open checkpoint, run

```tcl
set clk [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]
report_timing -from $clk -to $clk -delay_type max -max_paths 100 -nworst 1 -path_type full_clock_expanded
```

## Diagnostics

The [fixed-clock checks](../../../fpga/scripts/check_fixed_reports.sh) found zero SoC timing diagnostics. The 35 no-clock pins, one pulse width clock warning and 11 DDR endpoints with constant clocks match the reviewed shell and interface baseline. Design rule checks found zero errors, 43 DSP pipeline warnings, one no-routable-loads warning and one floorplan advisory.

Clock crossing reports flag the same [reset and status signals](../../../fpga/cl_slop/design/cl_slop.sv) as before. Two critical CDC-10 findings cover combinational logic from reset outputs 0 and 5 to the core reset synchronizer. One CDC-6 warning covers the independently synchronized reset and memory-error indicators. Keep clocks fixed and MMCM lock stable during transfers.

## Implementation and hashes

Vivado 2025.2 build 6299465 targeted XCVU47P with [HDK 2.3.5](https://github.com/aws/aws-fpga/tree/c34f88e97eaf8a9b6ea7a3516ab65ee64690ab82), Small Shell `0x10212415` and clock recipes A1, B1, C0 and H0. Fresh synthesis, linking and optimization used `--mmcm-250 --timing-placement --no-vector --mmu --recipe-hbm H0`. A soft region covered X0Y9 through X3Y10 in SLR2. Placement used `ExtraTimingOpt -no_bufg_opt`, followed by physical optimization with `AggressiveFanoutOpt` then `AggressiveExplore`. Routing used `AggressiveExplore -tns_cleanup`. The first route passed without post-route optimization.

Git tree `4a4a108865ddb1f61aec977ead64a189f463a2ba`. The packaged checkpoint matches the route byte for byte.

| Artifact | SHA-256 |
|---|---|
| Source archive of `rtl` and `fpga` | `df2eb408a72675b09d5fb38c9d55f2d999b1e22b8802475e4fcddf23d70f4554` |
| Optimized HDK checkpoint | `f32ddab5be802ed92db4629146a663b32f40760250c29e73019399e00a023934` |
| Routing Tcl | `4067ef8fd42e5bc024090099ea7dad92a170e1e46798f659f265db6524c3fa17` |
| Qualification Tcl | `27321cb757e4f5b3788a545095f68fc64deb96f21c3f350a582ec747c6ae2388` |
| `2026_12_31-010034.SH_CL_routed.dcp` | `18e01cd8aef088ab46bce5020b48cb63f9d908ee454073de368aabc0c5635c55` |
| `2026_12_31-010034.Developer_CL.tar` | `c12e0478f3b7a41f3df5d184dcc686bc5a57960e6bd9b9a24b304518791131be` |
