# F2 MMU placement trial (#486)

In the [released 250 MHz core paths](../../docs/evidence/f2-250mhz-f79d7c66/core-paths.tsv),
the first path runs from TLB2 block RAM to a first-level TLB clock
enable. Its data delay includes 2.536 ns in routing and 1.004 ns in
logic. Page-request and page-walk control also appear near zero slack.
This trial tests whether shorter routes help at 3.750 ns with Sv39 on.
It leaves pipeline depth, cache sizes, clocks and constraints on timing
unchanged.

Use the linked full Small Shell design. For each run reopen the same
post-opt checkpoint and repeat the released CPU, front-end and OCL
placements. Before `place_design`, insert the following in the trial Tcl
with `base` set to the source tree.

```tcl
source [file join $base fpga scripts mmu_placement.tcl]
set pb_mmu [slop_mmu_placement CLOCKREGION_X2Y10]
report_utilization -pblocks $pb_mmu -file mmu_floorplan.rpt
```

Compare three runs with identical placement, physical optimization and
routing directives.

1. Keep the released placement as the control and omit the hook.
2. Run the snippet above. The soft child of `pb_slop_cpu` groups the MMU,
   memory request registers and D-cache page-walk control. Start in one
   central clock region and check resource use and spill after placement.
3. Append `fanout` inside the call, as in
   `slop_mmu_placement CLOCKREGION_X2Y10 fanout`. The hook screens TLB
   enable and page-ahead drivers for at least 32 logical loads and requests
   [FORCE_MAX_FANOUT](https://docs.amd.com/r/2025.2-English/ug912-vivado-properties/FORCE_MAX_FANOUT)
   of eight physical site pins per driver. The two counts have different
   units. Inspect the logged candidates, replicas and routed delays.

Compare setup and hold slack, total negative slack, failing endpoints and
resource counts after route. Retain the full shell route, CDC, bus skew
and timing checks. A passing selector test alone says nothing about
placement quality. Run it from the repository root with
`tclsh fpga/test/mmu_placement_test.tcl`.
