#!/usr/bin/env bash
# Small parser fixtures, no RTL build. Region zero spans four retired
# instructions and ten RTL cycles between consecutive marker writes.
set -euo pipefail
export LC_ALL=C
model=$1
d=$(mktemp -d)
trap 'rm -f "$d"/*; rmdir "$d"' EXIT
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
SLOP_PERF v1 region=0 seq=0 cycles=10 instret=4 br_miss=0 ic_miss=1 dc_miss=0 ret_vec=0 mcycle_delta=10 minstret_delta=4 cfg_ic=128x8x64 cfg_dc=64x8x64 cfg_cache_en=1 stk_sum=10
FPGA TOP TB PASS run 0 (finisher at 20 cycles after reset release)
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
 NR==1 {if (NF!=17 || $9!="cycle_error_pct") exit 1}
 NR==2 {
   if (NF!=17 || $1!="f2-v1" || $2!="test" || $3!="tagged" || $4!=4 || $5!=10 || $6<=0 ||
       $7!=0.4 || ($8-4/$6)^2>1e-12 || ($9-(10*$6-100))^2>1e-12 || $10!=($9<0?-$9:$9) ||
       $11!=0 || $14!=1 || $16!=0) exit 1
 }
 END {if (NR!=2) exit 1}
' "$d/valid"
sed '1d' "$d/good" >"$p.log"
report | awk -F '\t' 'NR==2 {exit $3!="legacy"}'
n=0
for edit in '1p' '2d' '2p' '3d' '3p' 's/seq=0/seq=1/' 's/region=0/region=3/' \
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
