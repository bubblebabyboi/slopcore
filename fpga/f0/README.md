# Vector timing comparison (#430)

From the repository root, print the four Vivado 2025.2 commands and their
source checks. This step is offline.

```sh
mkdir -p build
bash fpga/f0/vector_reports.sh --plan > build/plan.sh
cat build/plan.sh
```

Only after the owner approves AWS costs, run `bash build/plan.sh build/clock-430`
on the Vivado host from a clean checkout. It builds the SoC alone at 3.75 ns,
with `SLOP_VECTOR=0` and `1`, each with normal (`iter`) and high (`closure`)
effort. The output directory must be new. Each run records the Git commit
after Vivado succeeds and the source check passes.

To check saved reports offline, keep each run's directory (`iter-v0`,
`iter-v1`, `closure-v0`, `closure-v1`) with its `commit`, `vivado.log`,
`impl_timing.rpt`, `impl_util_hier.rpt` and `impl_fail_endpoints.tsv`.

```sh
bash fpga/f0/vector_reports.sh build/clock-430
```

The checker prints Markdown only after all four reports agree with their
settings and share one commit. MHz is estimated from routed setup slack.
The difference table subtracts the scalar run from its vector counterpart
at each effort. A positive LUT count means the vector build is larger.
One pair per effort cannot distinguish a small clock change from placement
variation.

The plan wraps the checkout's existing Tcl script and requires a complete
route without routing errors. Vivado 2025.2 can label both reports
`Physopt postRoute` after the final optimization in `closure`. Only the
new plan's `F0_ROUTE complete` log line permits that state. Existing
`Routed` reports still work. To use the earlier scalar snapshot, save the
plan from this revision and run it in the clean checkout under comparison.

Area is for `u_cpu/u_core`. Each reported unit gets the worst failing path
that lists it in the TSV's `through` column. Wiring is the net delay divided
by total datapath delay. The TSV has just one setup path per failing endpoint.
Passing paths and other paths to the same endpoint need separate inspection.

Before closing #430, inspect the routed checkpoints for the slowest paths
of units missing from the table and for any vector-only registers left in
the vector-off design. The vector check looks for `slop_ooo_vec`. For both
vector settings the checker requires an MMU with registers under `u_core`
and a second-level TLB with block RAM under that MMU. Keep Sv39 enabled
for clock tuning (#149). The default and an explicit `SLOP_MMU=1` are
accepted. A physical-only result cannot qualify.
Report the comparison in #430 and #424 and the vector-off paths in #150.

## Two-lane target for #149

After the 3.75 ns comparison, use a new directory for the 3.103 ns
constraint (rounded down from 512/165 ns). Run only on a Vivado host
with any compute expenses approved.

```sh
vivado -mode batch -source fpga/f0/f0_ooc.tcl -tclargs build/f0-322-v0 3.103 SLOP_VECTOR=0
```

Record the commit, vector setting, strategy, worst setup and hold slack,
total violations and utilization. This times the SoC alone. The
[fixed MMCM profile](../../docs/FPGA_F2.md#experimental-322265625-mhz-core-clock-149)
also needs a routed Shell build and a board check.
