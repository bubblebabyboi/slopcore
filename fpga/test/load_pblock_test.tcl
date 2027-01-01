# Selection and command ordering only. No Vivado installation required.
source [file join [file dirname [info script]] .. scripts load_pblock.tcl]
set core WRAPPER/CL/SLOP/u_top/u_soc/u_cpu/u_core
set paths [list ${core}/u_dcache/m2_tags_q_reg\[6\]\[tag\]\[2\] \
    ${core}/u_mem/u_queue/data_valid_q_reg\[0\] ${core}/u_mem/u_queue/data_valid_q_reg\[6\]]
set noise [list ${core}/u_dcache/m2_tags_q_reg\[0\]\[valid\] \
    ${core}/u_mem/u_queue/data_valid_q_reg_old\[0\] other/[lindex $paths 0]]
proc get_pblocks {quiet name} {return [lsearch -all -inline -exact $::blocks $name]}
proc get_property {attr cell} {if {$attr ne "NAME"} {error $attr};return $cell}
proc get_cells {quiet hier flag filter} {
  if {[list $quiet $hier $flag] ne {-quiet -hierarchical -filter} ||
      ![regexp {^NAME =~ (.+)\* && IS_SEQUENTIAL == 1$} $filter -> stem]} {error $filter}
  return [lsearch -all -inline -glob [concat $::available $::noise] "$stem*"]
}
proc create_pblock {name} {lappend ::blocks $name;return $name}
proc set_property {key value block} {set ::prop($block,$key) $value}
proc resize_pblock {block flag region} {if {$flag ne "-add"} {error $flag};set ::size($block) $region}
proc add_cells_to_pblock {block cells} {set ::members($block) $cells}
proc reject {region why} {
  set before $::blocks
  if {![catch {slop_load_pblock $region} problem] || ![string match $why $problem] ||
      $before ne $::blocks} {error "expected rejection without mutation for $region"}
}
set blocks {}
set region CLOCKREGION_X1Y9
reject $region "expected*"
set blocks pb_slop_cpu
foreach bad {CLOCKREGION_X4Y9 CLOCKREGION_X1Y8 X1Y9 {CLOCKREGION_X1Y9;exit}} {
  reject $bad "choose*"
}
set available [lrange $paths 1 end]
reject $region "no registers matched u_dcache*"
set available [lrange $paths 0 0]
reject $region "no registers matched u_mem*"
set available $paths
set p [slop_load_pblock $region]
if {$prop($p,PARENT) ne "pb_slop_cpu" || $prop($p,IS_SOFT) ne "TRUE" ||
    $size($p) ne $region || $members($p) ne $paths} {error "unexpected Pblock"}
reject $region "expected*"
puts "Load Pblock selection checks passed"
