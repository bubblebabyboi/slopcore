#!/usr/bin/env bash
# Build the official RISC-V tests (ACT4, riscv-arch-test) for the
# in-house core, as described in sw/act4-core/. Building only: the ELFs
# land in third_party/riscv-arch-test/work/slop-core-v<VECTOR>/elfs/ and are
# then run on the core by sim/run_act_core_par.sh. tools/act-generator writes
# the tests that are not files in riscv-arch-test, tools/act-tests chooses
# and builds all of them; the Sail reference model supplies the expected
# results, each ELF checks itself and reports via the HTIF tohost halt.
#
# What to build: SHARD=<name>, a line of sw/act4-core/suites.txt, or
# EXTENSIONS=<suite,...> (default I,M). VECTOR=1 or 0: for the core with or
# without the vector unit (default: the one of rtl/core/slop_pkg.sv). JOBS:
# compile and Sail jobs (default: one per CPU).
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=sw/act4-core
VECTOR=${VECTOR:-$(sed -n 's/^ *localparam int unsigned VECTOR = \([01]\);.*/\1/p' rtl/core/slop_pkg.sv)}
[[ $VECTOR = [01] ]] || { echo "VECTOR must be 0 or 1, not '$VECTOR'" >&2; exit 1; }
if [ -n "${SHARD:-}" ]; then
  # Everything after the name, so a space after a comma drops no suite.
  EXTENSIONS=$(awk -v s="$SHARD" '$1 == s { $1 = ""; gsub(/ /, ""); print }' $CONFIG/suites.txt)
  [ -n "$EXTENSIONS" ] || { echo "no shard '$SHARD' in $CONFIG/suites.txt" >&2; exit 1; }
  [[ $VECTOR = 1 || $SHARD != vector-* ]] || { echo "shard '$SHARD' needs VECTOR=1" >&2; exit 1; }
fi
EXTENSIONS=${EXTENSIONS:-I,M}
ACT=third_party/riscv-arch-test
OUT=$ACT/work/slop-core-v$VECTOR
SAIL=third_party/sail/bin/sail_riscv_sim
[ -d "$ACT/tests" ] || { echo "fetch riscv-arch-test first: ./scripts/setup.sh --fetch-act"; exit 1; }
[ -x "$SAIL" ] || { echo "install Sail 0.15 into third_party/sail"; exit 1; }
GCC=$(command -v riscv64-unknown-elf-gcc || command -v riscv64-elf-gcc) ||
  { echo "install a RISC-V bare-metal GCC (riscv64-unknown-elf- or riscv64-elf-)" >&2; exit 1; }

scripts/generate_act_tests.sh "$EXTENSIONS"
make -s build/tools/act-tests
# Nothing of an earlier build stays: it may be of another configuration.
rm -rf "$OUT"
if [ "$VECTOR" = 0 ]; then
  # The same configuration without V: mstatus.VS is always 0, and the last
  # section, the parameters of vectors, is gone. Sail has its own switch for each.
  mkdir -p build/act4-core-v0
  cp $CONFIG/* build/act4-core-v0/
  sed -E -e '/name: (V|Zve[0-9a-z]+|Zvl[0-9]+b), /d' -e '/MUTABLE_MISA_V:/d' \
    -e 's/(MSTATUS_VS_LEGAL_VALUES:).*/\1 [0]/' -e '/- Vector \(stage 8\)$/,$d' \
    $CONFIG/slop-core.yaml > build/act4-core-v0/slop-core.yaml
  sed -e '/"V": {/,/}/s/"support_level": "Full"/"support_level": "Disabled"/' \
    -e 's/"vs_legal_states": "ExtContext_FourState"/"vs_legal_states": "ExtContext_Off"/' \
    $CONFIG/sail.json > build/act4-core-v0/sail.json
  CONFIG=build/act4-core-v0
  ! grep -E 'name: (V|Zv)|VS_LEGAL_VALUES: .*[1-3]|^ *(VLEN|ELEN):' $CONFIG/slop-core.yaml || exit 1
  [ "$(grep -cE '"support_level": "Disabled"|"vs_legal_states": "ExtContext_Off"' $CONFIG/sail.json)" = 2 ] ||
    { echo "$CONFIG/sail.json: V is not off" >&2; exit 1; }
fi
build/tools/act-tests "$ACT" $CONFIG "$EXTENSIONS" \
  "$OUT" "$GCC" "$SAIL" "${JOBS:-$(getconf _NPROCESSORS_ONLN)}"

# What was built: run_act_core_par.sh runs exactly this.
cd "$OUT/elfs"
find . -name '*.elf' | sort | xargs sha256sum > SHA256SUMS
echo "ELFs: $(wc -l < SHA256SUMS) in $OUT/elfs/"
