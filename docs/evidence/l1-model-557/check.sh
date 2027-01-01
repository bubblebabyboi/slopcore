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
src=../../../tools/core-model
"${CXX:-c++}" -std=c++17 -O2 -Wall -Wextra -Werror -I"$src" banks.cpp "$src/trace.cpp" -o "$tmp/banks"
"$tmp/banks" --check
if "$tmp/banks" "$src/tests/interp.trc.gz" >"$tmp/other" 2>/dev/null; then
  echo "accepted a trace outside the measured set" >&2
  exit 1
fi
awk -f banks.awk banks.tsv >"$tmp/rates"
sed -n '/^| Program | Mapped loads /,/^| All |/p' README.md | tail -n +3 | cmp "$tmp/rates" -
echo "Verified the cache comparisons, bank selection rates and F2 results"
