# Usage: awk -f summary.awk rows.tsv
# Use the cycle sum across nine equal instruction windows, never a mean of ratios.
function fail(m) {bad=1; print m >"/dev/stderr";exit 1}
BEGIN {
  FS="\t"
  split("boot gcc gzip python ssh",w," ")
  opt[1]="lat=84"; opt[2]="lat=90"; opt[3]="lat=101";opt[4]="lat=108"
  opt[5]="lat=108 l2lat=12"; opt[6]="lat=108 front=6"; opt[7]="lat=108 recover=4"
  opt[8]="lat=108 lag=5";opt[9]="lat=108 load=4";opt[10]="lat=108 alu=2"
  opt[11]="lat=108 front=6 recover=4"; opt[12]="lat=108 front=6 l2lat=12"
  opt[13]="lat=108 load=4 recover=4"; opt[14]="lat=108 load=4 front=6 recover=4 l2lat=12"
  for(i=1;i<=14;i++)config["f2-v2-l2 " opt[i]]=i
}
{
  if(NF!=10 || !($1 in config) || $2 !~ /^(boot|gcc|gzip|python|ssh)-[1-9]$/ ||
     $3!="10000001" || $4!~/^[1-9][0-9]*$/ || taken[$1,$2]++)fail("invalid row " NR)
  split($2,t,"-")
  cycles[config[$1],t[1]]+=$4
}
END {
  if(bad)exit 1
  if(NR!=630)fail("expected 630 distinct measurements")
  print "| Model settings | Boot | GCC | gzip | Python | SSH |"
  print "|---|---:|---:|---:|---:|---:|"
  for(i=1;i<=14;i++) {
    printf "| `%s` |",opt[i]
    for(j=1;j<=5;j++)printf " %d |",cycles[i,w[j]]
    print ""
  }
  print ""
  print "| Throughput vs 250 MHz | Boot | GCC | gzip | Python | SSH |"
  print "|---|---:|---:|---:|---:|---:|"
  for(i=2;i<=14;i++) {
    printf "| `%s` |",opt[i]
    speed=(i==2 ? 16/15 : i==3 ? 1.2 : 165/128)
    for(j=1;j<=5;j++)printf " %+.2f%% |",100*(speed*cycles[1,w[j]]/cycles[i,w[j]]-1)
    print ""
  }
  print ""
  print "| Change in cycles vs 322 MHz with unchanged pipeline | Boot | GCC | gzip | Python | SSH |"
  print "|---|---:|---:|---:|---:|---:|"
  for(i=5;i<=14;i++) {
    printf "| `%s` |",substr(opt[i],9)
    for(j=1;j<=5;j++)printf " %+.2f%% |",100*(cycles[i,w[j]]/cycles[4,w[j]]-1)
    print ""
  }
}
