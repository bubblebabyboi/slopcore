#!/usr/bin/env bash
# Write the official tests that are not files in riscv-arch-test: all vector
# suites and 26 privileged ones. Suites that are there already are left out,
# so this does nothing for I or M.
#   scripts/generate_act_tests.sh <suite,...>
#
# For now this runs the suite's own generator, the last part of the official
# tests that needs Python (with mise and uv). Our generator in C++ will write
# the same files (#255): then its call replaces this script, and
# .github/actions/act4-generated goes too.
set -euo pipefail
cd "$(dirname "$0")/../third_party/riscv-arch-test"
# One empty file for each suite that is complete, for this version only.
DONE=work/generated-$(git rev-parse HEAD)
missing=()
for e in ${1//,/ }; do
  [ -f "$DONE/$e" ] || [ -n "$(git ls-files "tests/*/$e/*")" ] || missing+=("$e")
done
[ ${#missing[@]} -gt 0 ] || exit 0
echo "Not in riscv-arch-test, to be generated: ${missing[*]}"
command -v mise >/dev/null || { echo "their generator needs mise (https://mise.jdx.dev)" >&2; exit 1; }
mise trust -q
# The stamps do not depend on EXTENSIONS: without this, a second set of suites
# would not be generated.
rm -f work/stamps/*.stamp
mise exec -- make tests EXTENSIONS="$(IFS=,; echo "${missing[*]}")"
mkdir -p "$DONE"
(cd "$DONE" && touch "${missing[@]}")
