#!/bin/bash
# Run from the repository root. Input directories contain the published
# 45 short trace archives and five 300M-instruction trace archives.
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "$0")" && pwd)
base=$(dirname "$here")
s=tools/core-model
mkdir -p build
d=$(mktemp -d build/study8.XXXXXX)
e=$d
echo "Outputs in $e"
patch -s -F0 -o "$d/tree.cpp" "$s/ooo.cpp" < "$base/tree.patch"
patch -s -F0 -o "$d/base-mapped.cpp" "$s/misses.cpp" < "$base/mapped.patch"
sed 's/for (int mbytes : {1, 2, 4})/for (int mbytes : {1, 2, 4, 8})/' \
    "$d/base-mapped.cpp" > "$e/mapped.cpp"
c++ -std=c++17 -O2 -Wall -Wextra -I"$s" "$e/mapped.cpp" "$s"/{trace,predictor}.cpp -o "$e/mapped-model"
"$e/mapped-model" check
c++ -std=c++17 -O2 -Wall -Wextra -I"$s" "$s"/{main,accuracy,config,check,trace,predictor,inorder}.cpp \
    "$d/tree.cpp" -o "$e/tree-model"
cp "$here/stream.h" "$here/stream.cpp" "$e/"
sed -e 's/#include "model.h"/#include "stream.h"\
#include "vector.h"/' \
  -e 's/const std::vector<Inst>\& in, size_t i/const Cursor\& in, size_t i/' \
  -e 's/Result RunOoo(const Trace\& t, const OooConfig\& cfg)/Result StreamOoo(const Trace\& t, const OooConfig\& cfg, const Cursor\& in)/' \
  -e '/const std::vector<Inst>\& in = t.insts;/d' \
  -e 's/r.retire.assign(n, 0);/uint64_t begin_cycle = 0, end_cycle = 0;/' \
  -e '/r.rename = r.done = r.retire;/d; /r.guessed_wrong.assign(n/d' \
  -e 's/r.retire\[i\] = now;/if (i == t.regions[0].first) begin_cycle = now;/' \
  -e 's/r.done\[i\] = at(i).done;/if (i == t.regions[0].last) end_cycle = now;/' \
  -e '/r.guessed_wrong\[i\] =/d;/r.rename\[i\] =/d' \
  -e 's/r.retire\[g.last\] - r.retire\[g.first\]/end_cycle - begin_cycle/' \
  -e 's/Tagged(x.aux, asid) >> kLineShift/in.DataLine(x, asid)/g' \
  -e 's/Tagged(fetch_pc, asid) >> kLineShift/in.CodeLine(fetched, fetch_pc, asid, have_low)/' \
  -e '/r.rtl.push_back/d' "$d/tree.cpp" > "$e/stream-ooo.cpp"
sed '/^Result Run(const Trace& t, const Config& c) {/,/^}/d' "$s/config.cpp" >"$e/settings.cpp"
sed -n '/^inline uint64_t VectorCycles(/,/^}/p' "$s/model.h" | sed 's/const std::vector<Inst>\&/const Cursor\&/' >"$e/vector.h"
c++ -std=c++17 -O3 -Wall -Wextra -pthread -I"$s" "$s"/{trace,predictor,inorder}.cpp "$e"/{settings,stream,stream-ooo}.cpp -o "$e/replay"
if [[ "${1:-}" == --build-only ]]; then exit 0; fi
short=$(cd "$1" && pwd)
long=$(cd "$2" && pwd)
(cd "$short"; shasum -a 256 -c "$base/../l1-model-557/inputs.sha256")
(cd "$long"; shasum -a 256 -c "$here/long.sha256")
mkdir -p "$e/short" "$e/long" "$e/physical"
for app in boot gcc gzip python ssh; do
    for n in {1..9}; do
        k=$app-$n
        trace=$short/$k.trc.gz
        "$e/tree-model" memory f2-v1-l2 icache=64,128 dcache=128 l2=8192 lat=84 \
            l2lat=11,12 utlb2m=32 : "$trace" > "$e/short/$k.tsv"
        "$e/mapped-model" l1 "$trace" > "$e/short/$k.counts"
        "$e/replay" "$trace" "$k" 13333335 > "$e/short/$k.stream"
        awk -F'\t' -v name="$k" '$2==name && / l2=(2048|4096|8192) / &&
            !/l2=8192 lat=84 l2lat=11/' "$base/tree.tsv" "$e/short/$k.tsv" | sort > "$e/control"
        sort "$e/short/$k.stream" | cmp "$e/control" -
    done
    k=$app-1
    "$e/replay" "$long/$k.trc.gz" "$k" 300000001 > "$e/long/$k.tsv"
    "$e/mapped-model" l1 "$long/$k.trc.gz" > "$e/long/$k.counts"
    "$e/replay" "$long/$k.trc.gz" "$k" 300000001 physical \
        > "$e/physical/$k.tsv" 2> "$e/physical/$k.log"
    check=$(awk '$1=="instructions_without_map"{i=$2}
        $1=="data_without_map"{print "unmapped",i,$2}' "$e/long/$k.counts")
    grep -x "$check" "$e/physical/$k.log"
done
awk 'NR==1||FNR!=1' "$e"/short/*.tsv > "$e/tree8.tsv"
for mode in long physical; do
    { head -1 "$e/tree8.tsv"; cat "$e/$mode"/*.tsv; } > "$e/$mode.tsv"
done
for mode in short long; do
    awk -v span="$mode" -f "$here/mapped8.awk" "$e/$mode"/*.counts > "$e/$mode-mapped.tsv"
done
for f in tree8 long physical short-mapped long-mapped; do cmp "$e/$f.tsv" "$here/$f.tsv"; done
bash "$here/verify.sh"
