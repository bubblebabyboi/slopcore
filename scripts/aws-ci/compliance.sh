#!/usr/bin/env bash
# Weekly ACT4 harness validation on Sail, with the same pins as the core jobs.
set -euo pipefail
[[ -n ${CODEBUILD_BUILD_ID:-} && $EUID == 0 ]] || { echo "use a disposable CodeBuild worker" >&2; exit 1; }
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh
# shellcheck source=scripts/aws-ci/act.sh disable=SC1091
source /tmp/slopcore-act.sh
[[ -f scripts/run_compliance.sh && $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] ||
  fail "wrong checkout"
export DEBIAN_FRONTEND=noninteractive
unset SHARD
apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
"${apt[@]}" update -qq
"${apt[@]}" install -y --no-install-recommends build-essential curl git perl xz-utils
guard_python
work=$(mktemp -d /tmp/slop-compliance.XXXXXXXX)
curl -fsSL --proto '=https' --retry 5 --max-time 600 "$gcc_url" -o "$work/gcc.tar.xz"
echo "$gcc_sha  $work/gcc.tar.xz" | sha256sum -c -
tar -xJf "$work/gcc.tar.xz" -C "$work"
gcc=$(find "$work" -path '*/bin/riscv64-unknown-elf-gcc' -print -quit)
[[ -x $gcc ]] || fail "missing pinned GCC"
export PATH="${gcc%/*}:$PATH"
GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null bash scripts/setup.sh --fetch-act
act=third_party/riscv-arch-test
grep -Fxq "# riscv-arch-test $(git -C "$act" rev-parse HEAD)" tools/act-generator/checksums.txt
git -C "$act" ls-files 'tests/rv64i/I/*.S' |
  sed 's|^tests/|PASS ./|; s|\.S$|.elf|' | LC_ALL=C sort >"$work/expected"
[[ -s $work/expected ]] || fail "empty ACT I list"
EXTENSIONS=I JOBS=4 make compliance 2>&1 | tee build-ci-act4.log
LC_ALL=C sort build/act-sail.log >"$work/actual"
diff -u "$work/expected" "$work/actual"
grep -Fxq "ACT on Sail: $(wc -l <"$work/expected") passed, 0 failed (build/act-sail.log)" build-ci-act4.log
echo "slop-ci: PASS compliance"
