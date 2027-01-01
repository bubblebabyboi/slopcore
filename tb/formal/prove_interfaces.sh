#!/usr/bin/env bash
# Prove the performance events, vector and front-end interfaces (#193).
# Each check states its own interface assumptions and proof boundary.
set -euo pipefail
yosys=$1/bin/yosys
shift
out=build/formal/ooo_interfaces
mkdir -p "$out"
all=("$@")
src=rtl/ooo/slop_ooo_core.sv
top=fv_ooo_events
count=15
blocks=()
for unit in csr mmu fpu ooo_{pages,fetch,decode,rename,iq,exec,slow,mem,sq,head,vec,dcache,rob}; do
  blocks+=(--blackboxed-module "slop_$unit")
done

check() {
  local files=() file n=$count
  for file in "${all[@]}"; do
    if [[ $file != "$src" ]]; then files+=("$file"); fi
  done
  local name=$1 vector=$2 core=$src verdict=-verify expect='no model found: SUCCESS'
  if [[ $# == 3 ]]; then
    core=$out/$name.sv
    sed "$3" "$src" >"$core"
    if cmp -s "$core" "$src"; then echo "Missing mutation $name" >&2; exit 1; fi
    verdict=-falsify
    expect='model found: FAIL'
  fi
  # Disconnect the subunits and let their outputs take arbitrary values.
  if [[ $top == fv_ooo_events ]]; then n=$((count + vector)); fi
  cat >"$out/$name.ys" <<YS
read_slang --allow-use-before-declare -Wno-unconnected-input-port -Wno-unconnected-output-port ${blocks[*]-} -D SLOP_VECTOR=$vector -D SLOP_FPGA_TIMING -D SLOP_VRF_OREG -D FORMAL -D SYNTHESIS -Irtl/core --top $top ${files[*]-} $core tb/formal/${top}.sv
select -assert-count $n t:slop_*
delete t:slop_*
setundef -undriven -anyseq
prep -top $top
${abstract_ram:-}
memory_map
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

source tb/formal/prove_head_effects.sh

src=rtl/ooo/slop_ooo_vec.sv
top=fv_ooo_vec
count=4
blocks=()
for unit in vjudge vregfile vec vls; do
  blocks+=(--blackboxed-module "slop_$unit")
done
check interface 1
check box 1 's/7FC0_0000/7F80_0000/'
check held_scalar 1 '/assign scalar =/s/held_i/!held_i/'
check avl 1 '/assign has_x0/s/.* = .* \&\& (/  assign has_x0 = (/'
check vmax 1 '/assign vset_max_o/s/!=/==/'
check delayed 1 '/assign vrf_we/s/ls_we_q/ls_we/'
check mask 1 '/assign vrf_wbe/s/ls_wbe_q/ls_wbe/'
check index 1 '/assign ls_hold/s/==/!=/'
check stall 1 '/assign done_o/s/ \&\& !wait_i//'
check flags 1 '/assign fflags_we_o/s/done_o/vec_done/'
check restart 1 '/assign dirty_o/s/ || (vstart_i != 64.d0)//'
check align 1 '/assign xlate =/s/ \&\& !misalign//'
check permission 1 '/assign refused/s/!pa_allow_i || //'
check unpack 1 '/assign access_req_o/s/ \&\& !unpack//'

source tb/formal/prove_fetch_req.sh
source tb/formal/prove_fetch_pages.sh
source tb/formal/prove_dec_extra.sh
source tb/formal/prove_fetch_queue.sh

# The shared cacheability check needs only the package, with no black boxes.
src=rtl/core/slop_cache_pkg.sv
top=fv_pma
all=("$src")
blocks=()
count=0
check pma 0
check pma_high 0 '/return en/s/pa\[63:37\]/pa[62:37]/'
check pma_low 0 '/return en/s/(|pa\[36:31\])/1/'
check pma_last 0 '/return en/s/<=/</'
check pma_second 0 '/if (b0/s/ \&\& s1 == 0//'
