# Convert the independent, address-mapped replay's counters into a compact table.
BEGIN {
    OFS="\t"
    if (span=="long") { n=225000000; windows=5 }
    else if (span=="short") { n=10000001; windows=45 }
    else fail("span")
    print "span","trace","i_kib","d_kib","instructions","i_miss","d_miss","first_touch","miss_2m","miss_4m","miss_8m","missing_i","missing_d"
}
function fail(s) { print s,FILENAME,FNR >"/dev/stderr"; bad=1; exit 1 }
function emit(   i,k,j,m,h,d) {
    if (name=="") return
    if (seen[name]++ || a["instructions"]!=n || !a["map_records"]) fail("trace")
    for (i=64;i<=128;i*=2) {
        k="i" i
        h=a[k ".i." i "K.8way.used"]
        d=a[k ".d.128K.8way.used"]
        if (h!=a["icache." i "K.8way.used"] || d!=a["dcache.128K.8way.used"]) fail("L1")
        for (j=2;j<=8;j*=2) {
            m=a[k ".l2." j]
            if (m=="" || m>h+d || m<a[k ".first"]) fail("L2")
        }
        print span,name,i,128,n,h,d,a[k ".first"],a[k ".l2.2"],a[k ".l2.4"],a[k ".l2.8"],a["instructions_without_map"],a["data_without_map"]
    }
}
FNR==1 {
    emit(); delete a; name=FILENAME
    sub(/^.*\//,"",name); sub(/\.counts$/,"",name); files++
}
NF!=2 || $2!~/^[0-9]+$/ || $1 in a {fail("counter")}
{a[$1]=$2}
END {if (!bad) emit(); if (files!=windows || bad) exit 1}
