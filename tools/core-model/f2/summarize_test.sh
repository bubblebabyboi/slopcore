#!/bin/sh
# Exercise the parser with text records only. No guest or performance counters.
set -eu
export LC_ALL=C
script=$(dirname "$0")/summarize.awk
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    echo "unrelated boot messages"
    echo "SLOP_BENCH input_bytes=4000000 clock_hz=250000152"
    for run in 1 2 3; do
        # In run 2 ns * Hz / 1e9 ends in .999999992. A double rounds up.
        case $run in
            1) ns=19978618429; wall=4994657644; branches=300; misses=1 ;;
            2) ns=19978618421; wall=4994657641; branches=100; misses=0 ;;
            3) ns=19978618425; wall=4994657643; branches=200; misses=0 ;;
        esac
        id=0
        for job in gcc python gzip ssh; do
            id=$((id + 1))
            echo "SLOP_COUNT label=$job run=$run status=ok wall_ns=$ns clock_hz=250000152 wall_cycles=$wall block_cycles=4994657500 enabled_ns=19978618888 running_ns=19978618888 cycles=4994657900 instructions=321456789 branches=$branches direction_misses=$misses jump_misses=2 icache_misses=3 dcache_misses=4 itlb_misses=5 dtlb_misses=6"
            case $job in
                python) digest=e8d6b133d60a7125a626271731d8e960c2739d9eb04640dd4df9441d3282c9d3 ;;
                ssh) digest=6103a94644491ac53d69b6f90a8c5fca8ac3a0a2d1c7b270203e054d87f27d9f ;;
                *) digest=$(printf '%d%063d' "$id" 0) ;;
            esac
            printf 'SLOP_BENCH label=%s run=%d result=ok sha256=%s\n' "$job" "$run" "$digest"
        done
    done
    echo "SLOP_BENCH finished failed=0"
    echo "unrelated shutdown messages"
} > "$tmp/good"
awk -f "$script" "$tmp/good" > "$tmp/summary"
awk -F '\t' '
    NF != 8 {exit 1}
    $2 == "branches" && $3 == 100 && $4 == 200 && $5 == 300 && $6 == 100 {ok++}
    $2 == "direction_misses" && $4 == 0 && $6 == "NA" {ok++}
    $2 == "wall_cycles" && $3 == 4994657641 && $4 == 4994657643 && $5 == 4994657644 && $6 > 0 {ok++}
    NR > 1 && (length($7) != 64 || substr($7,1,1) != substr("1e36",int((NR-2)/14)+1,1) || $8 != 250000152) {exit 1}
    END {if (NR != 57 || ok != 12) exit 1}
' "$tmp/summary"
awk '{printf "%s\r\n", $0}' "$tmp/good" | awk -f "$script" | cmp - "$tmp/summary"
sed 's/ block_cycles=[0-9]*//' "$tmp/good" | awk -f "$script" > "$tmp/optional"
grep -v block_cycles "$tmp/summary" | cmp - "$tmp/optional"

reject() {
    sed "$1" "$tmp/good" > "$tmp/bad"
    if awk -f "$script" "$tmp/bad" > "$tmp/out" 2> "$tmp/err"; then
        echo "accepted fault: $1" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
    test -s "$tmp/err"
    if grep -q PRIVATE "$tmp/err"; then exit 1; fi
}
reject '2d'
reject '2p'
reject '2s/4000000/3999999/'
reject '/label=python .*sha256=/s/sha256=./sha256=1/'
reject '/label=ssh .*sha256=/s/sha256=./sha256=2/'
reject '3d'
reject '4d'
reject '3p'
reject '4p'
reject '3s/run=1/run=0/'
reject '4s/run=1/run=4/'
reject '5s/label=python/label=unknown/'
reject '3s/status=ok/status=unavailable/'
reject '4s/result=ok/result=failed/'
reject '4s/0$/1/'
reject '4s/0$//'
reject '4s/0$/X/'
reject '2s/input_bytes=4000000/input_bytes=0/'
reject '3s/clock_hz=250000152/clock_hz=250000151/'
reject '11s/wall_cycles=4994657641/wall_cycles=4994657642/'
reject '3s/ block_cycles=[0-9]*//'
reject '3s/running_ns=19978618888/running_ns=19978618887/'
reject '3s/19978618888/0/g'
reject '3s/ cycles=[0-9]*/ cycles=0/'
reject '3s/instructions=[0-9]*/instructions=0/'
reject '3s/branches=300/branches=0/'
reject '3s/branches=300/branches=-1/'
reject '3s/branches=300/branches=PRIVATE/'
reject '3s/branches=300/branches=1e6/'
reject '3s/branches=300/branches=9007199254740992/'
reject '3s/branches=300/branches=300 branches=300/'
reject '3s/ dtlb_misses=6//'
reject '3s/dtlb_misses/unknown/'
reject '27d'
reject '27p'
reject '27s/failed=0/failed=1/'
reject '28s/.*/SLOP_COUNT PRIVATE/'

# Same load, three boots. Do not pool the first sample with either later pass.
sed 's/branches=300/branches=297/g; s/branches=200/branches=201/g' "$tmp/good" >"$tmp/second"
sed 's/branches=300/branches=303/g; s/branches=100/branches=80/g' "$tmp/good" |
    awk '{ printf "%s\r\n", $0 }' >"$tmp/third"
awk -v by_pass=1 -f "$script" "$tmp/good" "$tmp/second" "$tmp/third" >"$tmp/passes"
awk -F '\t' '
    NF != 9 {bad=1}
    NR == 1 && $1 != "pass" {bad=1}
    $3 == "branches" {
        if ($1 == 1 && $4 == 297 && $5 == 300 && $6 == 303 && $7 == 2) first++
        if ($1 == 2 && $4 == 80 && $5 == 100 && $6 == 100 && $7 == 20) second++
        if ($1 == 3 && $4 == 200 && $5 == 200 && $6 == 201 && $7 == 0.5) third++
    }
    $3 == "direction_misses" && $1 != 1 && $7 == "NA" {zero++}
    END {exit bad || NR != 169 || first != 4 || second != 4 || third != 4 || zero != 8}
' "$tmp/passes"
reject_boot() {
    if awk -v by_pass=1 -f "$script" "$@" >"$tmp/out" 2>"$tmp/err"; then
        echo "accepted invalid set of boots" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
    test -s "$tmp/err"
}
reject_boot "$tmp/good" "$tmp/second"
reject_boot "$tmp/good" "$tmp/second" "$tmp/third" "$tmp/second"
reject_boot "$tmp/good" /dev/null "$tmp/third"
sed '1d' "$tmp/good" >"$tmp/duplicate"
reject_boot "$tmp/good" "$tmp/third" "$tmp/duplicate"
for edit in '2d' '27d' '3,4d' '3s/run=1/run=2/' 's/ block_cycles=[0-9]*//' \
            '/label=gcc .*sha256=/s/sha256=./sha256=a/' \
            '/label=gzip .*sha256=/s/sha256=./sha256=b/' 's/250000152/250000153/g'; do
    sed "$edit" "$tmp/good" >"$tmp/bad"
    reject_boot "$tmp/third" "$tmp/bad" "$tmp/second"
done
# Run the same compression body that bench.sh extracts. The input bytes
# match across boots but the newly created regular files have different mtimes.
sed -n '/^\.\/mark3$/,/^\.\/mark5$/ { /^\.\/mark/d; p; }' "$(dirname "$0")/../guest.sh" >"$tmp/gzip.sh"
(
    cd "$tmp"
    test -s gzip.sh
    printf 'same text on both boots\n' >text
    for stamp in 200001010101 202601010101; do
        touch -t "$stamp" text
        sh -e gzip.sh | grep -q '^REAL PROGRAMS: gzip '
        gzip -t text.gz
        test "$(od -An -tx1 -j4 -N4 text.gz | tr -d '[:space:]')" = 00000000
        mv text.gz "$stamp.gz"
    done
    cmp 200001010101.gz 202601010101.gz
)
echo "F2 summary checks passed"
