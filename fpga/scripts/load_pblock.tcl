# Optional placement experiment for #488. Source this after creating the
# soft core region from the 250 MHz route and before place_design.
# A call constrains only register placement. It does not touch timing.
proc slop_load_pblock {region} {
  if {![regexp {^CLOCKREGION_X[0-3]Y(9|10)$} $region]} {
    error "choose one clock region inside X0Y9:X3Y10"
  }
  set parent [get_pblocks -quiet pb_slop_cpu]
  set name pb_slop_load
  if {[llength $parent] != 1 || [llength [get_pblocks -quiet $name]]} {
    error "expected the original CPU Pblock and no previous experiment"
  }

  # Do not include cache data RAM, adjacent queues or similarly named
  # modules. Refuse to proceed if synthesis has renamed either bank.
  set core WRAPPER/CL/SLOP/u_top/u_soc/u_cpu/u_core
  set cells {}
  foreach {prefix suffix} {
    u_dcache/m2_tags_q_reg {^\[[0-9]+\]\[tag\]\[[0-9]+\]$}
    u_mem/u_queue/data_valid_q_reg {^\[[0-9]+\]$}
  } {
    set stem $core/$prefix
    set count 0
    foreach c [get_cells -quiet -hierarchical -filter "NAME =~ $stem* && IS_SEQUENTIAL == 1"] {
      set path [get_property NAME $c]
      if {[string first $stem $path] != 0} { continue }
      if {![regexp $suffix [string range $path [string length $stem] end]]} { continue }
      lappend cells $c
      incr count
    }
    if {!$count} { error "no registers matched $prefix" }
    puts "Slopcore placement candidate $prefix $count registers"
  }
  set pb [create_pblock $name]
  set_property PARENT $parent $pb
  set_property IS_SOFT TRUE $pb
  resize_pblock $pb -add $region
  add_cells_to_pblock $pb $cells
  return $pb
}
