# #430. Reproduce the one failing path of the vector-off timing run.
# The pin names alone cannot be used as -of_objects arguments in Vivado.
# Run from the repo root with tclsh fpga/test/timing_test.tcl OUT.
set out [lindex $argv 0]
set start {u_cpu/u_core/u_mem/m2_q_reg[page][0]/C}
set end {u_cpu/u_core/u_exec/g_opnd[2].opnd_q_reg[2][14]/D}
proc get_timing_paths {args} { return path }
proc get_property {key object} {
  switch -- $key {
    SLACK { return -0.020 }
    LOGIC_LEVELS { return 9 }
    DATAPATH_DELAY { return 4.001 }
    DATAPATH_LOGIC_DELAY { return 0.825 }
    DATAPATH_NET_DELAY { return 3.176 }
    STARTPOINT_PIN { return $::start }
    ENDPOINT_PIN { return $::end }
    REF_PIN_NAME {
      if {$object ne "pin:$::end"} { error "expected the end pin object" }
      return D
    }
    PARENT { return u_cpu/u_core }
    default { error "unknown property $key" }
  }
}
proc get_pins {names} {
  set name [lindex $names 0]
  if {[llength $names] != 1 || ($name ne $::start && $name ne $::end)} {
    error "unexpected pin: $names"
  }
  return pin:$name
}
proc get_cells {option object} {
  if {$option ne "-of_objects"} { error "expected -of_objects" }
  if {$object eq "path"} { return cells }
  if {![string match pin:* $object]} { error "get_cells: -of_objects needs a pin object" }
  return [file dirname [string range $object 4 end]]
}
proc get_nets {args} { return {u_cpu/data u_cpu/data_n_0} }
proc report_timing {args} {}
proc report_design_analysis {args} {}

source fpga/f0/f0_timing_reports.tcl
set fh [open $out/impl_fail_endpoints.tsv]
set rows [split [string trimright [read $fh] "\n"] "\n"]
close $fh
set row [split [lindex $rows 1] "\t"]
if {[llength $rows] != 2 || [lrange $row 0 6] ne [list -0.020 9 4.001 0.825 3.176 $start $end] ||
    [lindex $row 8] ne {u_cpu/u_core/u_exec/g_opnd[2].opnd_q_reg/D} ||
    [lrange $row 9 end] ne {u_cpu/u_core u_cpu/data}} {
  error "unexpected endpoint table: $rows"
}
puts "timing_test: one failing endpoint reported"
