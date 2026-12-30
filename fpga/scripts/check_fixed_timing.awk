# Vivado Design Timing Summary. Require complete setup, hold and pulse
# width rows, even if the HDK did not mark the checkpoint VIOLATED.
/All user specified timing constraints are met[.]/ { met++ }
/Timing constraints are not met|Timing constraints are NOT met/ { failed++ }
$2 == "checking" && ($3 == "no_clock" || $3 == "unconstrained_internal_endpoints") {
  seen[$3]++
  # check_fixed_reports.sh verifies the complete, byte-exact vendor
  # diagnostics and the two scoped reports before selecting this case.
  expected = "(0)"
  if (verified_small_shell) expected = ($3 == "no_clock" ? "(35)" : "(11)")
  if ($4 != expected) failed++
}
$1 == "WNS(ns)" && /WHS\(ns\)/ && /WPWS\(ns\)/ { header++; row = NR + 2; next }
NR == row {
  if (NF != 12) exit 1
  for (i = 1; i <= 9; i += 4) {
    if ($i !~ /^[0-9]+([.][0-9]+)?$/ || $(i+1) !~ /^0([.]0+)?$/ ||
        $(i+2) != "0" || $(i+3) !~ /^[1-9][0-9]*$/) exit 1
  }
  slack = "WNS " $1 " ns, WHS " $5 " ns, WPWS " $9 " ns"
  checked++
}
END {
  if (!seen["no_clock"] || !seen["unconstrained_internal_endpoints"]) exit 1
  if (verified_small_shell && (seen["no_clock"] != 2 || seen["unconstrained_internal_endpoints"] != 2)) exit 1
  if (header != 1 || checked != 1 || met != 1 || failed) exit 1
  print "Slopcore Shell timing passed: " slack
}
