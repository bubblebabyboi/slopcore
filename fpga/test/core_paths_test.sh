#!/usr/bin/env bash
# Synthetic core-clock paths. No Vivado, FPGA, device data or private logs.
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror fpga/f0/core_paths.cpp -o "$dir/report"
cd "$dir"
clk='[get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]'
top=WRAPPER/CL/SLOP/u_top
core=$top/u_soc/u_cpu/u_core
cell='(rising edge-triggered cell FDRE clocked by raw_clk {rise@0.000ns fall@2.000ns period=4.000ns})'
path() {
  cat <<EOF
Slack ($1) : ${2}ns (required time - arrival time)
  Source: ${6:-$core/u_a/q}/C
    $cell
  Destination: ${7:-$core/$3}/D
    $cell
  Path Group: raw_clk
  Path Type: Setup (Max at Slow Process Corner)
  Requirement: 4.000ns (raw_clk rise@4.000ns - raw_clk rise@0.000ns)
  Data Path Delay: 3.900ns (logic 0.900ns (23.077%) route 3.000ns (76.923%))
  Logic Levels: 1 (LUT4=1)
  (clock raw_clk rise edge) 0.000
  net (fo=9000, routed) 1.000 1.000
  ${6:-$core/u_a/q}/C
  net (fo=$5, routed) 2.000 3.000
  net (fo=1, routed) 1.000 4.000
  ${7:-$core/$3}/D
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
./report --period-ns 4.000 <sample | cmp - result
grep -q '3.750 ns estimates' result
sed '1,2d' result | cmp - /dev/fd/3 3<<'EOF'
u_a,u_b,2,-23,900,3000,1,7,273,1
u_a,u_c,1,300,900,3000,1,2,0,0
EOF

# The 3.750 ns worker uses the default path type, with 250 endpoints.
# A passing endpoint with less than 250 ps of slack must stay passing.
{
  echo "| Command : report_timing -from $clk -to $clk -max_paths 250 -nworst 1 -delay_type max -file route.core_paths.rpt"
  echo '| Design State : Physopt postRoute'
  echo 'Timing Report'
  path VIOLATED -0.023 u_dcache/fill0 4.023 7 "$top/u_bridge/rbuf_q_reg[2]"
  path MET 0.000 u_dcache/fill1 4.000 20 "$top/u_bridge/rbuf_q_reg[2]"
  path MET 0.020 u_dcache/fill2 3.980 11 "$top/g_l2.u_l2/valid_q_reg[2]"
  path MET 0.030 unused 3.970 5 "$top/u_soc/u_fabric/a_q" "$top/u_soc/u_cpu/u_icache/g_way[0].u_data/ram"
  path MET 0.040 unused 3.960 6 "$top/g_l2.u_l2/u_data/g_input.addr_reg[11]" "$top/g_l2.u_l2/u_data/mem_q_reg_uram_31"
  path MET 0.050 unused 3.950 8 "$top/u_soc/u_fabric/a_q" "$top/u_soc/u_plic/threshold_q_reg[0][1]"
  path VIOLATED -0.588 'irq_cause_reg[2]' 4.588 6 "$top/u_soc/u_clint/mtime_q_reg[25]"
  path VIOLATED -0.560 unused 4.560 8 "$top/u_soc/u_fabric/a_q_reg[40]" "$top/u_soc/u_uart/rx_tail_q_reg[2]"
  path VIOLATED -0.316 unused 4.316 9 "$top/u_soc/u_fabric/a_q_reg[24]" "$top/u_soc/u_rtc/offset_q_reg[63]"
  path VIOLATED -0.205 u_fetch/out_q_reg 4.205 12 WRAPPER/CL/SLOP/u_regs/cache_en_q_reg
  path VIOLATED -0.180 'u_fetch/ask_q_reg[0]' 4.180 10 WRAPPER/CL/SLOP/u_regs/cache_en_q_reg
  path VIOLATED -0.486 unused 4.486 18 "$core/u_dcache/side_q_reg[0]" "$top/u_soc/u_cpu/u_arb/open_q_reg[3]"
  path VIOLATED -0.309 unused 4.309 4 WRAPPER/CL/SLOP/u_regs/l2_en_q_reg "$top/g_l2.u_l2/r_addr_q_reg[17]_replica"
  path VIOLATED -0.244 unused 4.244 9 "$top/rtc_ns_q_reg[11]" "$top/u_soc/u_rtc/irq_pend_q_reg"
  path VIOLATED -0.334 unused 4.334 6 "$top/u_eng/bad_byte_q_reg[43]" "$top/u_eng/mism_q_reg[21]"
  for ((i = 14; i < 249; ++i)); do path MET 0.120 "u_b/reg$i" 3.880 42; done
} | sed -e 's/fall@2\.000ns/fall@1.875ns/g' -e 's/4\.000ns/3.750ns/g' \
        -e 's/edge) 4\.000/edge) 3.750 3.750 r/' >target
./report --period-ns 3.750 <target >result
grep -q '250 sampled endpoints at 3.750 ns' result
sed '1d' result | cmp - /dev/fd/3 3<<'EOF'
from,to,endpoints,worst_setup_ps,logic_ps,route_ps,levels,max_data_fanout,gap_ps,short_endpoints
soc.u_clint,u_core,1,-588,900,3000,1,6,588,1
soc.u_fabric,soc.u_uart,1,-560,900,3000,1,8,560,1
u_dcache,u_arb.open,1,-486,900,3000,1,18,486,1
u_eng.bad_byte,u_eng.mism,1,-334,900,3000,1,6,334,1
soc.u_fabric,soc.u_rtc,1,-316,900,3000,1,9,316,1
u_regs.l2_en,g_l2.u_l2,1,-309,900,3000,1,4,309,1
rtc_ns,soc.u_rtc,1,-244,900,3000,1,9,244,1
u_regs.cache_en,u_fetch,2,-205,900,3000,1,12,205,2
u_bridge,u_dcache,2,-23,900,3000,1,7,23,1
g_l2.u_l2,u_dcache,1,20,900,3000,1,11,0,0
soc.u_fabric,u_icache,1,30,900,3000,1,5,0,0
g_l2.u_l2,g_l2.u_l2,1,40,900,3000,1,6,0,0
soc.u_fabric,soc.u_plic,1,50,900,3000,1,8,0,0
u_a,u_b,235,120,900,3000,1,42,0,0
EOF

reject() {
  if ./report "$@" >result 2>error; then echo "accepted $* ${edit:-}" >&2; exit 1; fi
  test ! -s result
  grep -q '^core_paths line ' error
}
reject <target
reject --period-ns 3.750 <sample
reject --period-ns 3.750 extra <target
reject --period-ns 3.75 <target
reject --period-ns 3.333 <sample
reject --unknown <sample
for edit in 's/postRoute/postPlace/' 's/fall@1.875/fall@2.000/' '/Destination:/{n;s/period=3.750/period=4.000/;}' \
    's/edge) 3.750/edge) 4.000/' 's/3.750 r/4.000 r/' 's/rise@3.750/rise@4.000/' \
    's/u_bridge/u_bridge_extra/g' 's/g_l2.u_l2/g_l2.u_l2_other/g' 's/u_fabric/unrelated/g' 's/u_plic/u_plic_extra/g' \
    's/u_clint/u_clint_extra/g' 's@u_clint/mtime_q_reg\[25\]@u_clint@g' \
    's/u_uart/u_uart_extra/g' 's@u_fabric/a_q_reg\[40\]@u_clint/a_q_reg[40]@g' \
    's/u_rtc/u_rtc_extra/g' 's@u_rtc/offset_q_reg\[63\]@u_rtc@g' \
    's/cache_en_q_reg/cache_en_q_reg_extra/g' 's@cache_en_q_reg/C@cache_en_q_reg/D@g' \
    's@u_fetch/out_q_reg@u_decode/out_q_reg@g' 's@u_regs/@other_regs/@g' \
    's@WRAPPER/CL/SLOP/u_top/u_soc/u_cpu/u_core/u_b/reg14/D@WRAPPER/CL/SLOP/u_regs/cache_en_q_reg/C@g' \
    's@rtc_ns_q_reg\[11\]@rtc_ns_q_reg[64]@g' 's@rtc_ns_q_reg\[11\]/C@rtc_ns_q_reg[11]/D@g' \
    's@irq_pend_q_reg/D@irq_pend_q_reg/CE@g' 's@irq_pend_q_reg@alarm_run_q_reg@g' \
    's@u_soc/u_rtc/irq_pend_q_reg@u_soc/u_plic/irq_pend_q_reg@g' \
    's@bad_byte_q_reg\[43\]@bad_byte_q_reg[64]@g' 's@mism_q_reg\[21\]@mism_q_reg[32]@g' \
    's@mism_q_reg\[21\]/D@mism_q_reg[21]/CE@g' 's@u_eng/bad_byte_q_reg\[43\]@u_bridge/flag@g' \
    's@u_eng/mism_q_reg\[21\]@u_soc/u_fabric/count_q_reg[21]@g' \
    's@WRAPPER/CL/SLOP/u_top/u_soc/u_cpu/u_core/u_b/reg14/D@WRAPPER/CL/SLOP/u_top/rtc_ns_q_reg[63]/C@g' \
    's/l2_en_q_reg/l2_en_q_reg_extra/g' 's@l2_en_q_reg/C@l2_en_q_reg/D@g' \
    's@g_l2.u_l2/r_addr_q_reg@u_bridge/r_addr_q_reg@g' 's/l2_en_q_reg/cache_en_q_reg/g' \
    's@open_q_reg\[3\]@open_q_reg[4]@g' 's@open_q_reg\[3\]/D@open_q_reg[3]/CE@g' \
    's@u_dcache/side_q_reg@u_fetch/side_q_reg@g' 's@u_arb/open_q_reg@u_arb/owner_q_reg@g' \
    's@u_fabric/a_q_reg\[24\]@u_clint/a_q_reg[24]@g' 's@u_clint/mtime_q_reg@u_rtc/mtime_q_reg@g'; do
  sed "$edit" target >bad
  reject --period-ns 3.750 <bad
done
# shellcheck disable=SC2016  # $d deletes the final line in sed
for edit in '$d' '/required time 4/d' 's/max_paths 3/max_paths 4/' 's/reg1/reg0/g' \
    's/CORE_MMCM/other/g' 's/raw_clk/clk/g' 's/Setup/Hold/' 's/State : Routed/State : Placed/' \
    's/3.000ns/2.990ns/' 's/logic 0.900/logic nan/' 's/fo=7/fo=0/' 's/3.750/3.790/' \
    's/Requirement: 4/Requirement: 8/' 's@u_soc/u_cpu@other@g' '/net (fo=1,/d' 's/VIOLATED/MET/'; do
  sed "$edit" sample >bad
  reject <bad
done
echo 'Core setup report checks passed'
