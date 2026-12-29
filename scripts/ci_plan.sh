#!/usr/bin/env bash
# What does a pull request have to test? For the job "Plan" of core-regression.yml.
#
#   scripts/ci_plan.sh all            every group of jobs, NAME=true
#   scripts/ci_plan.sh BASE           NAME=true or false, from what changed since commit BASE
#   scripts/ci_plan.sh --check NAME   after a job of that group: did it read a file that the
#                                     plan says it does not? Then the plan is wrong.
#
# When in doubt a test runs: a file that no rule knows starts the unit benches and the
# programs of the core. The other groups are more tests for some files; at night all run.
# shellcheck disable=SC2034  # the lists below are read as ${!name}
set -euo pipefail
cd "$(dirname "$0")/.."

# How the jobs themselves work: everything runs.
ci='\.github/workflows/(core-regression|directed)\.yml|\.github/actions/|scripts/ci_'

# Read by none of these jobs: documents, the other workflows and what only they test
# (formal proofs, ACT, Linux, TestFloat, lint, `make test`).
elsewhere='docs/|[^:]*\.md$|LICENSE$|\.gitignore$|Makefile$'
elsewhere+='|\.github/workflows/(clean-install|compliance|debian-qemu|formal|full-regression|random-programs|regression)\.yml'
elsewhere+='|tb/formal/|regs/|scripts/|sw/(act4-core|linux|qemu|testfloat)/|tools/(act-generator|act-tests|linux-check)/'
# Firmware, host programs and benchmarks. They have the groups examples, crypto, l2, image.
elsewhere+='|fpga/|sw/(bench|examples|fpga-tests|sdk|soc-tests)/|tools/benchmarks/'

# The unit benches load no program.
not_unit="$elsewhere|sw/|tools/random-programs/"
# The bridge runs in the unit job, only for changes to its RTL, bench or build.
bridge='rtl/fpga/slop_mbus_axi4\.sv$|tb/cpp/(axi_bridge_tb\.cpp|axi4_slave_model\.h)$|sim/Makefile$'
# These run on slop_cpu alone, without the SoC around it. Of the benches in tb/cpp they
# have core_tb and vec_tb; the names here are those of the others.
not_code="$elsewhere|rtl/(fpga|soc)/"
not_code+='|tb/cpp/(alu|axi|bext|bpred|crypto|csr|dcache|decoder|fpga|fpu|icache|jpred|l2cache|mmu|muldiv|ooo|plic|regfile|rvc|slop_host|soc|tlb2)[a-z0-9_]*\.(cpp|h|vlt)$'

# What every program goes through: these run the SDK examples and the F2 image.
core='rtl/core/slop_(pkg|decoder|csr|fpu)\.sv|rtl/ooo/slop_ooo_(core|head|decode)\.sv'
l2='rtl/(fpga|soc)/|rtl/core/slop_(pkg|.cache|cache_pkg|bus_arb|cpu)|rtl/ooo/slop_ooo_dcache|sw/(fpga|soc)-tests/|fpga/host/|tb/cpp/(fpga_|slop_host|axi4_slave_model)|sim/Makefile:.*(fpga|FPGA|l2|L2|slop.host)'
reference='rtl/core/slop_(pkg|core|fetch|dcache|alu|bext|regfile|fpregfile)\.sv|tools/random-programs/'
examples="$core|"'sw/(sdk|examples|soc-tests|bench)/|rtl/soc/|tools/benchmarks/|sim/perf\.mk|rtl/core/slop_perf|tb/cpp/soc_|scripts/qemu_slop_boot\.sh|sim/Makefile:.*(example|EXAMPLE|soc_rtl|crypto-header)'
crypto='sw/sdk/|sw/core-tests/gen_random|sw/examples/aes/|rtl/core/slop_(aes|bext|clmul|crypto)|rtl/ooo/slop_ooo_slow|rtl/fpga/slop_fpga_top|scripts/qemu_slop_boot\.sh|sim/Makefile:.*(crypto|CRYPTO|aes)'
# fpga/scripts/rtl_files.tcl reads the SoC file list when it builds the F2 image.
image="$core|$l2|fpga/|rtl/slop_soc_files\.mk$"

if [ "${1-}" = --check ]; then
  not=not_$2
  [ -n "${!not-}" ] || { echo "no such group with a list: $2"; exit 1; }
  # Whoever reads a file for the first time after the checkout sets its time of access.
  # shellcheck disable=SC2185  # the paths come with -files0-from
  read=$(git ls-files -z | find -files0-from - -maxdepth 0 -type f -printf '%A@ %T@ %p\n' |
    awk '$1 > $2 { print $3 }' | sort)
  [ -n "$read" ] || { echo "no file was read? This disk does not keep the time of access"; exit 1; }
  echo "read:"; cut -d/ -f1-2 <<< "$read" | sort | uniq -c
  if wrong=$(grep -E "^(${!not})" <<< "$read" | grep -vE '\.md$|^\.gitignore$|^scripts/ci_'); then
    echo "::error::scripts/ci_plan.sh says that these files do not concern this job, but it has read them:"
    echo "$wrong"
    exit 1
  fi
  exit 0
fi

names='unit bridge code reference examples crypto l2 image'
if [ "$1" = all ]; then
  for name in $names; do echo "$name=true"; done
  exit
fi

# sim/Makefile has the recipes of all jobs, so its changed lines count, too.
files=$(git diff --no-renames --name-only "$1"
  git diff --no-renames -U0 "$1" -- sim/Makefile | sed -n 's/^[-+]/sim\/Makefile:/p')
echo "$files" >&2
for name in $names; do
  not=not_$name
  status=0
  if [ -n "${!not-}" ]; then
    # something is left when the files that do not concern it are gone
    grep -qE "^($ci)" <<< "$files" || grep -qvE "^(${!not})" <<< "$files" || status=$?
  else
    grep -qE "^($ci|${!name})" <<< "$files" || status=$?
  fi
  case $status in
    0) echo "$name=true" ;;
    1) echo "$name=false" ;;
    *) exit 1 ;;  # a mistake in the pattern
  esac
done
