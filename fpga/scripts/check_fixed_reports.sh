#!/usr/bin/env bash
# Vivado 2025.2, AWS Small Shell 0x10212415. No XDC exceptions are added.
set -euo pipefail
export LC_ALL=C
report=${1:?expected the full routed timing report}
here=$(cd "$(dirname "$0")" && pwd)
die() { echo "Fixed route rejected: $*" >&2; exit 1; }
# check_fixed_route.tcl verifies ROUTED_FULLY and ERRORS_IN_ROUTES.
# Vivado changes the header after post-route physical optimization.
state=
for f in "$report" "$report.cl" "$report.soc" "$report.skew"; do
  [[ -s $f ]] || die "missing $f"
  header=$(grep '^| Design State' "$f") || die "missing design state: $f"
  case "$header" in
    '| Design State      : Routed'|'| Design State      : Physopt postRoute') ;;
    *) die "unexpected design state: $f" ;;
  esac
  [[ -z $state || $header == "$state" ]] || die "mixed design states: $f"
  state=$header
  grep -Fq 'Vivado v.2025.2 (lin64) Build 6299465 ' "$f" || die "unknown Vivado version: $f"
  grep -Eq '^[|] Device +: xcvu47p-fsvh2892[[:space:]]*$' "$f" || die "wrong device: $f"
done
# Each digest includes every check and its details, including the precise
# pin names and multiplicities. Unknown IP, added pins and missing or
# incomplete data must fail. See docs/FPGA_F2.md for provenance.
# The global check_timing section ends before the numeric timing table.
digest=$(sed -n '/^1\. checking no_clock /,/^| Design Timing Summary/p' "$report" | sha256sum)
[[ ${digest%% *} == 9d46867ae22eb90e3a139dd7ed9b04d51d96d6011d49684b7375f97210165786 ]] ||
  die 'unrecognized full Shell timing diagnostics'
scope() {
  local actual
  grep -Fq "check_timing -verbose -cells [get_cells -quiet $2]" "$report.$1" || die "wrong $1 scope"
  actual=$(sed -n '/^1\. checking no_clock /,$p' "$report.$1" | sha256sum)
  [[ ${actual%% *} == "$3" ]] || die "unexpected $1 timing diagnostics"
}
scope cl WRAPPER/CL 952e1005848f8fa6e2c8ef2b34a35348ed86e8bb0bd5fbcce1ddebc4b41f0990
scope soc WRAPPER/CL/SLOP b22313e39f68701b46a498d16fddb2f067042de645b0bc0ac0920efb5065e2eb
awk '
  /VIOLATED/ { bad++ }
  /^Id:/ {
    if (pending || NF != 2 || $2 != ++details || details > constraints) bad++
    pending = 1
  }
  /^Slack / {
    if (!pending) bad++
    pending = 0
    if ($2 != "(MET)" || $4 !~ /^[0-9]+([.][0-9]+)?ns$/) bad++
    checked++
  }
  # Vivado lists all 43 constraints before printing the 43 detailed slacks.
  /^[0-9]+ +[0-9]+ +\[get_cells / { if ($1 != ++constraints) bad++ }
  END { if (bad || pending || constraints != 43 || details != constraints || checked != constraints) exit 1 }
' "$report.skew" || die 'missing or failing bus skew analysis'
echo "AWS Small Shell diagnostics match the reviewed baseline. Slopcore has zero timing check findings."
exec awk -f "$here/check_fixed_timing.awk" "$report"
