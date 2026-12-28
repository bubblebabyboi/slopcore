#!/usr/bin/env bash
# Installs Ubuntu packages on a GitHub runner: scripts/ci_apt_install.sh PACKAGE...
#
# Some downloads there hang until the job runs out of time. So lists and packages are
# loaded with a time limit and up to three times; what is there already is kept. The
# installation itself is never stopped half way.
set -euo pipefail
[ $# -gt 0 ] || { echo "usage: $0 PACKAGE..." >&2; exit 2; }
for try in 1 2 3; do
  if sudo timeout 60 apt-get update &&
     sudo timeout 120 apt-get install -y --download-only "$@"; then
    exec sudo apt-get install -y "$@"
  fi
  echo "::warning::apt-get: download $try of 3 failed or took too long"
done
exit 1
