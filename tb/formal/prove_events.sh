#!/usr/bin/env bash
# Prove the 25 hardware event outputs and the double-count bits at the
# boundary between the OOO core and its units. See fv_ooo_events.sv.
set -euo pipefail
yosys=$1/bin/yosys
shift
out=build/formal/ooo_events
mkdir -p "$out"
src=rtl/ooo/slop_ooo_core.sv
files=()
for file in "$@"; do
  if [[ $file != "$src" ]]; then files+=("$file"); fi
done
blocks=()
for unit in csr mmu fpu ooo_{pages,fetch,decode,rename,iq,exec,slow,mem,sq,head,vec,dcache,rob}; do
  blocks+=(--blackboxed-module "slop_$unit")
done

check() {
  local name=$1 vector=$2 core=$src verdict=-verify expect='no model found: SUCCESS'
  if [[ $# == 3 ]]; then
    core=$out/$name.sv
    sed "$3" "$src" >"$core"
    if cmp -s "$core" "$src"; then echo "Missing mutation $name" >&2; exit 1; fi
    verdict=-falsify
    expect='model found: FAIL'
  fi
  # Keep the real event logic. Free the other units' outputs.
  # Starting with arbitrary state includes every ROB position and type.
  cat >"$out/$name.ys" <<YS
read_slang --allow-use-before-declare -Wno-unconnected-input-port -Wno-unconnected-output-port ${blocks[*]} -D SLOP_VECTOR=$vector -D SLOP_FPGA_TIMING -D FORMAL -D SYNTHESIS -Irtl/core --top fv_ooo_events ${files[*]} $core tb/formal/fv_ooo_events.sv
select -assert-count $((15 + vector)) t:slop_*
delete t:slop_*
setundef -undriven -anyseq
prep -top fv_ooo_events
async2sync
opt -full
check -assert
sat $verdict -seq 2 -prove-skip 1 -prove ok 1 -timeout 45
YS
  local log=$out/$name.log
  if ! "$yosys" -q -l "$log" "$out/$name.ys" >"$out/$name.console" 2>&1 ||
     ! grep -Fq "SAT proof finished - $expect" "$log"; then
    tail -20 "$log" >&2
    exit 1
  fi
  echo "ok $name $verdict"
}

check scalar 0
check vector 1
check second 0 's/two |= ev \& by_kind(kind\[l\]);/two = 0;/'
check wrap 0 '/kind\[l\] = commit/s/+ ROB_W.(l)/+ ((\&progress.oldest[ROB_W-1:0]) ? 0 : l)/'
check invalid 0 '/kind\[l\] = commit/s/commit\[l\].valid/1/'
check steer 0 '/ev\[2\] =/s/!flush.steer/flush.steer/'
check jump 0 '/ev\[4\] =/s/kind\[0\].jump/kind[0].branch/'
check held 0 '/assign holds/s/ \&\& !commit\[0\].valid//'
check vec 1 '/by_kind\[8\] =/s/k.vec/k.fp/'
check stalled 0 '/ev\[16\] =/s/ \&\& ireq_ready_i//'
check icache 0 '/assign events/s/<< 17/<< 18/'
check dcache 0 '/assign events/s/<< 20/<< 19/'
check waits 0 '/ev\[21\] =/s/ \&\& !fetch_waits_q//'
check interrupt 0 '/ev\[24\] =/s/trap_cause/!trap_cause/'
check tlb 0 '/ev\[25\] =/s/tlb2_hit/data_miss/'
