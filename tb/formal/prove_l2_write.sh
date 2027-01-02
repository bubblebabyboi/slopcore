#!/usr/bin/env bash
# From the repository root: bash tb/formal/prove_l2_write.sh deps/oss-cad-suite
set -euo pipefail
yosys=$1/bin/yosys
out=build/formal/l2_write
mkdir -p "$out"

check() {
  local name=$1 prefetch=$2
  local cache=rtl/fpga/slop_l2cache.sv verdict=-verify log=$out/$name.log
  if [[ $# == 3 ]]; then
    sed "$3" "$cache" > "$out/$name.sv"
    if cmp -s "$cache" "$out/$name.sv"; then echo "Missing mutation $name" >&2; exit 1; fi
    cache=$out/$name.sv
    verdict=-falsify
  fi
  cat > "$out/$name.ys" <<YS
read_slang -Wno-unconnected-input-port -Wno-unconnected-output-port -D SYNTHESIS --top fv_l2_write -G PREFETCH=$prefetch rtl/fpga/slop_l2_ram.sv $cache tb/formal/fv_l2_write.sv
setundef -undriven -anyseq
prep -top fv_l2_write
cutpoint t:\$mem_v2
async2sync
opt -full
sat $verdict -seq 2 -prove-skip 1 -prove ok 1 -timeout 60
YS
  "$yosys" -q -l "$log" "$out/$name.ys" || { tail -20 "$log"; exit 1; }
  echo "ok $name $verdict"
}

check demand 0
check prefetch 1
check reversed 0 "s/3'(8 - k)/3'(k)/"
check adjacent 0 "s/(wleft_q == 3'(8 - k))/(wleft_q >= 3'(8 - k))/"
check gap 0 's/s_req_valid_i && (wleft_q == 3/(wleft_q == 3/'
check last 0 's/k = 1; k < 8; k++/k = 1; k < 7; k++/'
check single 0 's/8{s_req_wdata_i}/8{~s_req_wdata_i}/'
check early 0 "s/(state_q == S_WB) && (wleft_q == 3'd0)/(state_q == S_WB)/"
check partial 0 "s/S_WR: if (wleft_q == 3'd0)/S_WR: if (1'b1)/"
