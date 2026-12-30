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
echo "CodeBuild worker log checks passed"
