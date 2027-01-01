# 250 MHz on AWS F2 with a 128 KiB L1 data cache

Vivado 2025.2 reopened the routed AWS F2 Small Shell at a 4.000 ns core period. All 270,244 routable nets were fully routed, with zero routing errors. The design meets 250 MHz at the precision shown in the report. **There is no demonstrated margin above 250 MHz.**

| Check | Minimum slack | Failing endpoints | Endpoints checked |
|---|---:|---:|---:|
| Setup | 0 ps | 0 | 399,852 |
| Hold | 0 ps | 0 | 398,828 |
| Pulse width | 0 ps | 0 | 143,571 |

All 43 bus skew checks passed. The DDR4 minimum skew margin was +307 ps. All 42 selected write address and data destinations on the host interface were in SLR2.

## Where the last 17 ps went

The [hardware source](https://github.com/bubblebabyboi/slopcore/commit/f79d7c6629b566ab6571833fe3d335692de27ca0) keeps two scalar lanes, Sv39 and both translation caches. The design uses 64 KiB for L1 instructions, 128 KiB for L1 data and 4 MiB for L2. The trials started from the same synthesized design. Physical optimization changed cell placement and routing while keeping the pipeline depth, cache geometry, clock and timing exceptions fixed.

The floorplan requested clock regions X0Y9 through X3Y10 for the core and X1Y9 through X2Y10 for fetch and the instruction cache. Placement used `ExtraTimingOpt`. The pre-route passes were `AggressiveFanoutOpt` and `AggressiveExplore`. The router used `AggressiveExplore` with total negative slack cleanup.

| Implementation step | Setup slack | Failing setup endpoints |
|---|---:|---:|
| Initial route | −17 ps | 182 |
| Post-route `AggressiveExplore` | −8 ps | 77 |
| Reopen that checkpoint | −15 ps | 79 |
| `ExploreWithHoldFix` | −9 ps | 10 |
| `AggressiveExplore` | 0 ps | 0 |
| Preserve routing, save and reopen | 0 ps | 0 |

The initial save and reopen gave different margins, so the final check repeated the timing analysis in a fresh Vivado session. The intermediate pass lacked a DDR4 minimum skew result. Running `route_design -preserve` brought the design back to the routed state and restored that check. Only the final checkpoint qualified.

## Tightest core paths

Three of the [100 lowest setup margins](core-paths.tsv) display 0 ps. Two go from the second-level translation buffer RAM to first-level translation entry enables. The third runs from the memory request wait flag to the MMU physical address register. The first path spends 2.536 ns in routing and 1.004 ns in logic, with −0.345 ns clock skew.

These paths span 0 to 15 ps of slack. Of the 100 paths, 59 have less than 10 ps, 32 touch the MMU, 20 touch the data cache and seven touch L2. Categories can overlap. Routing accounts for 79.7% of the total data path delay across this sample. The file gives one path per endpoint relative to `WRAPPER/CL/SLOP/u_top`. To repeat the selection on the open checkpoint, run

```tcl
set clk [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]
report_timing -from $clk -to $clk -delay_type max -max_paths 100 -nworst 1 -path_type full_clock_expanded
```

## Routed resources

Each row includes its children. The two L1 data arrays use RAMB36E2 primitives. The instruction cache uses two per way across eight ways. The data cache uses four per bank across eight banks. L2 data uses UltraRAM.

| Scope | LUTs | Flip-flops | RAMB36 | RAMB18 | UltraRAM | DSP |
|---|---:|---:|---:|---:|---:|---:|
| Customer logic | 111,278 | 115,832 | 187 | 19 | 128 | 24 |
| SoC wrapper | 61,627 | 35,340 | 121 | 16 | 128 | 21 |
| CPU | 53,612 | 28,121 | 79 | 16 | 0 | 21 |
| Instruction cache | 1,613 | 610 | 16 | 0 | 0 | 0 |
| Data cache | 7,347 | 2,608 | 32 | 0 | 0 | 0 |
| L2 | 3,002 | 3,101 | 42 | 0 | 128 | 0 |

Compared with the [32 KiB data cache release](../f2-250mhz-db4b6aa0/timing.md), customer logic used 1,904 more LUTs, 24 more RAMB36 blocks and 207 fewer flip-flops. This comparison includes changes to control logic and placement.

## Checks and identity

The clock crossing signatures match the preceding release. Two critical CDC-10 findings remain on the reset paths and one CDC-6 warning remains on synchronized status bits. See the [reset review](../f2-250mhz-db4b6aa0/timing.md#reset-crossings). Keep the clock fixed during operation. These checks do not establish behavior if the MMCM loses lock during a transfer. The design rule check lists 56 findings. Two DSP input warnings disappeared and no new findings appeared.

The [final proof change](https://github.com/bubblebabyboi/slopcore/commit/5dd76339e23d2147d595e2b51afcf01d513c431c) changed only `tb/formal/run.cpp`. All 153 RTL and FPGA source files match the routed version.

| File | SHA-256 |
|---|---|
| Developer CL archive | `48c8563e867abfc0a405a442ab314baa612882ecd26e3ccfc40847ef00dc5da2` |
| Routed checkpoint | `624a792bedcfe16a0431f1ca2a1c21833f962f69eabf16d7f225cfa7a150165f` |
