#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
shasum -a 256 -c SHA256SUMS >/dev/null
"${CXX:-c++}" -std=c++17 -O2 -Wall -Wextra -Werror summarize.cpp -o "$tmp/summary"
"$tmp/summary" <windows.tsv >"$tmp/summary.tsv"
cmp summary.tsv "$tmp/summary.tsv"
awk -f hardware.awk ../f2-250mhz-db4b6aa0/{boots,samples}.tsv "$tmp/summary.tsv" | cmp hardware.tsv -
for mutation in '2d' '2s/lat=40/lat=400/' '2s/10000001/1/' '2s/10000001/10000001x/' '2s/.$/invalid/' '2p;3d';do
  sed "$mutation" windows.tsv >"$tmp/bad"
  if "$tmp/summary" <"$tmp/bad" >"$tmp/rejected" 2>/dev/null || [[ -s $tmp/rejected ]];then
    echo "accepted invalid input $mutation" >&2
    exit 1
  fi
done
echo "Verified all configuration pairs and the F2 comparison"
