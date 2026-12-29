# The RTL of slop_soc_top with both cores, for the scripts that run in Vivado:
# the list of the chip flows, then the out-of-order core. Packages come first.
# slop_cpu has the out-of-order core, or with SLOP_INORDER the reference core.
proc slop_rtl_files {rtl_dir} {
  set fh [open $rtl_dir/slop_soc_files.mk]; set mk [read $fh]; close $fh
  set files {}
  foreach f [regexp -all -inline {[a-z0-9_]+/[a-z0-9_]+\.sv} $mk] { lappend files $rtl_dir/$f }
  lappend files $rtl_dir/ooo/slop_ooo_pkg.sv
  foreach f [lsort [glob $rtl_dir/ooo/*.sv]] {
    # ..._top.sv is for tests and measurements of one block.
    if {![regexp {_(pkg|top)\.sv$} $f]} { lappend files $f }
  }
  return $files
}
