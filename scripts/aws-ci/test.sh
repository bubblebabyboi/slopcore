#!/usr/bin/env bash
# Check log acceptance and the local execution guard. No builds or package changes.
set -euo pipefail
worker=$(dirname "$0")/run.sh
# shellcheck source=scripts/aws-ci/run.sh
source "$worker"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if env -u CODEBUILD_BUILD_ID bash "$worker" rtl >"$tmp/log" 2>&1; then fail "unguarded build"; fi
grep -q 'disposable CodeBuild worker' "$tmp/log"
cat >"$tmp/pass" <<'LOG'
PASS [vector] vec.bin --mem-seed 1: 340 cycles, 80 on the in-order core (0.1 s)
directed tests of the out-of-order core [vector, VECTOR=1]: 1 of 1 runs pass
PASS [vector-fpga] trap_misalign.bin 100000 --expect-trap 4 --mem-lat 1:6 --mem-gap 2 --mem-ready 70 +slop_slower_random +verilator+seed+1 --mem-seed 197: 40 cycles, 22 on the in-order core (0.012 s)
PASS [vector-fpga] vec.bin --mem-seed 1: 380 cycles, 80 on the in-order core (0.1 s)
directed tests of the out-of-order core [vector-fpga, VECTOR=1]: 2 of 2 runs pass
LOG
check_vector "$tmp/pass"
for edit in '3d' '3p' '3s/197/79/' '3s/seed+1/seed+2/' '3s/, 22 on the in-order core//' \
    '1d' '2d' '4d' '5d' '5s/2 of 2/1 of 2/' '5s/2 of 2/3 of 3/'; do
  sed "$edit" "$tmp/pass" >"$tmp/bad"
  if check_vector "$tmp/bad"; then fail "accepted $edit"; fi
done
for vector in 0 1; do
  awk -v v="$vector" 'BEGIN {
    print "run_ooo.sh: every run is in exactly one part"
    print "riscv-tests rv64ui+um+ua+uf+ud+uc+mi+si: 123/123 PASS, 0 FAIL"
    print "random programs: 30 on 5 builds, 0 failed"
    n = (v ? 1026 : 979)
    for (f = 0; f <= 1; f++) {
      tag = f ? "fpga" : "open"
      extra = f ? " +slop_slower_random +verilator+seed+1" : ""
      for (i = 1; i <= n; i++)
        print "PASS [" tag "] test" i ".bin --mem-lat 1:6 --mem-gap 2 --mem-ready 70" extra " --mem-seed " i ": 42 cycles (0 s)"
      print "directed tests of the out-of-order core [" tag ", VECTOR=" v "]: " n " of " n " runs pass"
    }
  }' >"$tmp/pass"
  check_scalar "$vector" "$tmp/pass"
  sed -n '/\[open/ {s/\[open/[alone/g;s/--mem-lat 1:6 --mem-gap 2 --mem-ready 70/+slop_slower=ff/g;p;}' "$tmp/pass" >"$tmp/alone"
  check_alone "$vector" "$tmp/pass" "$tmp/alone"
  for edit in '2d' '3p' '5s/ff/ef/' '1s/test1/test2/' '4s/seed 4/seed 3/' '/core .alone,/d'; do
    sed "$edit" "$tmp/alone" >"$tmp/bad"
    if check_alone "$vector" "$tmp/pass" "$tmp/bad"; then fail "alone accepted $edit"; fi
  done
  for edit in '1d' '2d' '3s/30/27/' '5d' '5p' '5s/seed 2/seed 1/' '5s/test2/test1/' \
      's/+seed+1/+seed+2/' '/core .fpga,/d' 's/runs pass/runs fail/'; do
    sed "$edit" "$tmp/pass" >"$tmp/bad"
    if check_scalar "$vector" "$tmp/bad"; then fail "scalar accepted $edit"; fi
  done
done
list=$(dirname "$0")/../../sim/riscv_tests_smoke.txt
awk 'BEGIN {print "test,result,cycles"} {print $1 ",PASS,10"}' "$list" >"$tmp/smoke"
check_smoke "$list" "$tmp/smoke"
for edit in '2d' '2s/PASS/FAIL/' '2s/simple/add/'; do
  sed "$edit" "$tmp/smoke" >"$tmp/bad"
  if check_smoke "$list" "$tmp/bad"; then fail "smoke accepted $edit"; fi
done

# The parallel runner labels each pass with the program name. The same
# binary can run repeatedly with different arguments, in arbitrary order.
# shellcheck source=scripts/aws-ci/directed.sh
source "$(dirname "$0")/directed.sh"
# shellcheck source=scripts/aws-ci/soc.sh
source "$(dirname "$0")/soc.sh"
# shellcheck source=scripts/aws-ci/spike.sh
source "$(dirname "$0")/spike.sh"
for mode in inorder ooo fpga; do
  CI_SEEDS='' CI_DAY=2026-12-30 spike_plan 0 "$mode"
  [[ ${ranges[*]} == '1-100 2191700-2191799' && ${directed[*]} == '1 871849687 21917' ]]
  CI_SEEDS=1-200 CI_DAY=2026-12-30 spike_plan 1 "$mode"
  [[ ${ranges[*]} == 1-200 && ${builds[0]} == core_tb ]]
done
if CI_SEEDS=1-999999 CI_DAY=2026-12-30 spike_plan 1 fpga; then fail "unexpected seeds"; fi
if CI_DAY=2026-02-29 spike_plan 0 ooo; then fail "invalid day"; fi
cd "$tmp"
cat >spike <<'LOG'
random programs: 300 on 3 builds and Spike, 0 failed
  887625  instructions compared with Spike
47 of 47 kinds of instructions, CSRs and situations
LOG
spike_results spike 300 3 1
for edit in '1s/300/297/' '2d' '3d' '3s/^47/46/'; do
  sed "$edit" spike >bad
  if spike_results bad 300 3 1; then fail "accepted Spike $edit"; fi
done
VECTOR=1
dir=build/sim-v1/par_rand
mkdir -p "$dir" build/examples-v1
for seed in 1 2; do
  cmd="irq.bin 100 --mem-lat 1:6 --mem-gap 2 --mem-ready 70 --mem-seed $seed"
  echo "[rand] core_tb $cmd" >>"$dir/list.log"
  echo "test.dat $cmd" >>"$dir/jobs"
  echo "PASS irq.bin" >>"$dir/results"
  echo "CORE TB PASS irq.bin (99 cycles)" >"$dir/$seed.log"
done
echo "directed suite [rand, VECTOR=1]: 2 of 2 runs pass" >out
check_directed rand out
for file in jobs results 2.log; do
  mv "$dir/$file" saved
  head -1 saved >"$dir/$file"
  if [[ $file == 2.log ]]; then echo 'CORE TB PASS other.bin (1 cycles)' >"$dir/$file"; fi
  if check_directed rand out; then fail "accepted incomplete $file"; fi
  mv saved "$dir/$file"
done
awk 'BEGIN {
  for (i=0; i<10; i++) print "FPGA TOP TB PASS run " i
  print "L2: 15 hits, 7 misses, 0 write-backs"
  print "FPGATOP-F2 EXAMPLE PASS hbm_touch (at 3 cycles, 1 s)"
  print "make FPGA_AXI_ARGS=\"--axi-gap 2 --no-l2\""
  print "FPGATOP-F2 EXAMPLE PASS hbm_touch (at 3 cycles, 1 s)"
}' >soc
hbm=build/examples-v1/hbm_touch.fpgatop-f2.log
echo "FPGA TOP TB PASS run 0" >"$hbm"
soc_results fpgatop-l2-1024 soc
for edit in '1d' '11d' '12d' '13d' '14d'; do
  sed "$edit" soc >bad
  if soc_results fpgatop-l2-1024 bad; then fail "accepted SoC $edit"; fi
done
echo "L2: 2 hits, 4 misses, 0 write-backs" >>"$hbm"
if soc_results fpgatop-l2-1024 soc; then fail "L2 still active"; fi
echo "CodeBuild worker log checks passed"
