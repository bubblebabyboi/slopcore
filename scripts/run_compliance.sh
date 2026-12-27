#!/usr/bin/env bash
# The official tests (ACT4, riscv-arch-test) on Sail, the reference model
# itself. It shows that the self-checking ELFs of scripts/build_act4_core.sh
# can pass, and says nothing about our hardware: the core runs them with
# sim/run_act_core_par.sh.
#   EXTENSIONS=<suite,...>   default I
set -euo pipefail
cd "$(dirname "$0")/.."
EXTENSIONS=${EXTENSIONS:-I} ./scripts/build_act4_core.sh
ELFS=third_party/riscv-arch-test/work/slop-core/elfs
SUMMARY=build/act-sail.log
: > $SUMMARY
for elf in $(awk '{ print $2 }' $ELFS/SHA256SUMS); do
  if third_party/sail/bin/sail_riscv_sim --config sw/act4-core/sail.json "$ELFS/$elf" > build/act-sail-test.log 2>&1; then
    echo "PASS $elf" >> $SUMMARY
  else
    { echo "FAIL $elf"; tail -20 build/act-sail-test.log; } | tee -a $SUMMARY
  fi
done
echo "ACT on Sail: $(grep -c '^PASS' $SUMMARY) passed, $(grep -c '^FAIL' $SUMMARY || true) failed ($SUMMARY)"
! grep -q '^FAIL' $SUMMARY
