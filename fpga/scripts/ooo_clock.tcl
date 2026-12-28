# What clock do the hard circuits of the out-of-order core reach
# (#187)? Places and routes each of them alone (out of context) on the F2's
# FPGA and prints worst slack and size as a table.
#   vivado -mode batch -source fpga/scripts/ooo_clock.tcl \
#     -tclargs <out_dir> [period_ns] [size ...]
# Run from the repo root. The period is 3.333 ns (300 MHz) if none is
# given. The sizes are those of sim/Makefile (make -C sim ooo-list), all if
# none is given. The worst paths go to <out_dir>/<size>_timing.rpt.
set out    [lindex $argv 0]
set period [expr {[llength $argv] > 1 ? [lindex $argv 1] : 3.333}]
set wanted [lrange $argv 2 end]
if {$out eq ""} { error "usage: -tclargs <out_dir> ?period_ns? ?size ...?" }
# Part of the F2 Small Shell, the same as in fpga/f0/f0_ooc.tcl.
set part xcvu47p-fsvh2892-2-e
file mkdir $out
set_param general.maxThreads 8

set fh [open $out/clock.xdc w]
puts $fh "create_clock -name clk -period $period \[get_ports clk_i\]"
close $fh

# One number of the utilization report.
proc used {report what} {
  if {[regexp "\\| *$what\\*? *\\| *(\[0-9\]+)" $report -> n]} { return $n }
  return ?
}

# Returns a line of the table.
proc measure {size top params files} {
  global out period part
  create_project -in_memory -part $part
  read_verilog -sv $files
  read_xdc $out/clock.xdc
  set generics {}
  foreach p $params { lappend generics -generic $p }
  synth_design -top $top -part $part -mode out_of_context {*}$generics \
    -verilog_define SYNTHESIS -flatten_hierarchy rebuilt -directive PerformanceOptimized
  opt_design
  place_design
  phys_opt_design
  route_design
  report_timing -max_paths 10 -nworst 1 -file $out/${size}_timing.rpt
  # From register to register: ports have no constraint and do not count.
  set path  [get_timing_paths -max_paths 1 -nworst 1 -setup]
  set slack [get_property SLACK $path]
  set util  [report_utilization -return_string]
  return [format "%-10s %9.3f %7.0f %7s %8s %8s %10s" $size $slack \
    [expr {1000.0 / ($period - $slack)}] [get_property LOGIC_LEVELS $path] \
    [used $util "CLB LUTs"] [used $util "LUT as Memory"] [used $util "CLB Registers"]]
}

# Each line: size, top module, parameters, files.
set table [list [format "%-10s %9s %7s %7s %8s %8s %10s" \
  size slack_ns MHz levels LUTs as_RAM registers]]
foreach line [split [exec make -s -C sim ooo-list] \n] {
  set size [lindex $line 0]
  if {[llength $wanted] && $size ni $wanted} { continue }
  set params [lsearch -all -inline $line *=*]
  set files  [lsearch -all -inline $line *.sv]
  if {[catch { lappend table [measure $size [lindex $line 1] $params $files] } why]} {
    lappend table "$size failed: $why"
  }
  catch { close_project }
}
puts "OOO_CLOCK period=$period ns, part $part, placed and routed out of context"
puts [join $table \n]
set fh [open $out/table.txt w]
puts $fh [join $table \n]
close $fh
