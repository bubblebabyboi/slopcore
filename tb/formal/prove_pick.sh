#!/usr/bin/env bash
# make -C sim formal-pick. A single arbitrary transition suffices because
# all the pick registers and the M2 page are written unconditionally.
set -euo pipefail
yosys=$1/bin/yosys
out=build/formal/ooo_pick
mkdir -p "$out"

check() {
  local name=$1 mmu=$2 sets=$3 ways=$4 part=$5
  local mem=rtl/ooo/slop_ooo_mem.sv cache=rtl/ooo/slop_ooo_dcache.sv
  local verdict=-verify log=$out/$name.log
  if [[ $# == 7 ]]; then
    local src=rtl/ooo/slop_ooo_$6.sv bug=$out/$name.sv
    sed "$7" "$src" > "$bug"
    if cmp -s "$src" "$bug"; then echo "Missing mutation $name" >&2; exit 1; fi
    if [[ $6 == mem ]]; then mem=$bug; else cache=$bug; fi
    verdict=-falsify
  fi
  # Broaden both paths at the same M1 inputs. Keep the actual mapping,
  # rotation and register updates. Unused module ports are left open.
  cat > "$out/$name.ys" <<YS
read_slang -Wno-unconnected-input-port -Wno-unconnected-output-port -D SYNTHESIS --top fv_ooo_pick -G HAS_MMU=$mmu -G SETS=$sets -G WAYS=$ways -G PART=$part rtl/core/slop_cache_pkg.sv rtl/ooo/slop_ooo_pkg.sv $mem $cache tb/formal/fv_ooo_pick.sv
select -set free w:mem.addr_q w:mem.m1_q w:mem.entry w:mem.big_ok w:mem.big w:dut.m1_tags w:dut.m1_offset_q w:dut.m1_clash w:dut.m1_comes w:dut.wrote_ram_q w:dut.wrote_part_q w:dut.tag_q
select -assert-count 12 @free
cutpoint @free
setundef -undriven -anyseq
prep -top fv_ooo_pick
cutpoint t:\$mem_v2
async2sync
opt -full
sat $verdict -seq 2 -prove-skip 1 -prove ok 1 -timeout 60
YS
  "$yosys" -q -l "$log" "$out/$name.ys" || { tail -20 "$log"; exit 1; }
  echo "ok $name $verdict"
}

for mmu in 0 1; do
  check full-$mmu  "$mmu" 64 8 8
  check banked-$mmu "$mmu" 256 8 8
  check mixed-$mmu "$mmu" 64 4 8   # tag spans offset and page
  check small-$mmu "$mmu"  2 2 2   # tag entirely within offset
done
check medium 1 4 4 3
check wide   1 64 8 9             # falls back to late comparison

# Each planted bug must yield a counterexample.
check large    1 64 8 8 mem    '/keys_o.use_direct =/s/ || big_ok//'
check retry    1 64 8 8 mem    '/keys_o.direct =/s/m1_q.page/entry.page/'
check bare     0 64 8 8 mem    '/keys_o.direct =/s/HAS_MMU \&\& //'
check swapped  1 64 8 8 dcache '/assign hit_tlb/s/m1_part\[k\]/m1_part[k^1]/'
check clash    1 64 8 8 dcache '/assign forwarding/s/m1_clash ? wrote_part_q : //'
check wrong    1 64 8 8 dcache 's/use_direct_q <= keys_i/use_direct_q <= !keys_i/'
check offset   1 64 4 8 dcache '/assign direct = PART/s/>> AT_W/>> (AT_W + 1)/'
