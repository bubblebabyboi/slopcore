#!/usr/bin/env bash
# Build the official RISC-V tests (ACT4, riscv-arch-test) for the
# in-house core, as described in sw/act4-core/. Building only: the ELFs
# land in third_party/riscv-arch-test/work/slop-core/elfs/ and are then
# run on the core by sim/run_act_core_par.sh. tools/act-tests chooses
# and builds them; the Sail reference model supplies the expected
# results, each ELF checks itself and reports via the HTIF tohost halt.
#
# What to build: SHARD=<name>, a line of sw/act4-core/suites.txt, or
# EXTENSIONS=<suite,...> (default I,M). JOBS: compile and Sail jobs
# (default: one per CPU).
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=sw/act4-core
if [ -n "${SHARD:-}" ]; then
  # Everything after the name, so a space after a comma drops no suite.
  EXTENSIONS=$(awk -v s="$SHARD" '$1 == s { $1 = ""; gsub(/ /, ""); print }' $CONFIG/suites.txt)
  [ -n "$EXTENSIONS" ] || { echo "no shard '$SHARD' in $CONFIG/suites.txt" >&2; exit 1; }
fi
EXTENSIONS=${EXTENSIONS:-I,M}
ACT=third_party/riscv-arch-test
SAIL=third_party/sail/bin/sail_riscv_sim
[ -d "$ACT/tests" ] || { echo "fetch riscv-arch-test first: ./scripts/setup.sh --fetch-act"; exit 1; }
[ -x "$SAIL" ] || { echo "install Sail 0.15 into third_party/sail"; exit 1; }
GCC=$(command -v riscv64-unknown-elf-gcc || command -v riscv64-elf-gcc) ||
  { echo "install a RISC-V bare-metal GCC (riscv64-unknown-elf- or riscv64-elf-)" >&2; exit 1; }

scripts/generate_act_tests.sh "$EXTENSIONS"
make -s build/tools/act-tests
# Nothing of an earlier build stays: it may be of another configuration.
rm -rf "$ACT/work/slop-core"
build/tools/act-tests "$ACT" $CONFIG "$EXTENSIONS" \
  "$ACT/work/slop-core" "$GCC" "$SAIL" "${JOBS:-$(getconf _NPROCESSORS_ONLN)}"

# What was built: run_act_core_par.sh runs exactly this.
cd "$ACT/work/slop-core/elfs"
find . -name '*.elf' | sort | xargs sha256sum > SHA256SUMS
echo "ELFs: $(wc -l < SHA256SUMS) in $ACT/work/slop-core/elfs/"
