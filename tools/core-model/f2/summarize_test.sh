#!/bin/sh
# Exercise the parser with text records only. No guest or performance counters.
set -eu
export LC_ALL=C
script=$(dirname "$0")/summarize.awk
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    echo "unrelated boot messages"
    echo "SLOP_BENCH input_bytes=42 clock_hz=250000152"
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
            printf 'SLOP_BENCH label=%s run=%d result=ok sha256=%d%063d\n' "$job" "$run" "$id" 0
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
    NR > 1 && (length($7) != 64 || substr($7,1,1) != int((NR-2)/14)+1 || $8 != 250000152) {exit 1}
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
reject '2s/input_bytes=42/input_bytes=0/'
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
echo "F2 summary checks passed"
