#!/usr/bin/env bash
# Small parser fixtures, no RTL build. Region zero spans four retired
# instructions and ten RTL cycles between consecutive marker writes.
set -euo pipefail
export LC_ALL=C
model=$1
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
p=$d/test
cat >"$d/stream" <<'END'
I 1 3 80000000 504502b7 x5=50450000
I 2 3 80000004 00128293 x5=50450001
I 3 3 80000008 33f29073
I 5 3 8000000c 00000013
I 6 3 80000010 00000013
I 7 3 80000014 00128293 x5=50450002
I 13 3 80000018 33f29073
END
cat >"$d/good" <<'END'
core-model preset=f2-v1
SLOP_PERF v1 region=0 seq=0 cycles=10 instret=4 br_miss=0 ic_miss=1 dc_miss=0 ret_vec=0 ret_vls=0 ret_vset=0 mcycle_delta=10 minstret_delta=4 cfg_ic=128x8x64 cfg_dc=64x8x64 cfg_cache_en=1 cfg_sram_oreg=0 cfg_vrf_oreg=1 stk_sum=10 trap_irq=1 trap_exc=2 tlb2_hit=3
FPGA TOP TB PASS run 0 (finisher at 20 cycles after reset release)
reboots: 0
core-model complete
END
pack() { "$model" pack names=test 2>/dev/null | gzip -n >"$p.trc.gz"; }
report() { "$model" accuracy f2-v1 : "$p"; }
reject() {
  if "$@" >"$d/out" 2>"$d/err"; then echo "accepted invalid case $n" >&2;exit 1;fi
  test ! -s "$d/out" && test -s "$d/err" || exit 1
  n=$((n+1))
}
pack <"$d/stream"
cp "$d/good" "$p.log"
report >"$d/valid"
awk -F '\t' '
 NR==1 {if (NF!=28 || $9!="cycle_error_pct" || $24!="rtl_interrupts") exit 1}
 NR==2 {
   if (NF!=28 || $1!="f2-v1" || $2!="test" || $3!="tagged" || $4!=4 || $5!=10 || $6<=0 ||
       $7!=0.4 || ($8-4/$6)^2>1e-12 || ($9-(10*$6-100))^2>1e-12 || $10!=($9<0?-$9:$9) ||
       $11!=0 || $14!=1 || $16!=0 || $18!=0 || $20!=250 || $22!=0 ||
       $24!=1 || $25!=2 || $26!=3 || $28!=$27*250) exit 1
 }
 END {if (NR!=2) exit 1}
' "$d/valid"
sed '1d;5d' "$d/good" >"$p.log"
report | awk -F '\t' 'NR==2 {exit $3!="legacy"}'
n=0
reject "$model" accuracy f2-v1-l2 : "$p"
echo 'L2: 1 hits, 1 misses, 0 write-backs' >>"$p.log"
reject report
"$model" accuracy f2-v1-l2 : "$p" >/dev/null
{ echo 'core-model preset=f2-v1-l2'; cat "$p.log"; echo 'core-model complete'; } >"$d/l2"
cp "$d/l2" "$p.log"
"$model" accuracy f2-v1-l2 : "$p" >/dev/null
reject "$model" accuracy f2-v2-l2 : "$p"
sed 's/f2-v1-l2/f2-v2-l2/;s/cfg_dc=64x/cfg_dc=256x/' "$d/l2" >"$p.log"
"$model" accuracy f2-v2-l2 : "$p" >/dev/null
sed 's/cfg_vrf_oreg=1/cfg_vrf_oreg=0/' "$p.log" >"$d/bad-v2"
cp "$d/bad-v2" "$p.log"
reject "$model" accuracy f2-v2-l2 : "$p"
off=$d/f2-v1-bypass
on=$d/f2-v1-l2
mkdir "$off" "$on"
sed '1s/f2-v1/f2-v1-bypass/' "$d/good" >"$off/test.log"
cp "$d/l2" "$on/test.log"
cp "$p.trc.gz" "$off/test.trc.gz"
pair() { "$model" compare-l2 "$d" test; }
pair_case() {
  sed "$1" "$d/stream" | pack
  cp "$p.trc.gz" "$on/test.trc.gz"
  pair | awk -F '\t' -v state="$2" -v warm="$3" -v work="$4" -v n="$5" '
    NR==1 {if (NF!=20 || $2!="stream") exit 1}
    NR==2 {if ($1!="test" || $2!=state || $4!=warm || $7!=work || $6!=n) exit 1}
    END {if (NR!=2) exit 1}'
}
# The streams may have different retirement times. Any mismatch in the
# instruction, privilege, trap or operand still invalidates a matched pair.
pair_case '4s/I 5/I 6/' matched same same 4
sed 's/trap_exc=2/trap_exc=3/' "$d/l2" >"$on/test.log"
pair | awk -F '\t' 'NR==2 {exit $2!="diverged" || $19!=2 || $20!=3}'
cp "$d/l2" "$on/test.log"
pair_case '1s/80000000/81000000/' diverged pc same 4
pair_case '4s/8000000c/8100000c/' diverged same pc 1
pair_case '5s/00000013/00100013/' diverged same instruction 2
pair_case '4s/5 3/5 1/' diverged same context 1
pair_case '7s/80000018/81000018/' diverged same stop-pc 4
pair_case '7i\
E
' diverged same stop-trap 4
pair_case '4i\
E
' diverged same trap 1
sed 's/13 3/11 3/' "$d/stream" | pack
cp "$p.trc.gz" "$on/test.trc.gz"
sed 's/=10/=8/g' "$d/l2" >"$on/test.log"
pair | awk -F '\t' 'NR==2 {exit $2!="matched" || $15!=25 || $16!=0 || $17!=0 || $18!=0}'
# A shorter region and a changed operand must be noticed even when the
# overlapping PCs match. Check the IPC change with unequal retire counts.
sed '5d' "$d/stream" | pack
cp "$p.trc.gz" "$on/test.trc.gz"
sed 's/instret=4/instret=3/;s/minstret_delta=4/minstret_delta=3/' "$d/l2" >"$on/test.log"
pair | awk -F '\t' 'NR==2 {exit $2!="diverged" || $15!=-25 || $7!="pc"}'
sed '6d;5s/$/ x5=50450002/' "$d/stream" | pack
cp "$p.trc.gz" "$on/test.trc.gz"
pair | awk -F '\t' 'NR==2 {exit $6!=3 || $7!="length" || $15!=-25}'
cp "$d/l2" "$on/test.log"
sed '2s/$/ x6=81000000/;4s/00000013/00033383/;5s/00000013/00138393/' "$d/stream" >"$d/load"
pack <"$d/load"
cp "$p.trc.gz" "$off/test.trc.gz"
cp "$p.trc.gz" "$on/test.trc.gz"
pair | awk -F '\t' 'NR==2 {exit $2!="matched" || $16>=0 || $16!=$17 || $16!=$18}'
sed 's/x6=81000000/x6=81000040/' "$d/load" | pack
cp "$p.trc.gz" "$on/test.trc.gz"
pair | awk -F '\t' 'NR==2 {exit $2!="diverged" || $7!="operand" || $6!=1}'
reject "$model" compare-l2 "$d" test test
reject "$model" compare-l2 "$d" test absent
reject "$model" compare-l2 "$d" ../test
sed '1d;$d' "$off/test.log" >"$d/legacy"
cp "$d/legacy" "$off/test.log"
reject pair
pack <"$d/stream"
for edit in '/^L2:/d' '/^L2:/p' 's/1 hits, 1 misses/0 hits, 0 misses/' 's/ write-backs//';do
  sed "$edit" "$d/l2" >"$p.log"
  reject "$model" accuracy f2-v1-l2 : "$p"
done
for edit in '1p' '2d' '2p' '3d' '3p' 's/seq=0/seq=1/' 's/region=0/region=3/' \
  '4d' '4p' '5d' '5p' 's/reboots: 0/reboots: 1/' 's/at 20.*/at /' \
  's/ret_vls=0/ret_vls=1/' 's/ret_vset=0/ret_vset=1/' \
  's/cfg_vrf_oreg=1/cfg_vrf_oreg=0/' 's/cfg_sram_oreg=0/cfg_sram_oreg=1/' \
  's/10/11/g' 's/instret=4/instret=3/' 's/minstret_delta=4/minstret_delta=3/' \
  's/instret=4/instret=0/' 's/stk_sum=10/stk_sum=1/' 's/128x8x64/64x8x64/' \
  's/cache_en=1/cache_en=0/' 's/ret_vec=0/ret_vec=1/' 's/seq=0/seq=0 seq=0/' \
  's/br_miss=0/br_miss=-1/' 's/ ic_miss=1//' 's/FPGA TOP TB PASS/FPGA TOP TB FAIL/'; do
  sed "$edit" "$d/good" >"$p.log"
  reject report
done
cp "$d/good" "$p.log"
reject "$model" accuracy f2-v1-bypass : "$p"
reject "$model" accuracy f2-v1-l2 : "$p"
reject "$model" accuracy today : "$p"
reject "$model" accuracy f2-v1 width=1,2 : "$p"
reject "$model" accuracy f2-v1 : "$p" "$p"
reject "$model" accuracy f2-v1 : "$p" "$d/absent"
for edit in '3d' '7d' '3p' '7p' 's/50450002/50450102/' 's/33f29073/00000013/g';do
  sed "$edit" "$d/stream" |pack
  reject report
done
pack <"$d/stream"
gzip -dc "$p.trc.gz" >"$d/unpacked"
{ cat "$d/unpacked";printf 'x'; } |gzip -n >"$p.trc.gz"
reject report
gzip -n <"$d/unpacked" >"$d/full"
dd if="$d/full" of="$p.trc.gz" bs=1 count=$(( $(wc -c <"$d/full") - 4 )) 2>/dev/null
reject report
echo "accuracy: checked tagged and legacy records, rejected $n invalid cases"
