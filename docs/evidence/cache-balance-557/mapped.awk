BEGIN {
    OFS="\t"
    print "trace","i_kib","d_kib","instructions","i_miss","d_miss","first_touch","l2_miss_1m","l2_miss_2m","l2_miss_4m","missing_i","missing_d"
}
function fail(msg) { print "Bad mapped input",msg,trace >"/dev/stderr"; bad=1; exit 1 }
function emit(   i,k,l,h,m,di) {
    if (!trace) return
    if (++seen[trace]!=1 || !inst[trace] || a["instructions"]!=(tail ? 3333333 : inst[trace]) ||
        a["map_records"]!=maps[trace]) fail("mappings")
    if (!tail && (a["tlbselective.32+2048"]!=walk[trace] ||
        a["instructions_without_map"]!=mi[trace] || a["data_without_map"]!=md[trace])) fail("translations")
    for (i=64;i<=128;i*=2) {
        k="i" i
        h=a[k ".i." i "K.8way.used"]
        di=a[k ".d.128K.8way.used"]
        if (!tail && (h!=im[trace,i] || di!=dm[trace])) fail("published counters")
        if (a["icache." i "K.8way.used"]!=h || a["dcache.128K.8way.used"]!=di) fail("L1 counters")
        for (l=1;l<=4;l*=2) {
            m=a[k ".l2." l]
            if (!length(m) || m>h+di || m<a[k ".first"]) fail("hierarchy")
        }
        print trace,i,128,a["instructions"],h,di,a[k ".first"],a[k ".l2.1"],a[k ".l2.2"],a[k ".l2.4"],a["instructions_without_map"],a["data_without_map"]
    }
}
NR==FNR {
    if ($1=="recorded") {
        inst[$2]=$3; maps[$2]=$4; mi[$2]=$5; md[$2]=$6
        im[$2,64]=$7; im[$2,128]=$8; dm[$2]=$11; walk[$2]=$12
    }
    next
}
FNR==1 {emit(); trace=FILENAME; sub(/^.*\//,"",trace); sub(/\.counts$/,"",trace); delete a; files++}
NF!=2 || $2!~/^[0-9]+$/ || $1 in a {fail("syntax")}
{a[$1]=$2}
END {if(!bad) emit(); if(files!=45 || bad) exit 1}
