# Combine the separate, untimed miss counts. Reject partial or reordered rows.
BEGIN {
  OFS="\t"
  n=split("instructions map_records instructions_without_map data_without_map icache.64K.8way.used icache.128K.8way.used dcache.32K.8way.used dcache.64K.8way.used dcache.128K.8way.used tlbselective.32+2048",keys," ")
  print "mapping","window","instructions","map_records","insn_without_map","data_without_map","i64","i128","d32","d64","d128","walks"
}
FNR==1 {
  if (NR!=1 && prev!=n) exit 1
  f=FILENAME
  sub(/^.*\//,"",f)
  if (f !~ /^(recorded|virtual)-(gcc|gzip|python|ssh|boot)-[1-9]\.counts$/ || seen[f]++) exit 1
  sub(/\.counts$/,"",f)
  sub(/-/,OFS,f)
  row=f
}
{
  if (NF!=2 || $1!=keys[FNR] || $2 !~ /^[0-9]+$/ || (FNR==1 && $2!=10000001)) exit 1
  row=row OFS $2
  prev=FNR
  if (FNR==n) print row
}
END { if (NR!=90*n || prev!=n) exit 1 }
