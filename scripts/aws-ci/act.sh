#!/usr/bin/env bash
# ACT I+M smoke or one full-regression.yml shard on a disposable worker.
# Usage: bash /tmp/slopcore-act.sh VECTOR [smoke|SHARD]
set -euo pipefail
gcc_url=https://github.com/riscv-collab/riscv-gnu-toolchain/releases/download/2026.08.27/riscv64-elf-ubuntu-24.04-gcc.tar.xz
gcc_sha=fe7dadf99dfaee59855b4be5f8d491dc66593bec295090e155a3ec51f0d14f56

act_extensions() {
  [[ ($# == 1 || $# == 2) && ($1 == 0 || $1 == 1) ]] || return 1
  local shard=${2-smoke}
  if [[ $shard == smoke ]]; then echo I,M; return; fi
  [[ $shard =~ ^[a-z0-9-]+$ && ($1 == 1 || $shard != vector-*) ]] || return 1
  awk -v shard="$shard" '$1 == shard {
      $1 = ""; gsub(/ /, ""); print; found++
      if ($0 !~ /^[A-Za-z0-9]+(,[A-Za-z0-9]+)*$/) bad = 1
    } END { exit bad || found != 1 }' sw/act4-core/suites.txt
}

# An incomplete build can still produce a consistent SHA256SUMS and a
# green CSV. Match every selected source path, then every result by name.
# The runner checks file digests and reports waived failures. Check their
# names literally here as well. Smoke has no waivers or omitted sources.
check_act() {
  local waivers=/dev/null omitted=/dev/null smoke=1
  if [[ -n ${4:-} ]]; then waivers=$4/waivers.txt; omitted=$4/no_elf.txt; smoke=0; fi
  awk -v smoke="$smoke" '
    FILENAME == ARGV[1] { if (NF > 1 && !/^#/) waived[$1] = 1; next }
    FILENAME == ARGV[2] { if (NF && !/^#/) excluded[$1] = 1; next }
    FILENAME == ARGV[3] {
      if (smoke) {
        if ($0 ~ /^tests\/rv64i\/I\//) i++
        else if ($0 ~ /^tests\/rv64i\/M\//) m++
        else bad = 1
      }
      sub(/^tests\//, "./")
      sub(/\.S$/, ".elf")
      if (files[$0]++) bad = 1
      total++
      next
    }
    FILENAME == ARGV[4] {
      if (NF != 2 || !files[$2]) bad = 1
      delete files[$2]
      name = $2
      sub(/^.*\//, "", name)
      sub(/\.elf$/, "", name)
      if (excluded[name] || names[name]++) bad = 1
      next
    }
    FNR == 1 { if ($0 != "test,result,cycles") bad = 1; next }
    {
      if (split($0, row, ",") != 3 || !names[row[1]] ||
          !(row[2] == "PASS" || (row[2] == "FAIL" && waived[row[1]])) ||
          row[3] !~ /^[1-9][0-9]*$/ || row[3]+0 > 5000000) bad = 1
      delete names[row[1]]
      rows++
    }
    END { exit bad || !total || rows != total || (smoke && (!i || !m)) }
  ' "$waivers" "$omitted" "$1" "$2" "$3"
}

if [[ ${BASH_SOURCE[0]} != "$0" ]]; then return 0; fi
if [[ -z ${CODEBUILD_BUILD_ID:-} || $EUID != 0 ]]; then
  echo "slop-ci: use a disposable CodeBuild worker" >&2
  exit 1
fi
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh
[[ -f sim/Makefile && -f rtl/core/slop_pkg.sv && $(git rev-parse --show-toplevel) == "$PWD" ]] ||
  fail "run from the Slopcore checkout root"
[[ ${CODEBUILD_RESOLVED_SOURCE_VERSION:-} =~ ^[0-9a-f]{40}$ &&
   $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] || fail "wrong checkout"

extensions=$(act_extensions "$@") || fail "expected VECTOR (0 or 1) and an optional compatible ACT shard"
shard=${2-smoke}
echo "slop-ci: ACT $shard VECTOR=$1 extensions=$extensions"
unset SHARD EXTENSIONS MMU VERILATOR_ROOT
export VECTOR=$1 COMPILER=clang COV=0 BJOBS=4 VJOBS=1 DEBIAN_FRONTEND=noninteractive
packages=(build-essential verilator ccache clang zlib1g-dev curl git perl xz-utils)
apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
"${apt[@]}" update -qq
"${apt[@]}" install -y --no-install-recommends "${packages[@]}"
dpkg-query -W "${packages[@]}"
guard_python

# Fresh workspace for the compiler, ACT checkout, Sail and generated ELFs.
work=$(mktemp -d /tmp/slop-act.XXXXXXXX)
git worktree add --quiet --detach "$work/src" "$CODEBUILD_RESOLVED_SOURCE_VERSION"
cd "$work"
curl -fsSL --retry 5 "$gcc_url" -o gcc.tar.xz
echo "$gcc_sha  gcc.tar.xz" | sha256sum -c -
mkdir gcc
tar -xJf gcc.tar.xz -C gcc
rm gcc.tar.xz
gcc=$(find "$work/gcc" -path '*/bin/riscv64-unknown-elf-gcc' -print -quit)
[[ -x $gcc ]] || fail "missing pinned GCC"
export PATH="${gcc%/*}:$PATH"
"$gcc" --version

cd src
GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null bash scripts/setup.sh --fetch-act
act=third_party/riscv-arch-test
grep -Fxq "# riscv-arch-test $(git -C "$act" rev-parse HEAD)" tools/act-generator/checksums.txt ||
  fail "ACT revision differs from the pin for generated tests"
elfs=$act/work/slop-core-v$VECTOR/elfs
config=
benches=(core_tb)
if [[ $shard == smoke ]]; then
  git -C "$act" ls-files -- 'tests/rv64i/I/*.S' 'tests/rv64i/M/*.S' > act-sources
  EXTENSIONS=I,M JOBS=4 bash scripts/build_act4_core.sh
else
  SHARD="$shard" JOBS=4 bash scripts/build_act4_core.sh
  # List mode re-selects the applicable tests from the pinned and generated
  # sources, using the same configuration and no_elf.txt as the compiler.
  config=sw/act4-core
  if [[ $VECTOR == 0 ]]; then config=build/act4-core-v0; fi
  build/tools/act-tests "$act" "$config" "$extensions" | sed 's|^|tests/|; s|$|.S|' > act-sources
  benches+=(core_tb_fpga core_tb_ooo core_tb_ooo_fpga)
fi

# Build once. Each bench gets four processes and the same set of ELFs.
# Finish the remaining benches on failure, like the GitHub matrix.
for tb in "${benches[@]}"; do make -C sim "../build/sim-v$VECTOR/$tb"; done
failed=()
for tb in "${benches[@]}"; do
  echo "slop-ci: ACT $shard VECTOR=$VECTOR $tb"
  log=act-$tb
  if [[ $shard == smoke ]]; then log=build-ci-act; fi
  if ! bash sim/run_act_core_par.sh "build/sim-v$VECTOR/$tb" "$log.csv" "$elfs" 4 2>&1 | tee "$log.log" ||
     ! check_act act-sources "$elfs/SHA256SUMS" "$log.csv" "$config"; then
    echo "slop-ci: incomplete or failed ACT $shard $tb" >&2
    failed+=("$tb")
  fi
done
[[ ${#failed[@]} == 0 ]] || fail "ACT $shard failures: ${failed[*]}"
echo "slop-ci: PASS act $VECTOR"
