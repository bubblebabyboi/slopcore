#!/usr/bin/env bash
# Ubuntu packages on a GitHub runner from files in GitHub's cache (.github/actions/tools).
#
#   scripts/ci_tools.sh key PACKAGE...           the name of the cache entry
#   scripts/ci_tools.sh install DIR PACKAGE...   from the files in DIR. If there are none, or
#                                                not all, from Ubuntu's servers and into DIR
set -euo pipefail
command=$1
shift
case $command in
  key)
    # Which files are needed depends on what the runner has already. So a new image gets a
    # new entry, and so does a new list.
    { printf '%s\n' "$@"; dpkg-query -W -f '${Package} ${Architecture} ${Version} ${Status}\n'; } |
      sort | sha256sum | cut -c1-20
    ;;
  install)
    dir=$1
    shift
    if (cd "$dir" && sha256sum --check --strict --quiet SHA256SUMS); then
      # A runner is thrown away: no need to wait for its disk.
      if sudo dpkg --install --force-unsafe-io "$dir"/*.deb; then exit; fi
      echo "::warning::dpkg failed with the packages from the cache"
      sudo apt-get install -y --fix-broken
      "$(dirname "$0")/ci_apt_install.sh" "$@"
      exit
    fi
    sudo apt-get clean
    "$(dirname "$0")/ci_apt_install.sh" "$@"
    rm -rf "$dir"
    mkdir -p "$dir"
    find /var/cache/apt/archives -maxdepth 1 -name "*.deb" -exec cp -t "$dir" {} +
    (cd "$dir" && find . -name "*.deb" -exec sha256sum {} + > SHA256SUMS)
    ;;
  *) echo "usage: $0 key|install ..." >&2; exit 2 ;;
esac
