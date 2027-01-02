# After routing a 3.750 ns F2 Shell design, set cc to the core clock as shown in focus.md.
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
proc slop_probe {label src dst} {
  set from [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE == 1 && NAME =~ $src"]
  set to [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE == 1 && NAME =~ $dst"]
  if {![llength $from] || ![llength $to]} {error "empty path group $label"}
  slop_save_paths probe.$label.tsv [get_timing_paths -quiet -delay_type max -from $from -to $to -nworst 1 -max_paths 10000]
}
set cltop WRAPPER/CL/SLOP/u_top
set uc $cltop/u_soc/u_cpu/u_core
foreach {name src dst} [list \
    state $uc/u_pages/pa_q_reg* $uc/u_head/FSM_onehot_state_q_reg* \
    reply $uc/u_pages/pa_q_reg* $uc/u_head/* \
    refill $uc/g_mmu.u_mmu/g_tlb2.u_tlb2/* $uc/g_mmu.u_mmu/tlb_q_reg* \
    ingress $uc/u_dcache/* $cltop/g_l2.u_l2/lbuf_q_reg*] {
  if {[catch {slop_probe $name $src $dst} msg]} {puts "PROBE issue $name $msg"}
}
if {[catch {
  if {[llength $cc] != 1} {error "missing raw_clk"}
  slop_save_paths probe.budget.tsv [get_timing_paths -from $cc -to $cc -delay_type max -nworst 1 -max_paths 250000 -slack_lesser_than 0.648]
} msg]} {puts "PROBE issue budget $msg"}
