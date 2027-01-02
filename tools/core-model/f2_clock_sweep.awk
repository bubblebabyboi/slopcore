# Usage: awk -f f2_clock_sweep.awk windows.tsv
# Sum cycles over all nine matched windows of each benchmark before dividing.
BEGIN {
  FS = "\t"
  split("boot gcc gzip python ssh", names, " ")
  split("84 90 101 108", latency, " ")
  for (i = 1; i <= 5; ++i) valid[names[i]] = 1
  for (i = 1; i <= 4; ++i) config["f2-v2-l2 lat=" latency[i]] = i
}
function reject(reason) {
  print "clock study row " NR ": " reason > "/dev/stderr"
  bad = 1
  exit 1
}
NR == 1 {
  if (NF != 10 || $1 != "configuration" || $2 != "trace" || $3 != "instructions" || $4 != "cycles")
    reject("unexpected columns")
  next
}
{
  if (NF != 10 || !($1 in config) || split($2, id, "-") != 2 || !(id[1] in valid) ||
      id[2] !~ /^[1-9]$/ || $3 !~ /^10000001$/ || $4 !~ /^[1-9][0-9]*$/)
    reject("unexpected model, window or count")
  for (k = 5; k <= 10; ++k) if ($k !~ /^[0-9]+$/) reject("invalid counter")
  if (seen[$1,$2]++) reject("repeated window")
  cycles[id[1],config[$1]] += $4
}
END {
  if (bad) exit 1
  if (NR != 181) reject("expected all 45 windows at four memory latencies")
  print "| Program | 250 MHz cycles | 266⅔ MHz cycles | 300 MHz cycles | 322.265625 MHz cycles | Gain at 266⅔ | Gain at 300 | Gain at 322.265625 |"
  print "|---|---:|---:|---:|---:|---:|---:|---:|"
  for (i = 1; i <= 5; ++i) {
    name = names[i]
    base = cycles[name,1]
    printf "| %s | %d | %d | %d | %d | %+.2f%% | %+.2f%% | %+.2f%% |\n", name, base, \
      cycles[name,2], cycles[name,3], cycles[name,4], 100 * ((16/15)*base/cycles[name,2]-1), \
      100 * (1.2*base/cycles[name,3]-1), 100 * ((165/128)*base/cycles[name,4]-1)
  }
}
