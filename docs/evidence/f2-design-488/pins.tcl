set_param general.maxThreads 4
open_checkpoint [lindex $argv 0]
set cc [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]
if {[llength $cc] != 1 || [get_property PERIOD $cc] != 3.750} {error "wrong core clock"}

# Read-only measurements, after checkpoint creation and all normal reports.
proc slop_save_paths {file paths} {
  set chan [open $file.tmp w]
  foreach p $paths {
    puts $chan "[get_property SLACK $p]\t[get_property STARTPOINT_PIN $p]\t[get_property ENDPOINT_PIN $p]\t[get_property LOGIC_LEVELS $p]"
  }
  close $chan
  file rename -force $file.tmp $file
  puts "PROBE $file [llength $paths]"
}
set cltop WRAPPER/CL/SLOP/u_top
set uc $cltop/u_soc/u_cpu/u_core
set mmu $uc/g_mmu.u_mmu
# Post-checkpoint destination counts for three repeated control paths.
proc pin_group {tag pattern} {
  global cc
  set to [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE == 1 && NAME =~ $pattern"]
  if {![llength $to]} {error "empty cells for $tag"}
  slop_save_paths probe.$tag.tsv [get_timing_paths -from $cc -to $to -delay_type max -nworst 1 -max_paths 20000]
  report_timing -from $cc -to $to -delay_type max -nworst 1 -max_paths 5 -file probe.$tag.rpt
}
foreach {tag pattern} [list buffer $cltop/g_l2.u_l2/lbuf_q_reg* \
    operand $uc/u_exec/g_opnd*opnd_q_reg* \
    outpa $mmu/g_dreg.mt_q_reg* \
    request $uc/u_mem/ask_q_reg* \
    reserve-all $uc/u_head/u_amo/res_pa_q_reg*] {
  if {[catch {pin_group $tag $pattern} message]} {puts "PROBE issue $tag $message"}
}
foreach {tag pattern} [list shifted $cltop/g_l2.u_l2/shift_q_reg* \
    busy $uc/u_mem/ahead_busy_q_reg*] {
  if {[catch {pin_group $tag $pattern} message]} {puts "OPTIONAL $tag $message"}
}
