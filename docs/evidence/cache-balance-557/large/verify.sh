#!/bin/bash
# Recompute all tables from saved integer observations.
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "$0")" && pwd)
base=$(dirname "$here")
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
bash "$base/verify.sh"

# The existing independent physical-address replay must be unchanged at 2 and 4 MiB.
awk -F '\t' 'NR>1 {print $1,$2,$3,$4,$5,$6,$7,$9,$10,$11,$12}' "$base/mapped.tsv" >"$temp/old"
awk -F '\t' 'NR>1 {print $2,$3,$4,$5,$6,$7,$8,$9,$10,$12,$13}' "$here/short-mapped.tsv" >"$temp/new"
cmp "$temp/old" "$temp/new"
for span in short long; do
    if [[ $span == short ]]; then
        timed=("$base/tree.tsv" "$here/tree8.tsv")
    else
        timed=("$here/long.tsv")
    fi
    awk -v span="$span" -f "$here/summary.awk" "${timed[@]}" >"$temp/$span-summary.tsv"
    awk -v span="$span" -f "$here/addresses.awk" "$here/$span-mapped.tsv" \
        "${timed[@]}" >"$temp/$span-misses.tsv"
    for table in summary misses; do cmp "$here/$span-$table.tsv" "$temp/$span-$table.tsv"; done
done
awk -v span=long -f "$here/summary.awk" "$here/physical.tsv" >"$temp/physical-summary.tsv"
awk -v span=long -f "$here/addresses.awk" "$here/long-mapped.tsv" \
    "$here/physical.tsv" >"$temp/physical-misses.tsv"
for table in summary misses; do cmp "$here/physical-$table.tsv" "$temp/physical-$table.tsv"; done
echo "OK: 45 short windows and five long windows including the 8 MiB cases."
