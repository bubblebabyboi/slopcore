# Usage: awk -v policy=stock (or tree) -f summarize.awk <policy>.tsv
function die(msg) { print "bad input",msg,NR > "/dev/stderr"; bad=1; exit 1 }
function add(i,m,l,    k,label) {
    k=++count
    label = (m ? "f2-v1-l2" : "f2-v1-bypass") " icache=" i " dcache=128"
    if (m) label=label " l2=" m*1024
    config[label " lat=84 l2lat=" l " utlb2m=32"]=k
    ic[k]=i; mb[k]=m; lat[k]=l
    if (m==4) ref[i]=k
}
BEGIN {
    FS=OFS="\t"
    split("boot gcc python gzip ssh",app," ")
    for (i=64;i<=128;i*=2) { add(i,4,11); add(i,2,11); add(i,1,10); add(i,1,11) }
    if (policy=="stock") add(64,0,11)
    else if (policy!="tree") die("policy")
}
NR==1 { if ($4!="cycles" || NF!=10) die("header"); next }
{
    k=config[$1]
    if (!k || $2!~/^(boot|gcc|python|gzip|ssh)-[1-9]$/ || NF!=10) die("row")
    for (j=3;j<=10;j++) if ($j!~/^[0-9]+$/) die("number")
    if ($3!=10000001 || $4<=0 || $7+$8!=(mb[k] ? $5+$6 : 0)) die("totals")
    if (seen[k,$2]++) die("duplicate")
    split($2,p,"-")
    c[k,p[1]]+=$4
    window[k,$2]=$4
}
function pct(r) { return sprintf("%+.3f",100*(r-1)) }
END {
    if (bad) exit 1
    if (NR!=count*45+1) die("coverage")
    print "policy","i_kib","d_kib","l2_mib","effective_l2_cycles","boot_pct","gcc_pct","python_pct","gzip_pct","ssh_pct","geomean_cycles_pct","vs_same_i_4m_pct","throughput_pct","break_even_mhz","wins","ties","losses"
    for (k=1;k<=count;k++) {
        wins=ties=losses=logs=capacity=0
        for (j=1;j<=5;j++) {
            a=app[j]
            ratio=c[k,a]/c[ref[64],a]
            change[j]=pct(ratio)
            logs+=log(ratio)
            capacity+=log(c[k,a]/c[ref[ic[k]],a])
            for (w=1;w<=9;w++) {
                key=a "-" w
                delta=window[k,key]-window[ref[64],key]
                if (delta<0) wins++
                else if (delta==0) ties++
                else losses++
            }
        }
        r=exp(logs/5)
        print policy,ic[k],128,mb[k],(mb[k]?lat[k]:"-"),change[1],change[2],change[3],change[4],change[5],pct(r),pct(exp(capacity/5)),pct(1/r),sprintf("%.3f",250*r),wins,ties,losses
    }
}
