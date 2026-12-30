#!/usr/bin/env bash
# Full nightly / manual formal.yml job. The PR-only file filter is never used.
set -euo pipefail

# Require the entire run, including the three configurations added by LARGE.
# Counts are lower bounds so new proofs need no worker update.
check_formal() {
  awk '
    /^(FAIL |changed:)/ { bad = 1 }
    FILENAME == ARGV[1] {
      if ($1 == "ok") {
        if (seen[$2]++) bad = 1
        interfaces++
      }
      next
    }
    $1 == "ok" {
      if (!units[$2]++) count++
      steps++
      if ($3 == "cover") cover[$2]++
      else if ($3 == "bug") bug[$2]++
      else if ($3 == "prove") {
        prove[$2]++
        if ($2 == "bpred_16" && /\(-G IW=5 -G TABLES=2\)$/) small++
        if ($2 == "bpred_16" && /\(-G IW=13 -D SLOP_RANDOM_TABLES\)$/) large++
        if ($2 == "ooo_rename" && /\(-G PLACES=32\)$/) rename++
      } else bad = 1
    }
    /^[0-9]+ units, [0-9]+ steps, 0 failed\. Files: / {
      summaries++
      reported = $1
      total = $3
    }
    END {
      for (u in units) if (!prove[u] || cover[u] != 1 || !bug[u]) bad = 1
      exit bad || interfaces < 123 || count < 27 || steps < 482 ||
           summaries != 1 || count != reported || steps != total ||
           small != 1 || large != 1 || rename != 1
    }
  ' "$1" "$2"
}

if [[ ${BASH_SOURCE[0]} != "$0" ]]; then return 0; fi
if [[ -z ${CODEBUILD_BUILD_ID:-} || $EUID != 0 ]]; then
  echo "slop-ci: use a disposable CodeBuild worker" >&2
  exit 1
fi
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh
[[ $# == 0 ]] || fail "formal takes no arguments"
[[ -f sim/Makefile && -f rtl/core/slop_pkg.sv && $(git rev-parse --show-toplevel) == "$PWD" ]] ||
  fail "run from the Slopcore checkout root"
[[ ${CODEBUILD_RESOLVED_SOURCE_VERSION:-} =~ ^[0-9a-f]{40}$ &&
   $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] || fail "wrong checkout"

unset CHANGED PROOFS FORMAL_TOOLS MAKEFLAGS MFLAGS MAKEFILES VECTOR MMU
export DEBIAN_FRONTEND=noninteractive
packages=(build-essential curl perl)
apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
"${apt[@]}" update -qq
"${apt[@]}" install -y --no-install-recommends "${packages[@]}"
dpkg-query -W "${packages[@]}"
guard_python

# Force a fresh SHA-checked install. The installer trusts an existing release file.
work=$(mktemp -d /tmp/slop-formal.XXXXXXXX)
git worktree add --quiet --detach "$work" "$CODEBUILD_RESOLVED_SOURCE_VERSION"
cd "$work"
scripts/install_formal.sh
deps/oss-cad-suite/bin/yosys -Q fpga/test/ram.ys
make -C sim formal-interfaces 2>&1 | tee interfaces.log
make -C sim formal JOBS=4 LARGE=1 2>&1 | tee formal.log
check_formal interfaces.log formal.log || fail "incomplete full formal proof run"
echo "slop-ci: PASS formal"
