#!/bin/bash
set -eu
y=${YOSYS:-yosys}
d=$1
mkdir -p "$d"
"$y" -V
for i in 64 128;do
 for style in auto block;do
  options=-uram
  if [[ $style == block ]];then options='';fi
  "$y" -Q -p "read_slang -D SYNTHESIS -D SLOP_FPGA_TIMING -D SLOP_VRF_OREG --top slop_sram_sp -G DEPTH=$((i*16)) -G READ_FIRST=0 rtl/core/slop_cache_pkg.sv rtl/core/slop_sram_sp.sv; synth_xilinx -family xcup $options -top slop_sram_sp -noiopad -noclkbuf" >"$d/i-$i-$style.log" 2>&1
  echo "I $i KiB, $style, one way"
  awk '/=== slop_sram_sp ===/{p=1;next} p && $1~/^[0-9]+$/ && $2~/^(RAM|URAM)/ {print $1,$2;exit}' "$d/i-$i-$style.log"
 done
done
for mb in 1 2 4;do
  lat=3; if [[ $mb == 1 ]];then lat=2;fi
  "$y" -Q -p "read_verilog -sv rtl/fpga/slop_l2_ram.sv; chparam -set WIDTH 512 -set LANES 64 -set LAT $lat -set DEPTH $((mb*16384)) slop_l2_ram; synth_xilinx -family xcup -uram -top slop_l2_ram -noiopad -noclkbuf" >"$d/l2-$mb.log" 2>&1
  echo "L2 $mb MiB, 512-bit data array"
  awk '/=== slop_l2_ram ===/{p=1;next} p && $1~/^[0-9]+$/ && $2~/^(RAM|URAM)/ {print $1,$2;exit}' "$d/l2-$mb.log"
done
