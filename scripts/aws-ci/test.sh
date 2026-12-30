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
echo "CodeBuild worker log checks passed"
