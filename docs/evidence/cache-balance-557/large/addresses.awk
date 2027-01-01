BEGIN {
    FS=OFS="\t"
    print "span","workload","i_kib","d_kib","l2_mib","mapped_mpki","timed_mpki"
    split("boot gcc python gzip ssh",app," ")
    if (span!="short" && span!="long") fail("span")
    short=span=="short"
    n=(short?10000001:225000000)
}
function fail(msg) { print "invalid",msg,FILENAME,FNR >"/dev/stderr"; bad=1;exit 1 }
FNR==1 {next}
NR==FNR {
    if ($1!=span || $2!~/^(boot|gcc|python|gzip|ssh)-[1-9]$/ || $3!~/^(64|128)$/ ||
        $4!=128 || $5!=n || NF!=13 || seen[$2,$3]++) fail("mapped trace")
    split($2,a,"-")
    for (j=5;j<=13;j++) if ($j!~/^[0-9]+$/) fail("number")
    for (j=9;j<=11;j++) {
        if ($j<$8 || $j>$6+$7) fail("miss count")
        mapped[a[1],$3,2^(j-8)]+=$j
    }
    inst[a[1],$3]+=$5
    next
}
$1~/ l2=1024 | l2=8192 lat=84 l2lat=11 / {next}
{
    i=($1~/icache=64/?64:128)
    m=($1~/l2=2048/?2:($1~/l2=4096/?4:8))
    if (!seen[$2,i] || $3!=n || paired[$2,i,m]++) fail("matching")
    split($2,a,"-")
    timed[a[1],i,m]+=$8
}
END {
    if (bad) exit 1
    for (j=1;j<=5;j++) for (i=64;i<=128;i*=2) {
        p=app[j]
        if (inst[p,i]!=n*(short?9:1)) fail("coverage")
        scale=1000/inst[p,i]
        for (m=2;m<=8;m*=2)
            print span,p,i,128,m,sprintf("%.5f",mapped[p,i,m]*scale),sprintf("%.5f",timed[p,i,m]*scale)
    }
}
