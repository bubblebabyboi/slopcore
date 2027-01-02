# Rounded OCL kHz, nominal timer Hz and exact period in ns. The same
# derived clock is required after synthesis and after Shell routing.
proc slop_fixed_clock {profile} {
  switch -- $profile {
    250 { return [list 250000 250000000 4.000] }
    254 { return [list 254605 254605263 [expr {1520.0 / 387.0}]] }
    266 { return [list 266667 266666667 3.750] }
    300 { return [list 300000 300000000 [expr {10.0 / 3.0}]] }
    322 { return [list 322266 322265625 [expr {512.0 / 165.0}]] }
    default { error "unknown fixed core clock profile: $profile" }
  }
}

proc slop_check_fixed_clock {profile {routed 0}} {
  set expected [lindex [slop_fixed_clock $profile] 2]
  set out_pin [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]
  if {[llength $out_pin] != 1} { error "cannot identify the core clock buffer" }
  set core_clock [get_clocks -of_objects $out_pin]
  if {[llength $core_clock] != 1} { error "expected one derived core clock" }
  set period [get_property PERIOD $core_clock]
  if {![regexp {^[0-9]+([.][0-9]+)?$} $period] || abs($period - $expected) > 0.001} {
    error "unexpected core period: $period ns"
  }
  if {$routed} {
    foreach kind {max min} {
      set path [get_timing_paths -from $core_clock -to $core_clock -delay_type $kind -max_paths 1]
      if {[llength $path] != 1} { error "missing routed $kind path in the core domain" }
      set slack [get_property SLACK $path]
      if {![string is double -strict $slack] || !($slack >= 0 && $slack < Inf)} {
        error "invalid or negative routed $kind slack in the core domain: $slack"
      }
    }
  }
  return $period
}
