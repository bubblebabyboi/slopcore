# One Vivado 2025.2 run. vector_reports.sh supplies the four files in order.
function fail(reason) {
  print strategy "-v" vector ": " reason > "/dev/stderr"
  failed = 1
  exit 1
}
function number(x) { return x ~ /^-?[0-9]+([.][0-9]+)?$/ }
function count(x) { return x ~ /^[0-9]+$/ }

FILENAME ~ /vivado[.]log$/ {
  if ($1 == "ERROR:") fail("Vivado error")
  if ($1 == "F0_ROUTE" && ($0 != "F0_ROUTE complete" || ++complete > 1))
    fail("invalid route check")
  if ($1 == "F0_RESULT") {
    # Sv39 is the default. Accept one explicit enable beside SLOP_VECTOR.
    if (NF == 10 && ($6 == "SLOP_MMU=1" || $7 == "SLOP_MMU=1"))
      sub(/[[:space:]]SLOP_MMU=1[[:space:]]/, " ")
    if (++results > 1 || NF != 9 || $2 != "strategy=" strategy || $3 != "defines=SYNTHESIS" ||
        $4 != "SLOP_FPGA_TIMING" || $5 != "SLOP_VRF_OREG" || $6 != "SLOP_VECTOR=" vector ||
        $7 != "period=3.75" || !sub(/^wns=/, "", $8) || !number($8)) fail("unexpected F0_RESULT")
    wns = $8 + 0
    if (wns >= 3.75 || $9 != sprintf("fmax_est=%.1fMHz", 1000/(3.75-wns)))
      fail("inconsistent clock estimate")
  }
  if ($1 == "F0_REPORTS" && sub(/^failing_endpoints=/, "", $2)) {
    if (++reports > 1 || !count($2)) fail("invalid endpoint count")
    expected = $2 + 0
  }
  if ($1 == "F0_REPORTS" && $2 == "done") done++
  next
}

$2 == "Design" && $3 == "State" {
  if (++states[FILENAME] > 1) fail("duplicate design state")
  if ($0 ~ /^[|] Design State +: Routed$/) routed++
  else if ($0 ~ /^[|] Design State +: Physopt postRoute$/) post++
  else fail("invalid design state")
}
$2 == "Tool" && $3 == "Version" {
  if (++versions[FILENAME] > 1 || $6 != "v.2025.2") fail("unexpected tool version")
  version++
}

FILENAME ~ /impl_util_hier[.]rpt$/ {
  if ($2 == "Instance" && $4 == "Module") {
    if ($6 != "Total" || $7 != "LUTs" || $16 != "FFs" || $18 != "RAMB36" || $20 != "RAMB18")
      fail("unexpected utilization columns")
    header++
  }
  # Vivado indents children two spaces. Parenthesized rows describe a
  # module's own cells and cannot stand in for an instance or its child.
  col = index($0, $2)
  if (col <= core_col) core_col = 0
  if (col <= mmu_col) mmu_col = 0
  if ($2 == "u_core" && $4 == "slop_ooo_core") {
    if (++cores > 1 || !count($6) || !count($14) || !count($16) || !count($18))
      fail("invalid core utilization")
    core_col = col
    area = $6 " | " $14 " | " $16 " | " $18
  }
  if (core_col && col == core_col+2 && $2 ~ /^(g_mmu[.])?u_mmu$/ && $4 == "slop_mmu") {
    if (++mmus > 1 || !count($14) || !$14) fail("invalid MMU utilization")
    mmu_col = col
  }
  if (mmu_col && col == mmu_col+2 && $2 == "g_tlb2.u_tlb2" && $4 == "slop_tlb2") {
    if (++tlbs > 1 || !count($16) || !count($18) || $16+$18 == 0) fail("invalid TLB2 block RAM")
  }
  if ($4 == "slop_ooo_vec" && !vector) fail("unexpected scalar vector hierarchy")
  if ($4 == "slop_ooo_vec" && $2 !~ /^[(]/) {
    if (!core_col || col != core_col+2 || $2 !~ /^(g_vec[.])?u_vec$/ ||
        ++has_vec > 1 || !count($6) || !$6 || !count($14) || !$14)
      fail("invalid vector unit under u_core")
  }
  next
}

FILENAME ~ /impl_timing[.]rpt$/ {
  if ($1 == "WNS(ns)" && $2 == "TNS(ns)") summary = FNR + 2
  if (FNR == summary) {
    if (++timings > 1 || !number($1) || $1+0 != wns || !count($3) || $3+0 != expected)
      fail("timing summary disagrees with log")
  }
  if ($1 == "core_clock" && $2 ~ /^[{]/ && $4 == 3.75) clock_ok++
  next
}

# The Tcl report has one row per failing endpoint. A missing last field
# (no named nets) is represented by a trailing tab.
FNR == 1 {
  if ($0 != "slack\tlevels\tdatapath\tlogic\tnet\tstart_pin\tend_pin\tstart_group\tend_group\tthrough\tnets")
    fail("unexpected endpoint columns")
  endpoints++
  next
}
{
  if (split($0, p, "\t") != 11 || !number(p[1]) || p[1] >= 0 || !count(p[2]) ||
      !number(p[3]) || p[3] <= 0 || !number(p[5]) || !p[6] || !p[7] || seen[p[7]]++)
    fail("invalid or duplicate endpoint on line " FNR)
  if (!rows++ || p[1]+0 < worst) worst = p[1]+0
  n = split(p[10], through, ",")
  for (i = 1; i <= n; i++) {
    unit = through[i]
    sub(/^u_cpu\/(u_core\/)?/, "", unit)
    sub(/\/.*/, "", unit)
    if (!unit || (unit in slack && p[1]+0 >= slack[unit])) continue
    if (!(unit in slack)) order[++units] = unit
    slack[unit] = p[1]+0
    path[unit] = sprintf("%s | %d | %.1f%% | %s | %s", p[1], p[2], 100*p[5]/p[3], p[6], p[7])
  }
}
END {
  if (failed) exit 1
  if (version != 2 || !(routed == 2 || (post == 2 && complete && strategy == "closure")))
    fail("expected matching routed Vivado 2025.2 reports")
  if (!results || !reports || !timings || !clock_ok) fail("missing or invalid timing")
  if (!header || !cores || has_vec+0 != vector) fail("missing core or wrong vector hierarchy")
  if (!mmus || !tlbs) fail("missing MMU or second-level TLB under u_core")
  if (!endpoints || rows+0 != expected || (expected ? (!done || worst != wns) : wns < 0))
    fail("incomplete or inconsistent endpoint report")
  printf "| %s | %s | %s | %.3f | %.1f | %d |\n", strategy, vector, area, wns, 1000/(3.75-wns), expected
  for (i = 1; i <= units; i++)
    print "| " strategy " | " vector " | " order[i] " | " path[order[i]] " |"
}
