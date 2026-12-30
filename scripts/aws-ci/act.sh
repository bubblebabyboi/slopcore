#!/usr/bin/env bash
# core-regression.yml ACT I+M smoke, one disposable CodeBuild worker per VECTOR.
set -euo pipefail
gcc_url=https://github.com/riscv-collab/riscv-gnu-toolchain/releases/download/2026.08.27/riscv64-elf-ubuntu-24.04-gcc.tar.xz
gcc_sha=fe7dadf99dfaee59855b4be5f8d491dc66593bec295090e155a3ec51f0d14f56

# All RV64I and M sources in this ACT pin apply to both configurations.
# Check against the source list: an incomplete build can still produce a
# consistent SHA256SUMS and a green CSV. Neither smoke suite has waivers.
check_act() {
  awk '
    FILENAME == ARGV[1] {
      if ($0 ~ /^tests\/rv64i\/I\//) i++
      else if ($0 ~ /^tests\/rv64i\/M\//) m++
      else bad = 1
      sub(/^tests\//, "./")
      sub(/\.S$/, ".elf")
      if (files[$0]++) bad = 1
      next
    }
    FILENAME == ARGV[2] {
      if (NF != 2 || !files[$2]) bad = 1
      delete files[$2]
      name = $2
      sub(/^.*\//, "", name)
      sub(/\.elf$/, "", name)
      if (names[name]++) bad = 1
      next
    }
    FNR == 1 { if ($0 != "test,result,cycles") bad = 1; next }
    {
      if (split($0, row, ",") != 3 || !names[row[1]] || row[2] != "PASS" ||
          row[3] !~ /^[1-9][0-9]*$/ || row[3]+0 > 5000000) bad = 1
      delete names[row[1]]
      rows++
    }
    END { exit bad || !i || !m || rows != i + m }
  ' "$1" "$2" "$3"
}

if [[ ${BASH_SOURCE[0]} != "$0" ]]; then return 0; fi
if [[ -z ${CODEBUILD_BUILD_ID:-} || $EUID != 0 ]]; then
  echo "slop-ci: use a disposable CodeBuild worker" >&2
  exit 1
fi
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh
[[ $# == 1 && ($1 == 0 || $1 == 1) ]] || fail "expected VECTOR (0 or 1)"
[[ -f sim/Makefile && -f rtl/core/slop_pkg.sv && $(git rev-parse --show-toplevel) == "$PWD" ]] ||
  fail "run from the Slopcore checkout root"
[[ ${CODEBUILD_RESOLVED_SOURCE_VERSION:-} =~ ^[0-9a-f]{40}$ &&
   $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] || fail "wrong checkout"

unset SHARD MMU VERILATOR_ROOT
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
git -C "$act" ls-files -- 'tests/rv64i/I/*.S' 'tests/rv64i/M/*.S' > act-sources
elfs=$act/work/slop-core-v$VECTOR/elfs
EXTENSIONS=I,M JOBS=4 bash scripts/build_act4_core.sh
make -C sim "../build/sim-v$VECTOR/core_tb"
bash sim/run_act_core_par.sh "build/sim-v$VECTOR/core_tb" build-ci-act.csv "$elfs" 4
check_act act-sources "$elfs/SHA256SUMS" build-ci-act.csv || fail "incomplete or failed ACT I+M smoke"
echo "slop-ci: PASS act $VECTOR"
