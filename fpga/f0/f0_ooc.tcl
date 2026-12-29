# FPGA F0 (#51): out-of-context Vivado synthesis + implementation of the
# whole SoC (slop_soc_top) for the AWS F2 part, to get real utilization
# and timing before any CL/Shell work.
#   vivado -mode batch -source fpga/f0/f0_ooc.tcl -tclargs <out_dir> [period_ns] [DEFINE ...]
# The SoC has the out-of-order core with the FPGA settings, as in the F2 image.
# Extra DEFINEs are passed to synthesis; SLOP_INORDER takes the reference core,
# SLOP_VECTOR=0 leaves the vector unit out, SLOP_VECTOR=1 puts it in.
# SLOP_MMU=0 removes address translation. The default is SLOP_MMU=1.
# F0_STRATEGY (environment, #53) picks the flow:
#   iter (default) - timing-driven synthesis (clock read before
#                    synth_design, PerformanceOptimized), default
#                    implementation directives;
#   base           - the flow of the #51/#53 baselines up to 2026-10-22:
#                    clock defined after synthesis, default directives;
#   closure        - iter synthesis, then ExploreWithRemap / ExtraTimingOpt
#                    (0.5 ns setup uncertainty while placing) /
#                    AggressiveExplore phys_opt and route, post-route
#                    phys_opt, and for the reference core a u_cpu pblock
#                    (CLOCKREGION_X1Y9:X3Y10).
# Run from the repo root. SRAMs use the behavioural models (no ASIC macro
# defines), so Vivado infers BRAM/LUTRAM.
set out    [lindex $argv 0]
set period [expr {[llength $argv] > 1 ? [lindex $argv 1] : 10.0}]
set defines [concat SYNTHESIS SLOP_FPGA_TIMING SLOP_VRF_OREG [lrange $argv 2 end]]
set mmu [lsearch -all -inline -regexp $defines {^SLOP_MMU(=|$)}]
if {[llength $mmu] && $mmu ni {SLOP_MMU=0 SLOP_MMU=1}} {
  error "give at most one of SLOP_MMU=0 and SLOP_MMU=1"
}
# Part of the F2 Small Shell, aws-fpga HDK v2.3.5 (shell 0x10212415).
set part   xcvu47p-fsvh2892-2-e
set strategy [expr {[info exists ::env(F0_STRATEGY)] ? $::env(F0_STRATEGY) : "iter"}]
if {$strategy ni {base iter closure}} { error "F0_STRATEGY must be base, iter or closure" }
file mkdir $out
set_param general.maxThreads 8

source fpga/scripts/rtl_files.tcl
read_verilog -sv [slop_rtl_files rtl]

if {$strategy eq "base"} {
  synth_design -top slop_soc_top -part $part -mode out_of_context \
    -include_dirs rtl/core -verilog_define $defines -flatten_hierarchy rebuilt
  create_clock -name core_clock -period $period [get_ports clk_i]
} else {
  set fh [open $out/clock.xdc w]
  puts $fh "create_clock -name core_clock -period $period \[get_ports clk_i\]"
  close $fh
  read_xdc $out/clock.xdc
  synth_design -top slop_soc_top -part $part -mode out_of_context \
    -include_dirs rtl/core -verilog_define $defines -flatten_hierarchy rebuilt \
    -directive PerformanceOptimized
}
report_utilization -file $out/synth_util.rpt
report_utilization -hierarchical -hierarchical_depth 4 -file $out/synth_util_hier.rpt
report_timing_summary -file $out/synth_timing.rpt
write_checkpoint -force $out/post_synth.dcp

if {$strategy eq "closure"} {
  if {"SLOP_INORDER" in $defines} {   ;# the region has the size of this core
    create_pblock pb_cpu
    add_cells_to_pblock [get_pblocks pb_cpu] [get_cells u_cpu]
    resize_pblock [get_pblocks pb_cpu] -add {CLOCKREGION_X1Y9:CLOCKREGION_X3Y10}
  }
  opt_design -directive ExploreWithRemap
  set_clock_uncertainty -setup 0.5 [get_clocks core_clock]
  place_design -directive ExtraTimingOpt
  phys_opt_design -directive AggressiveExplore
  set_clock_uncertainty -setup 0.0 [get_clocks core_clock]
  route_design -directive AggressiveExplore
  phys_opt_design -directive AggressiveExplore
} else {
  opt_design
  place_design
  phys_opt_design
  route_design
}
report_utilization -file $out/impl_util.rpt
report_utilization -hierarchical -hierarchical_depth 4 -file $out/impl_util_hier.rpt
report_timing_summary -max_paths 20 -file $out/impl_timing.rpt
report_timing -max_paths 30 -nworst 1 -unique_pins -sort_by group -file $out/impl_top_paths.rpt
report_drc -file $out/impl_drc.rpt
write_checkpoint -force $out/post_route.dcp
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "F0_RESULT strategy=$strategy defines=$defines period=$period wns=$wns fmax_est=[format %.1f [expr {1000.0 / ($period - $wns)}]]MHz"
# All failing endpoints, grouped (#53); also writes impl_logic_levels.rpt.
source fpga/f0/f0_timing_reports.tcl
