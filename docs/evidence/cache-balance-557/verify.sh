#!/bin/bash
# From repository root. Optionally supply a directory of fresh replay results.
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "$0")" && pwd)
data=${1:-$here}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
prior=docs/evidence/l1-model-557
board=docs/evidence/f2-250mhz-f79d7c66/workload-comparison.tsv

# With round-robin replacement, all 4 MiB counters should reproduce #557 exactly.
awk -F '\t' '$1~/^f2-v1-l2 icache=(64|128) dcache=128 lat=84 l2lat=11 utlb2m=32$/' \
    "$prior/windows.tsv" | sort >"$scratch/published"
awk -F '\t' '/ l2=4096 / {sub(/ l2=4096 /," "); print}' "$data/stock.tsv" | sort >"$scratch/current"
test "$(wc -l <"$scratch/published")" -eq 90
cmp "$scratch/published" "$scratch/current"

for p in stock tree; do
    awk -v policy="$p" -f "$here/summarize.awk" "$data/$p.tsv" >"$scratch/$p"
done
awk 'NR==1||FNR!=1' "$scratch/stock" "$scratch/tree" >"$scratch/summary.tsv"

# Independently verify trace counts and the published physical-mapping L1 replay.
for mode in mapped tail; do
awk -F '\t' -v mode="$mode" '
    BEGIN {OFS="\t"; print "workload","i_kib","i_mpki","d_mpki","first_mpki","l2_1m_mpki","l2_2m_mpki","l2_4m_mpki"}
    NR==FNR {
        if ($1=="recorded") {ii[$2,64]=$7; ii[$2,128]=$8; dd[$2]=$11; mi[$2]=$5; md[$2]=$6}
        next
    }
    FNR==1 {next}
    {
        if (NF!=12 || !(($1,$2) in ii) || ++seen[$1,$2]>1 || $3!=128 || $4!=(mode=="tail"?3333333:10000001)) bad=1
        if (mode=="mapped" && ($5!=ii[$1,$2] || $6!=dd[$1] || $11!=mi[$1] || $12!=md[$1])) bad=1
        split($1,a,"-"); k=a[1] OFS $2
        for (j=4;j<=10;j++) {
            if ($j!~/^[0-9]+$/ || (j>=8 && ($j<$7 || $j>$5+$6))) bad=1
            if (j==4) inst[k]+=$4
            else n[k,j]+=$j
        }
    }
    END {
        if (FNR!=91 || bad) exit 1
        split("boot gcc python gzip ssh",names," ")
        for (i=1;i<=5;i++) for (size=64;size<=128;size*=2) {
            k=names[i] OFS size
            if (inst[k]!=(mode=="tail"?29999997:90000009)) exit 1
            printf "%s",k
            for (j=5;j<=10;j++) printf "\t%.4f",n[k,j]*1000/inst[k]
            print ""
        }
    }' "$prior/addressing.tsv" "$data/$mode.tsv" >"$scratch/$mode-misses.tsv"
done

# Sanity check the only two modes actually measured on the same image.
awk -F '\t' '
    BEGIN {OFS="\t"; print "workload","model_cycles_saved_pct","f2_elapsed_saved_pct"}
    NR==FNR {if (FNR>1) t[$2=="login"?"boot":$2,$1]=$8; next}
    / icache=64 dcache=128 l2=4096 / || /f2-v1-bypass/ {
        split($2,a,"-"); c[a[1],$1~/bypass/?"off":"on"]+=$4
    }
    END {
        split("boot gcc python gzip ssh",names," ")
        for (j=1;j<=5;j++) {
            n=names[j]
            if (!t[n,"on"] || !t[n,"off"] || !c[n,"on"] || !c[n,"off"]) exit 1
            printf "%s\t%.3f\t%.3f\n",n,100*(1-c[n,"on"]/c[n,"off"]),100*(1-t[n,"on"]/t[n,"off"])
        }
    }' "$board" "$data/stock.tsv" >"$scratch/board.tsv"

for f in summary.tsv mapped-misses.tsv tail-misses.tsv board.tsv; do
    if [[ $data != "$here" ]]; then cp "$scratch/$f" "$data/$f"; fi
    cmp "$here/$f" "$scratch/$f"
done
echo "OK: 90 published rows, 765 timed rows and 180 mapped rows. All summaries reproduced."
