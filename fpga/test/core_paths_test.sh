#!/usr/bin/env bash
# Synthetic 250 MHz paths. No Vivado, FPGA, device data or private logs.
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror fpga/f0/core_paths.cpp -o "$dir/report"
cd "$dir"
clk='[get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]'
core=WRAPPER/CL/SLOP/u_top/u_soc/u_cpu/u_core
cell='(rising edge-triggered cell FDRE clocked by raw_clk {rise@0.000ns fall@2.000ns period=4.000ns})'
path() {
  cat <<EOF
Slack ($1) : ${2}ns (required time - arrival time)
  Source: $core/u_a/q/C
    $cell
  Destination: $core/$3/D
    $cell
  Path Group: raw_clk
  Path Type: Setup (Max at Slow Process Corner)
  Requirement: 4.000ns (raw_clk rise@4.000ns - raw_clk rise@0.000ns)
  Data Path Delay: 3.900ns (logic 0.900ns (23.077%) route 3.000ns (76.923%))
  Logic Levels: 1 (LUT4=1)
  (clock raw_clk rise edge) 0.000
  net (fo=9000, routed) 1.000 1.000
  $core/u_a/q/C
  net (fo=$5, routed) 2.000 3.000
  net (fo=1, routed) 1.000 4.000
  $core/$3/D
  (clock raw_clk rise edge) 4.000
  required time 4.000
  arrival time -$4
  ----------------
  slack $2
EOF
}
{
  echo "| Command : report_timing -from $clk -to $clk -max_paths 3 -nworst 1 -delay_type max -path_type full_clock_expanded"
  echo '| Design State : Routed'
  echo 'Timing Report'
  path MET 0.250 u_b/reg0 3.750 20
  path VIOLATED -0.023 u_b/reg1 4.023 7
  path MET 0.300 u_c/addr 3.700 2
} >sample
./report <sample >result
grep -q '3.750 ns estimates' result
sed '1,2d' result | cmp - /dev/fd/3 3<<'EOF'
u_a,u_b,2,-23,900,3000,1,7,273,1
u_a,u_c,1,300,900,3000,1,2,0,0
EOF
# shellcheck disable=SC2016  # $d deletes the final line in sed
for edit in '$d' '/required time 4/d' 's/max_paths 3/max_paths 4/' 's/reg1/reg0/g' \
    's/CORE_MMCM/other/g' 's/raw_clk/clk/g' 's/Setup/Hold/' 's/State : Routed/State : Placed/' \
    's/3.000ns/2.990ns/' 's/logic 0.900/logic nan/' 's/fo=7/fo=0/' 's/3.750/3.790/' \
    's/Requirement: 4/Requirement: 8/' 's@u_soc/u_cpu@other@g' '/net (fo=1,/d' 's/VIOLATED/MET/'; do
  sed "$edit" sample >bad
  if ./report <bad >result 2>error; then echo "accepted $edit" >&2; exit 1; fi
  test ! -s result
  grep -q '^core_paths line ' error
done
echo 'Core setup report checks passed'
