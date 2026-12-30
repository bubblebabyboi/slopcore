# Run in a fresh Vivado session before packaging either fixed clock.
if {[llength $argv] != 3} { error "expected checkpoint, profile and report" }
lassign $argv dcp profile report
source [file join $::env(CL_DIR) .. scripts fixed_clock.tcl]
if {[file exists $report]} { error "stale routed timing report: $report" }
open_checkpoint $dcp
if {![report_route_status -boolean_check ROUTED_FULLY] ||
    [report_route_status -boolean_check ERRORS_IN_ROUTES]} {
  error "checkpoint has incomplete or erroneous routes"
}
puts "Slopcore routed core period: [slop_check_fixed_clock $profile 1] ns"
report_timing_summary -delay_type min_max -check_timing_verbose -file $report

# A Small Shell DCP can contain fixed PCIe clock roots outside WRAPPER/CL.
# Re-check both levels separately on this same open design. Preserve every
# report without changing constraints or filtering vendor paths.
set in [open $report r]
set has_shell [expr {[string first "SL/UC_PCIE4_BRIDGE/" [read $in]] >= 0}]
close $in
if {$has_shell} {
  foreach {label name} {cl WRAPPER/CL soc WRAPPER/CL/SLOP} {
    set inst [get_cells -quiet $name]
    if {[llength $inst] != 1} {error "expected exactly one $name"}
    if {[file exists $report.$label]} {error "stale $label report"}
    check_timing -verbose -cells $inst -file $report.$label
  }
  if {[file exists $report.skew]} {error "stale skew report"}
  report_bus_skew -file $report.skew
}
