# Compare direction and scale only. The recorded QEMU windows and F2 runs
# cover different instructions, so these are not matched cycle errors.
BEGIN {
  FS=OFS="\t"
  n=split("boot gcc python gzip ssh",order," ")
}
function fail() { print "invalid F2 sample or model row" >"/dev/stderr"; bad=1; exit 1 }
function median(a,p,m,  i,j,x) {
  for(i=1;i<=m;i++) {
    x=a[p,i]
    if(x<=0)fail()
    for(j=i;j>1 && x<a[p,j-1];j--) a[p,j]=a[p,j-1]
    a[p,j]=x
  }
  return a[p,(m+1)/2]
}
FNR==1 { next }
FILENAME ~ /boots\.tsv$/ {
  if(NF!=8 || $1!~/^(off|on)$/ || $2!~/^[1-3]$/ || samples["boot",$1,$2]++)fail()
  seconds["boot" $1,$2]=$3+0
  next
}
FILENAME ~ /samples\.tsv$/ {
  if(NF!=18 || $1!~/^(off|on)$/ || $2!~/^[1-3]$/ || $3!~/^[1-3]$/ ||
     $4!~/^(gcc|python|gzip|ssh)$/ || samples[$4,$1,$2,$3]++ || !$11 || !$10)fail()
  seconds[$4 $1,3*($2-1)+$3]=$5/1e9
  if($1=="on"){c[$4]+=$10; inst[$4]+=$11; im[$4]+=$15; dm[$4]+=$16}
  next
}
$2==84 && $4==64 && $5==32 && $8=="64/32" {
  if(NF!=22 || $10<=0 || model[$1,$3])fail()
  model[$1,$3]=$10
  if($3=="on"){ipc[$1]=$11; i[$1]=$12; d[$1]=$13}
}
END {
  if(bad)exit 1
  print "program","bypass_s","enabled_s","f2_time_saved_pct","model_cycles_saved_pct",\
        "f2_ipc","model_ipc","f2_i_mpki","model_i_mpki","f2_d_mpki","model_d_mpki"
  for(k=1;k<=n;k++){
    p=order[k]; count=p=="boot"?3:9
    off=median(seconds,p "off",count); on=median(seconds,p "on",count)
    if(!model[p,"on"] || !model[p,"off"])fail()
    printf "%s\t%.6f\t%.6f\t%.3f\t%.3f",p,off,on,100*(1-on/off),100*(1-model[p,"on"]/model[p,"off"])
    if(p=="boot"){print "","NA","NA","NA","NA","NA","NA";continue}
    printf "\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\n",inst[p]/c[p],ipc[p],1000*im[p]/inst[p],i[p],1000*dm[p]/inst[p],d[p]
  }
}
