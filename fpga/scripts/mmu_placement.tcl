# #486, full AWS F2 Small Shell, post-opt and before place_design.
# Sourcing this file alone does nothing to the open design.
namespace eval slop_mmu {}

# Narrow the Vivado wildcard results to the requested sequential objects.
# Only the PPN bits are needed to find the shared TLB entry enables.
proc slop_mmu::registers {stem suffix} {
  set cells {}
  foreach cell [get_cells -quiet -hierarchical -filter "NAME =~ $stem* && IS_SEQUENTIAL == 1"] {
    set path [get_property NAME $cell]
    if {[string first $stem $path] == 0 &&
        [regexp $suffix [string range $path [string length $stem] end]]} {
      lappend cells $cell
    }
  }
  if {![llength $cells]} { error "no registers matched $stem" }
  return $cells
}

# Recover the driver-side segment even if a TLB2 output crosses hierarchy.
# FORCE_MAX_FANOUT is a physical site-pin limit. Screen candidates using
# logical loads first. Never target RAM outputs, global signals or clocks.
proc slop_mmu::drivers {nets scope} {
  set result {}
  set seen {}
  if {![llength $nets]} { return $result }
  foreach pin [get_pins -quiet -leaf -of_objects $nets -filter {DIRECTION == OUT}] {
    set cell [get_cells -quiet -of_objects $pin]
    if {[llength $cell] != 1} { continue }
    set cell [lindex $cell 0]
    if {[string first $scope/ [get_property NAME $cell]] != 0} { continue }
    if {![regexp {^(FD(CE|PE|RE|SE)?|LUT[1-6]|LUT6_2)$} [get_property REF_NAME $cell]]} { continue }
    set net [get_nets -quiet -of_objects $pin]
    if {[llength $net] != 1} { continue }
    set net [lindex $net 0]
    set name [get_property NAME $net]
    if {[dict exists $seen $name]} { continue }
    dict set seen $name 1
    if {[get_property DONT_TOUCH $cell] in {1 true TRUE} ||
        [get_property DONT_TOUCH $net] in {1 true TRUE}} { continue }
    set loads [get_pins -quiet -leaf -of_objects $net -filter {DIRECTION == IN}]
    if {[llength $loads] < 32} { continue }
    puts "Slopcore fanout candidate $name loads=[llength $loads]"
    lappend result $net
  }
  return $result
}

proc slop_mmu_placement {region {mode place}} {
  if {![regexp {^CLOCKREGION_X[0-3]Y(9|10)$} $region]} {
    error "choose one clock region inside X0Y9:X3Y10"
  }
  if {$mode ni {place fanout}} { error "expected place or fanout" }
  set parent [get_pblocks -quiet pb_slop_cpu]
  if {[llength $parent] != 1 || [llength [get_pblocks -quiet pb_slop_mmu]]} {
    error "expected the original CPU Pblock and no previous MMU experiment"
  }

  set core WRAPPER/CL/SLOP/u_top/u_soc/u_cpu/u_core
  set mmu $core/g_mmu.u_mmu
  set unit [get_cells -quiet $mmu]
  if {[llength $unit] != 1} { error "expected one Sv39 MMU" }
  # Keep the page request and page-walk interface close to the MMU.
  # Leave D-cache arrays, data paths and the load queue in the CPU region.
  set ask [slop_mmu::registers $core/u_mem/ask_q_reg {^\[[A-Za-z0-9_]+\](\[[0-9]+\])?$}]
  set side [slop_mmu::registers $core/u_dcache/side_q_reg {^\[[0-9]+\]$}]
  set targets {}
  if {$mode eq "fanout"} {
    set ppn [slop_mmu::registers $mmu/tlb_q_reg {^\[[0-9]+\]\[ppn\]\[[0-9]+\]$}]
    set enables [get_pins -quiet -of_objects $ppn -filter {REF_PIN_NAME == CE}]
    if {![llength $enables]} { error "no first-level TLB clock enables" }
    set ce [slop_mmu::drivers [get_nets -quiet -of_objects $enables] $mmu]
    set waits {}
    set stem $core/u_mem/page_ahead
    foreach net [get_nets -quiet -hierarchical -filter "NAME =~ $stem*"] {
      set path [get_property NAME $net]
      if {[string first $stem $path] == 0 &&
          [regexp {^(_o)?\[waits\](_repN(_[0-9]+)?)?$} [string range $path [string length $stem] end]]} {
        lappend waits $net
      }
    }
    set request [slop_mmu::drivers $waits $core/u_mem]
    lappend targets {*}$ce {*}$request
    if {![llength $targets]} { error "no eligible MMU or page request fanout targets" }
    puts "Slopcore eligible drivers: TLB enables=[llength $ce] page request=[llength $request]"
  }

  set pb [create_pblock pb_slop_mmu]
  set_property PARENT $parent $pb
  set_property IS_SOFT TRUE $pb
  resize_pblock $pb -add $region
  set members [list [lindex $unit 0]]
  lappend members {*}$ask {*}$side
  add_cells_to_pblock $pb $members
  if {[llength $targets]} { set_property FORCE_MAX_FANOUT 8 $targets }
  puts "Slopcore soft MMU $region ask=[llength $ask] side=[llength $side] fanout_targets=[llength $targets]"
  return $pb
}
