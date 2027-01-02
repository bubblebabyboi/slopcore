# One row per endpoint from get_timing_paths -delay_type max -nworst 1
# -max_paths 60000 -slack_lesser_than 0. The second file is report_timing
# for the 250 worst raw_clk -> raw_clk endpoints on this same route.
# Run from the directory containing both files, once per route.
BEGIN {FS="[ \t]+"}
function fail(msg) {bad=1;print msg >"/dev/stderr";exit 1}
function unit(name,part) {
  if (name !~ /^WRAPPER\/CL\/SLOP\/u_top\//) return "other"
  sub(/^WRAPPER\/CL\/SLOP\/u_top\//,"",name)
  sub(/^u_soc\/u_cpu\/(u_core\/)?/,"",name)
  split(name,part,"/")
  if (part[1] ~ /^(u_pages|g_mmu[.]u_mmu)$/) return "mmu"
  if (part[1] ~ /^(u_fetch|u_decode|u_rename)$/) return "front"
  if (part[1] ~ /^(u_icache|u_dcache)$/) return "l1"
  if (part[1] ~ /^(g_l2[.]u_l2|u_bridge)$/ || name ~ /^u_soc\/u_fabric\//) return "lower"
  if (part[1] ~ /^(u_exec|u_iq|u_sq|u_mem|u_fpu|u_slow)$/) return "execute"
  if (part[1] ~ /^(u_head|u_rob|u_csr)$/) return "commit"
  return "other"
}
NR==FNR {
  if (NF!=4 || $1 !~ /^-[0-9]+[.][0-9][0-9][0-9]$/ || $1>=0 || taken[$3]++) fail("invalid or duplicate endpoint")
  slack[$3]=sprintf("%.3f",$1)
  ++total
  ++dest[unit($3)]
  if (unit($2)!=unit($3))++cross
  if ($1<worst)worst=$1
  next
}
FNR==1{FS=" ";next}
/^Slack / {curr=sprintf("%.3f",$4+0);++n}
/^  Destination:/ {
  if (sample[$2]++ || !($2 in taken) || curr!=slack[$2]) fail("unexpected endpoint or slack in detailed report")
  ++pins
}
/^  Path Group:/ {if ($3!="raw_clk")fail("wrong domain");++clk}
/^  Requirement:/ {if ($2!="3.750ns")fail("wrong period");++periods}
/^  Data Path Delay:/ {
  if ($5!="(logic" || $8!="route" || $4+0<=0 || $6+0<=0 || $9+0<=0 ||
      ($4-$6-$9)>0.0011 || ($4-$6-$9)<-0.0011)fail("bad logic/route split")
  data+=$4;wire+=$9;++delays
}
/^  Clock Path Skew:/ {
  if ($4+0<0)++neg
  ++skews
}
END {
  if(bad)exit 1
  if (total<250 || total>=60000 || n!=250 || n!=pins || n!=clk || n!=periods || n!=delays || n!=skews)fail("incomplete inputs")
  printf "%d\t%.0f\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%.1f\t%d\n",total,1000*worst,dest["mmu"],dest["front"],dest["l1"],dest["lower"],dest["execute"],dest["commit"],dest["other"],cross,100*wire/data,neg
}
