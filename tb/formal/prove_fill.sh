#!/usr/bin/env bash
# From the repository root: bash tb/formal/prove_fill.sh deps/oss-cad-suite
set -euo pipefail
yosys=$1/bin/yosys
out=build/formal/ooo_fill
mkdir -p "$out"

check() {
  local name=$1 sets=$2 ways=$3 part=$4
  local cache=rtl/ooo/slop_ooo_dcache.sv verdict=-verify log=$out/$name.log
  if [[ $# == 5 ]]; then
    sed "$5" "$cache" > "$out/$name.sv"
    if cmp -s "$cache" "$out/$name.sv"; then echo "Missing mutation $name" >&2; exit 1; fi
    cache=$out/$name.sv
    verdict=-falsify
  fi
  # One step from arbitrary state proves the transition. Keep the actual
  # write-enable decode and both consumers, including the final SWAP.
  cat > "$out/$name.ys" <<YS
read_slang -Wno-unconnected-input-port -Wno-unconnected-output-port -D SYNTHESIS --top fv_ooo_fill -G SETS=$sets -G WAYS=$ways -G PART=$part rtl/core/slop_cache_pkg.sv rtl/ooo/slop_ooo_pkg.sv $cache tb/formal/fv_ooo_fill.sv
select -set free w:dut.line_q w:dut.count_q w:dut.way_q w:dut.have_q w:dut.joined_q w:dut.w_at_q w:dut.w_data_q w:dut.cleans_q w:dut.come_at
select -assert-count 9 @free
cutpoint @free
setundef -undriven -anyseq
prep -top fv_ooo_fill
cutpoint t:\$mem_v2
async2sync
opt -full
sat $verdict -seq 2 -prove-skip 1 -prove ok 1 -timeout 60
YS
  "$yosys" -q -l "$log" "$out/$name.ys" || { tail -20 "$log"; exit 1; }
  echo "ok $name $verdict"
}

check small   2 2 2
check medium  4 4 3
check full   64 8 8
check banked 256 8 8

check stale  64 8 8 's/beat_we_q\[come_at\] ? beat_q : //'
check swap   64 8 8 '/\.wdata_i/s/ \&\& !beat_we_q\[r\]//'
check lost   64 8 8 's/saved_q\[r\] <= beat_q/saved_q[r] <= ~beat_q/'
check store  64 8 8 's/ \&\& !have_q\[count_q\]//'
