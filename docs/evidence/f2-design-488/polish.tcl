set_param general.maxThreads 4
open_checkpoint [lindex $argv 0]
set cc [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]
if {[llength $cc] != 1 || [get_property PERIOD $cc] != 3.750} {error "wrong core clock"}
proc diagnose {stage} {
  if {![report_route_status -boolean_check ROUTED_FULLY] || [report_route_status -boolean_check ERRORS_IN_ROUTES]} {error "Incomplete route"}
  report_timing_summary -delay_type min_max -file $stage.timing.rpt
  report_route_status -file $stage.status.rpt
  set late [get_timing_paths -max_paths 60000 -nworst 1 -slack_lesser_than 0 -delay_type max]
  set f [open $stage.fail.tsv w]
  foreach p $late {
    puts $f "[get_property SLACK $p]\t[get_property STARTPOINT_PIN $p]\t[get_property ENDPOINT_PIN $p]\t[get_property LOGIC_LEVELS $p]"
  }
  close $f
  set w [get_property SLACK [get_timing_paths -delay_type max -max_paths 1]]
  set h [get_property SLACK [get_timing_paths -delay_type min -max_paths 1]]
  puts "SLOP_FINISH $stage WNS=$w WHS=$h fail=[llength $late]"
  return [expr {$w>=0 && $h>=0}]
}
diagnose reopen
foreach {stage directive} {aggressive AggressiveExplore hold ExploreWithHoldFix final AggressiveExplore} {
  phys_opt_design -directive $directive
  if {[diagnose $stage]} {
    write_checkpoint pass.dcp
    break
  }
}
