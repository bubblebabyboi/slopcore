#!/usr/bin/env bash
# Combinational equivalence for the head reply. No reset or reachability assumptions.
# From the repo root run bash tb/formal/prove_reply.sh /path/to/oss-cad-suite
set -euo pipefail
yosys=$1/bin/yosys
out=build/formal/ooo_reply
mkdir -p "$out"
check() {
  local name=$1 sets=$2 ways=$3 part=$4
  local cache=rtl/ooo/slop_ooo_dcache.sv verdict=-verify log=$out/$name.log
  if [[ $# == 5 ]]; then
    sed "$5" "$cache" >"$out/$name.sv"
    if cmp -s "$cache" "$out/$name.sv"; then echo "Missing mutation $name" >&2; exit 1; fi
    cache=$out/$name.sv
    verdict=-falsify
  fi
  cat >"$out/$name.ys" <<YS
read_slang -Wno-unconnected-input-port -Wno-unconnected-output-port -D SYNTHESIS --top fv_ooo_reply -G SETS=$sets -G WAYS=$ways -G PART=$part rtl/core/slop_cache_pkg.sv rtl/ooo/slop_ooo_pkg.sv $cache tb/formal/fv_ooo_reply.sv
select -set free w:dut.head_match w:dut.ahead_at_q w:dut.w_way_q w:dut.side_q w:dut.ready_q w:dut.tried_q w:dut.read_q w:dut.guess2_q w:dut.tags_move w:dut.stale w:dut.walker_q
select -assert-count 11 @free
cutpoint @free
# Let prep remove unrelated kept logic before the SAT check.
setattr -unset keep
setundef -undriven -anyseq
prep -top fv_ooo_reply
opt -full
sat $verdict -prove ok 1 -timeout 60
YS
  "$yosys" -q -l "$log" "$out/$name.ys" || { tail -12 "$log"; exit 1; }
  echo "ok $name $verdict"
}
check small   2 2 2
check medium  4 4 3
check full   64 8 8
check banked 256 8 8
check moved   64 8 8 's/!tried_q \&\& !tags_move/!tried_q/'
check stale   64 8 8 's/read_q \&\& !stale/read_q/'
check way     64 8 8 '/w_way_q \& {WAYS{quick_slot/s/w_way_q \& //'
check spurious 64 8 8 's/head_req_i \&\& now_ready/now_ready/'
