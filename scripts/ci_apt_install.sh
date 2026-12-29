#!/usr/bin/env bash
# Installs Ubuntu packages on a GitHub runner: scripts/ci_apt_install.sh PACKAGE...
#
# Some downloads there hang until the job runs out of time, and some are only slow. So
# there are three tries, each with more time than the one before, and what has arrived is
# kept. The first try uses the package lists of the runner's image: loading new ones takes
# as long as the packages. The installation itself is never stopped half way.
#
# A runner loads from the mirror of its own cloud. When that hangs, it does so for a long
# time, so the later tries take the next server of the runner's list, archive.ubuntu.com.
set -euo pipefail
[ $# -gt 0 ] || { echo "usage: $0 PACKAGE..." >&2; exit 2; }
get='apt-get install -y --download-only "$@"'
for seconds in 60 240 480; do
  if sudo timeout "$seconds" sh -c "$get" sh "$@"; then
    exec sudo apt-get install -y "$@"
  fi
  echo "::warning::apt-get: download failed or took more than $seconds s"
  if grep -qs '//archive.ubuntu.com' /etc/apt/apt-mirrors.txt; then
    sudo sed -i '/priority:1$/d' /etc/apt/apt-mirrors.txt
  fi
  get='apt-get update && apt-get install -y --download-only "$@"'
done
exit 1
