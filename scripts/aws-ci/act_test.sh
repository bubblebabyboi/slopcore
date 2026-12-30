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
[[ $(act_extensions 0) == I,M && $(act_extensions 1 smoke) == I,M ]]
while read -r shard suites; do
  [[ $shard && $shard != \#* ]] || continue
  [[ $(act_extensions 1 "$shard") == "${suites// /}" ]]
  if [[ $shard == vector-* ]]; then
    if act_extensions 0 "$shard"; then echo "accepted $shard with VECTOR=0"; exit 1; fi
  else
    [[ $(act_extensions 0 "$shard") == "${suites// /}" ]]
  fi
done < sw/act4-core/suites.txt
if act_extensions 1 unknown || act_extensions 1 '' || act_extensions 2 scalar ||
   act_extensions 1 smoke extra || act_extensions; then echo "accepted invalid ACT request"; exit 1; fi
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

# A waived failure still needs a result with a valid cycle count. An omitted
# test must never appear, even if the manifest and CSV agree.
echo 'M-div-00 example waiver' > waivers.txt
: > no_elf.txt
sed '3s/PASS/FAIL/' csv > waived
check_act src sums waived .
if check_act src sums waived; then echo "applied a waiver in smoke"; exit 1; fi
for edit in '2s/PASS/FAIL/' '3s/121//' '3s/FAIL/SKIP/' '3d' '2p'; do
  sed "$edit" waived > bad
  if check_act src sums bad .; then echo "accepted full ACT edit $edit"; exit 1; fi
done
echo 'M-div-000 similar name' > waivers.txt
if check_act src sums waived .; then echo "waived the wrong test"; exit 1; fi
echo 'M-div-00' > no_elf.txt
if check_act src sums csv .; then echo "accepted no_elf entry"; exit 1; fi
if check_act src missing partial .; then echo "accepted incomplete shard"; exit 1; fi
head -1 src > single
check_act single missing partial .
echo "ACT smoke and shard checks PASS"
