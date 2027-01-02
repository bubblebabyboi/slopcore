# tclsh fpga/test/mmu_placement_test.tcl from the repository root.
# Replay endpoint names from the released 250 MHz design. The fanout
# candidates and their connectivity below are a deliberately small mock.
set core WRAPPER/CL/SLOP/u_top/u_soc/u_cpu/u_core
set mmu $core/g_mmu.u_mmu
set f [open docs/evidence/f2-250mhz-f79d7c66/core-paths.tsv]
gets $f
while {[gets $f line] >= 0} {
  foreach pin [lrange [split $line "\t"] 1 2] {
    lappend endpoints WRAPPER/CL/SLOP/u_top/[file dirname $pin]
  }
}
close $f
set ask $core/u_mem/ask_q_reg\[waits\]
set side $core/u_dcache/side_q_reg\[2\]
set ppn $mmu/tlb_q_reg\[9\]\[ppn\]\[40\]
set cells [lsort -unique $endpoints]
lappend cells $ask/extra $side/extra $ppn/extra $core/u_mem/ask_q_reg_dup
set waits $core/u_mem/page_ahead\[waits\]
set blocks pb_slop_cpu
set writes {}
set present 1
set ce {enable enable ram global protected small}
set count(enable) 98
set count(small) 31
set count($waits) 37
proc get_pblocks {quiet name} { if {$name in $::blocks} { return $name } }
proc create_pblock {name} { lappend ::blocks $name; return $name }
proc set_property {args} { lappend ::writes $args }
proc add_cells_to_pblock {pb members} { set ::members $members }
proc resize_pblock {pb add region} { set ::region $region }
proc get_cells {quiet op args} {
  if {$op eq "-hierarchical"} { return $::cells }
  if {$op eq $::mmu && $::present} { return $::mmu }
  if {$op eq "-of_objects"} { return [list [file dirname [lindex $args 0]]] }
}
proc get_property {key obj} {
  switch -- $key {
    NAME { return $obj }
    DONT_TOUCH { return [expr {$obj eq "protected"}] }
    REF_NAME {
      if {[file tail $obj] eq "ram"} { return RAMB18E2 }
      if {[file tail $obj] eq "page"} { return FDRE }
      return LUT6
    }
    default { error "unexpected property $key" }
  }
}
proc get_pins {args} {
  set objs [lindex $args [expr {[lsearch -exact $args -of_objects]+1}]]
  switch -- [lindex $args end] {
    {REF_PIN_NAME == CE} {
      if {$::ppn ni $objs || "$::ppn/extra" in $objs} { error "bad TLB selector" }
      return pinCE
    }
    {DIRECTION == OUT} {
      set pins {}
      foreach net $objs {
        if {$net eq "global"} { lappend pins top/global/O } elseif {$net eq $::waits} {
          lappend pins $::core/u_mem/page/Q
        } else { lappend pins $::mmu/$net/O }
      }
      return $pins
    }
    {DIRECTION == IN} { return [lrepeat $::count($objs) load] }
    default { error "unexpected pin selection $args" }
  }
}
proc get_nets {quiet op args} {
  if {$op eq "-hierarchical"} { return [list $::waits $::waits/extra $::core/u_mem/page_ahead] }
  set pin [lindex $args 0]
  if {$pin eq "pinCE"} { return $::ce }
  if {[file tail $pin] eq "Q"} { return [list $::waits] }
  return [file tail [file dirname $pin]]
}
proc reject {args} {
  if {![catch {slop_mmu_placement {*}$args}] || [llength $::writes] ||
      $::blocks ne "pb_slop_cpu"} { error "unsafe trial $args" }
}
source fpga/scripts/mmu_placement.tcl
reject CLOCKREGION_X4Y9
reject CLOCKREGION_X1Y9 typo
set present 0
reject CLOCKREGION_X1Y9
set present 1
set count(enable) 16
set count($waits) 16
reject CLOCKREGION_X2Y10 fanout
set count(enable) 98
set count($waits) 37
foreach mode {place fanout} {
  set blocks pb_slop_cpu
  set writes {}
  set pb [slop_mmu_placement CLOCKREGION_X2Y10 $mode]
  set expected {{PARENT pb_slop_cpu pb_slop_mmu} {IS_SOFT TRUE pb_slop_mmu}}
  if {$mode eq "fanout"} { lappend expected [list FORCE_MAX_FANOUT 8 [list enable $waits]] }
  if {$writes ne $expected || $pb ne "pb_slop_mmu" || $region ne "CLOCKREGION_X2Y10" ||
      $mmu ni $members || $ask ni $members || $side ni $members ||
      "$ask/extra" in $members || "$side/extra" in $members || $ppn in $members} {
    error "bad $mode selection: $writes $members"
  }
  if {![catch {slop_mmu_placement CLOCKREGION_X2Y10}]} { error "trial applied twice" }
}
puts "mmu_placement_test: passed"
