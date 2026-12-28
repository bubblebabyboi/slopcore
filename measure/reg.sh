#!/bin/bash
# reg.sh TAG GLOB: levels in front of this register alone, from /tmp/core.il
x="synth_xilinx -family xcup -noiopad -noclkbuf -top slop_cpu -flatten"
yosys -q -p "read_rtlil /tmp/core.il; scratchpad -set synth_xilinx.abc9.W 3000; scratchpad -set abc9.script \"+&scorr; &sweep; &if {W} {D}; &save; &st; &syn2; &if {W} {D} {R} -v; &save; &load; &mfs\"; select -assert-min 1 c:$2 t:FD* %i; select -set keep c:$2 t:FD* %i; select -set gone t:FD* t:RAMB* %u @keep %d; delete @gone; delete -output o:*; setattr -set keep 1 @keep; opt_clean -purge; setundef -undriven -expose; $x -run map_luts:; write_blif -param -cname /tmp/$1.blif" > /tmp/$1.log 2>&1 || { echo "-- $1 $(grep -m1 ERROR /tmp/$1.log | cut -c1-90)"; exit 0; }
echo "$(build/tools/ooo_levels /tmp/$1.blif | head -1 | sed 's/.*: levels //; s/, block.*//') : $1"; rm -f /tmp/$1.blif
