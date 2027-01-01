#!/bin/bash
# Run at the repository root with the directory containing the 45 .trc.gz inputs.
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "$0")" && pwd)
root=$PWD
s=tools/core-model
mkdir -p build
out=$(mktemp -d build/cache-balance-557.XXXXXX)
echo "Using $out"
make -C "$s" all check
patch -s -F0 -o "$out/tree.cpp" "$s/ooo.cpp" <"$here/tree.patch"
patch -s -F0 -o "$out/mapped.cpp" "$s/misses.cpp" <"$here/mapped.patch"
sed 's/counting = n++ >= total \/ 4;/counting = n++ >= 3 * total \/ 4;/' "$out/mapped.cpp" >"$out/tail.cpp"
flags=(-std=c++17 -O2 -Wall -Wextra -I"$s")
c++ "${flags[@]}" "$s"/{main,accuracy,config,check,trace,predictor,inorder}.cpp "$out/tree.cpp" -o "$out/tree-model"
for mode in mapped tail; do
    c++ "${flags[@]}" "$out/$mode.cpp" "$s"/{trace,predictor}.cpp -o "$out/$mode-model"
    mkdir "$out/$mode"
done
"$out/mapped-model" check
# Compare the two implementations on a mixture of hits and conflict misses.
{
    cat <<'CPP'
#include <array>
#include <cstdint>
#include <vector>
constexpr uint64_t kNone = ~UINT64_C(0), kNever = kNone;
struct Counter { unsigned value = 0; void Add() { ++value; } };
CPP
    awk '/^struct L2 {/,/^};/' tools/core-model/misses.cpp
    awk '/^struct TreeL2 {/,/^};/' "$out/tree.cpp"
    cat <<'CPP'
int main() {
    L2 ref;
    TreeL2 variant;
    ref.sets.resize(32);
    variant.rows.resize(32);
    uint32_t state = 2027;
    for (int i = 0; i < 200000; ++i) {
        state = 1664525 * state + 1013904223;
        const unsigned line = (state >> 16) % 512, set = line % 32;
        const unsigned before = ref.misses.value;
        ref.Look(line);
        if (variant.Access(line) != (before == ref.misses.value)) return 1;
        if (ref.sets[set].older != variant.rows[set].older) return 2;
        for (int w = 0; w < 8; ++w)
            if (ref.sets[set].tag[w] != variant.rows[set].tags[w]) return 3;
    }
    return ref.misses.value == 0 || ref.misses.value == 200000;
}
CPP
} >"$out/check.cpp"
c++ -std=c++17 -O2 -Wall -Wextra "$out/check.cpp" -o "$out/check-tree"
"$out/check-tree"
if [[ $1 == --build-only ]]; then exit 0; fi
traces=$(cd "$1" && pwd)
(cd "$traces" && shasum -a 256 -c "$root/docs/evidence/l1-model-557/inputs.sha256")
grid=(f2-v1-l2 "icache=64,128" dcache=128 "l2=1024,2048,4096" lat=84 l2lat=11 utlb2m=32
    + f2-v1-l2 "icache=64,128" dcache=128 l2=1024 lat=84 l2lat=10 utlb2m=32)
mkdir "$out/stock" "$out/tree"
for app in boot gcc gzip python ssh; do
    for n in {1..9}; do
        k=$app-$n
        echo "$k"
        trace=$traces/$k.trc.gz
        build/core-model/core-model memory "${grid[@]}" \
            + f2-v1-bypass icache=64 dcache=128 lat=84 l2lat=11 utlb2m=32 \
            : "$trace" >"$out/stock/$k.tsv"
        "$out/tree-model" memory "${grid[@]}" : "$trace" >"$out/tree/$k.tsv"
        for mode in mapped tail; do
            "$out/$mode-model" l1 "$trace" >"$out/$mode/$k.counts"
        done
    done
done
for mode in stock tree; do
    awk 'NR==1||FNR!=1' "$out/$mode"/*.tsv >"$out/$mode.tsv"
done
for mode in mapped tail; do
    awk -v tail="$([[ $mode == tail ]] && echo 1 || echo 0)" -f "$here/mapped.awk" \
        docs/evidence/l1-model-557/addressing.tsv "$out/$mode"/*.counts >"$out/$mode.tsv"
done
for mode in stock tree mapped tail; do cmp "$out/$mode.tsv" "$here/$mode.tsv"; done
bash "$here/verify.sh" "$out"
