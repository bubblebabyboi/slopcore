#!/usr/bin/env bash
# Exercise the ACT acceptance checks offline. No tools downloaded or run.
set -euo pipefail
cd "$(dirname "$0")/../.."
# shellcheck source=scripts/aws-ci/act.sh
source scripts/aws-ci/act.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if env -u CODEBUILD_BUILD_ID bash scripts/aws-ci/act.sh 0 >"$tmp/log" 2>&1; then exit 1; fi
grep -q 'disposable CodeBuild worker' "$tmp/log"
# The compiler must stay in sync with the existing GitHub job.
for pin in "$gcc_url" "$gcc_sha"; do
  grep -Fq "$pin" .github/actions/riscv-toolchain/action.yml
done
cd "$tmp"
printf '%s\n' tests/rv64i/I/I-add-00.S tests/rv64i/M/M-div-00.S > src
printf '%064d  %s\n' 1 ./rv64i/I/I-add-00.elf 2 ./rv64i/M/M-div-00.elf > sums
printf '%s\n' test,result,cycles I-add-00,PASS,42 M-div-00,PASS,121 > csv
check_act src sums csv
for edit in '2d' '2p' '3s/div/add/' '3s/PASS/FAIL/' '3s/121/0/' '2s/42/5000001/' '1d'; do
  sed "$edit" csv > bad
  if check_act src sums bad; then echo "accepted CSV edit $edit"; exit 1; fi
done
sed '2s/rv64i/rv64e/' sums > bad
if check_act src bad csv; then echo "accepted RV64E ELF"; exit 1; fi
head -1 sums > missing
head -2 csv > partial
if check_act src missing partial; then echo "accepted missing M suite"; exit 1; fi
echo "ACT smoke checks PASS"
