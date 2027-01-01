# Compare equal-workload geometric means and per-program totals.
# Pass -v span=short for the 45 windows, -v span=long for five continuous traces.
BEGIN {
    FS=OFS="\t"
    if (span!="short" && span!="long") fail("span")
    short=(span=="short")
    split("boot gcc python gzip ssh",apps," ")
    print "span","i_kib","d_kib","l2_mib","effective_l2_cycles","boot","gcc","python","gzip","ssh","vs_same_i_4m_pct","vs_64_4m_pct","wins","ties","losses"
}
function fail(msg) { print "invalid input",msg,NR >"/dev/stderr"; bad=1;exit 1 }
function pct(l) { return sprintf("%+.5f",100*(exp(l/5)-1)) }
FNR==1 { if (NF!=10 || $4!="cycles") fail("header"); next }
$1~/ l2=1024 / && short {next}
{
    if ($1!~/^f2-v1-l2 icache=(64|128) dcache=128 l2=(2048|4096|8192) lat=84 l2lat=1[12] utlb2m=32$/ || NF!=10) fail("configuration")
    if ($2!~/^(boot|gcc|python|gzip|ssh)-[1-9]$/ || (!short && $2!~/-1$/)) fail("trace")
    for (j=3;j<=10;j++) if ($j!~/^[0-9]+$/) fail("counter")
    if ($3!=(short?10000001:225000000) || !$4 || $5+$6!=$7+$8 || seen[$1,$2]++) fail("row")
    i=($1~/icache=64/?64:128)
    m=($1~/l2=2048/?2:($1~/l2=4096/?4:8))
    l=($1~/l2lat=12/?12:11)
    if ((m<8 && l!=11)||(!short && m==8 && l!=12)) fail("latency")
    split($2,x,"-")
    cycles[i,m,l,x[1]]+=$4
    bytrace[i,m,l,$2]=$4
    traces[$2]=1
}
END {
    if (bad) exit 1
    for (i=64;i<=128;i*=2) for (m=2;m<=8;m*=2) {
        for (l=11;l<=(m==8?12:11);l++) {
            if (!short && m==8 && l==11) continue
            sum=base=win=tie=loss=0
            for (j=1;j<=5;j++) {
                a=apps[j]
                curr=cycles[i,m,l,a]
                if (!curr) fail("programs")
                ratio=cycles[i,4,11,a]/curr
                shown[j]=sprintf("%+.5f",100*(ratio-1))
                sum+=log(ratio)
                base+=log(cycles[64,4,11,a]/curr)
            }
            for (t in traces) {
                if (!bytrace[i,m,l,t]) fail("coverage")
                delta=bytrace[i,m,l,t]-bytrace[i,4,11,t]
                if (delta<0) win++
                else if (delta>0) loss++
                else tie++
            }
            if (win+loss+tie!=(short?45:5)) fail("size")
            print span,i,128,m,l,shown[1],shown[2],shown[3],shown[4],shown[5],pct(sum),pct(base),win,tie,loss
        }
    }
}
