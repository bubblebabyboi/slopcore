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
