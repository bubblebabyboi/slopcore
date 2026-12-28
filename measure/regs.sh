#!/bin/bash
# regs.sh CORE.v LIST OUT: levels in front of each register of LIST ("TAG GLOB") alone
d=$(mktemp -d); x="synth_xilinx -family xcup -noiopad -noclkbuf -top slop_cpu -flatten"
s="read_verilog $1; scratchpad -set synth_xilinx.abc9.W 3000; scratchpad -set abc9.script \"+&scorr; &sweep; &if {W} {D}; &save; &st; &syn2; &if {W} {D} {R} -v; &save; &load; &mfs\"; $x -run begin:map_luts; rename -wire t:FD*; design -save all"
while read -r tag glob; do
  s+="; design -load all; select -set keep c:$glob t:FD* %i; select -set gone t:FD* t:RAMB* %u @keep %d; delete @gone; delete -output o:*; setattr -set keep 1 @keep; opt_clean -purge; setundef -undriven -expose; $x -run map_luts:; write_blif -param -cname $d/$tag.blif"
done < "$2"
yosys -q -p "$s" > $d/log 2>&1; echo "$2: rc $? $(grep -m1 ERROR $d/log | cut -c1-200)"
while read -r tag glob; do
  if [ -s $d/$tag.blif ] && grep -q "FD[RSCP]E" $d/$tag.blif; then
    echo "$(build/tools/ooo_levels $d/$tag.blif | head -1 | sed 's/.*: levels //; s/, block.*//') : $tag"; else echo "-- $tag"; fi
done < "$2" > "$3"; rm -rf $d
