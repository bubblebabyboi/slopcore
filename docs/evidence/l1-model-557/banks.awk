# Recompute the table in README.md from integer counts. Weight each load equally.
BEGIN {
  FS="\t"
  np=split("boot gcc python gzip ssh All",p," ")
  n=split("va_128K_128 pc_128K_512 base_128K_512 page_128K_512 hash_128K_128 hash_128K_512",k," ")
}
NR==1 {
  if (NF!=22 || $1!="window" || $2!="loads") exit 1
  for(i=3;i<=NF;i++) c[$i]=i
  for(i=1;i<=n;i++) if(!c[k[i]]) exit 1
  next
}
{
  if (NF!=22 || $1!~/^(boot|gcc|gzip|python|ssh)-[1-9]$/ || seen[$1]++ || $2!~/^[1-9][0-9]*$/) exit 1
  program=$1
  sub(/-[1-9]$/,"",program)
  for(i=2;i<=NF;i++) {
    if ($i!~/^[0-9]+$/ || $i+0>$2+0) exit 1
    sum[program,i]+=$i
    sum["All",i]+=$i
  }
  if ($3!=$13 || $8!=$18) exit 1
  for(i=3;i<=7;i++) if ($i>$(i+5) || $(i+10)>$(i+15)) exit 1
}
END {
  if (NR!=46) exit 1
  for(j=1;j<=np;j++) {
    count=sum[p[j],2]
    if(!count) exit 1
    printf "| %s | %d |",p[j],count
    for(i=1;i<=n;i++) printf " %.2f%% |",100*sum[p[j],c[k[i]]]/count
    print ""
  }
}
