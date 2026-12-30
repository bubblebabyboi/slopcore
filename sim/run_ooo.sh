#!/bin/bash
# The tests of ooo_tests.txt on the out-of-order core, JOBS at a time
# (default: one per CPU). Those marked "same" run on the in-order core too, and both
# must retire the same instructions with the same results (+slop_trace); only
# the cycle numbers may differ.
#
# Usage: [JOBS=N] [PART=I/N] [CORE_TB=./core_tb_ooo] [REFERENCE=./core_tb] run_ooo.sh TAG [core_tb options...]
#   e.g. run_ooo.sh rand --mem-lat 1:6 --mem-gap 2 --mem-ready 70
# A build without the vector unit leaves out the programs that need it (vector_tests.txt).
# ONLY=vector selects that list. The vector-fpga run adds the trap replay below.
# PART=1/2 runs one half, with the same seeds as in the whole list: every run is in exactly
# one part, and the parts take about the same time (ooo_cycles.txt; test_run_ooo.sh checks
# both). LIST=1 only lists the runs.
# Prints a line for each run that passes, with its cycles and the CPU time of the
# simulations, and the output of each one that fails; exit status 1 if there is any.
set -euo pipefail
TAG=$1; shift
EXTRA="$*"
HERE=$(cd "$(dirname "$0")" && pwd)
cd "${SIM_BUILD:-$HERE/../build/sim}"
export CORE_TB=${CORE_TB:-./core_tb_ooo} REFERENCE=${REFERENCE:-./core_tb} D=$PWD/ooo_$TAG EXTRA
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN)} PART=${PART:-1/1}
[[ $PART =~ ^[1-9][0-9]*/[1-9][0-9]*$ ]] && [ "${PART%/*}" -le "${PART#*/}" ] ||
  { echo "no such part: $PART" >&2; exit 2; }
rm -rf "$D"; mkdir -p "$D"; touch "$D/results"
cat > "$D/one" <<'END'
#!/bin/bash
# one N same|own PROGRAM ARGS...
job=$1 t=$D/$1 kind=$2 reference=; shift 2
export COV_FILE=nocov_ooo.dat
cycles() { sed -n 's/^CORE TB PASS .*[ (]\([0-9]*\) cycles).*/\1/p' $t.log; }
trace() {  # without the cycles
  awk '{ $2 = ""; print }' "$1" > "$1.cut"
}
why=
if [ $kind = own ]; then
  "$CORE_TB" "$@" > $t.log 2>&1 && grep -q 'CORE TB PASS' $t.log || why="fails"
else
  "$REFERENCE" "$@" +slop_trace=$t.old > $t.log 2>&1 && grep -q 'CORE TB PASS' $t.log || why="fails on the in-order core"
  reference=", $(cycles) on the in-order core"
  "$CORE_TB" "$@" +slop_trace=$t.new > $t.log 2>&1 && grep -q 'CORE TB PASS' $t.log || why=${why:-fails}
  if [ ! -s "$t.old" ]; then
    why=${why:-"no trace from the in-order core"}
  elif [ ! -s "$t.new" ]; then
    why=${why:-"no trace from the out-of-order core"}
  elif ! trace $t.old || ! trace $t.new; then
    why=${why:-"cannot read trace"}
  elif [[ " $* " == *" --expect-trap "* ]]; then
    # Both cores halt at the fault. There is no terminal loop in which
    # an extra or missing retirement could be legitimate.
    cmp -s "$t.old.cut" "$t.new.cut" ||
      { why=${why:-"trap traces differ"}; diff "$t.old.cut" "$t.new.cut" | head -8 >> "$t.log"; }
  else
    # They can stop at different places in a loop of up to eight instructions.
    n=$(($(wc -l < $t.old.cut))) m=$(($(wc -l < $t.new.cut)))
    [ $m -lt $n ] && n=$m
    [ $(awk -v n=$n 'FNR > n && !seen[$3]++ { k++ } END { print k + 0 }' $t.old.cut $t.new.cut) -le 8 ] ||
      why=${why:-"retires more or less"}
    cmp -s <(head -$n $t.old.cut) <(head -$n $t.new.cut) ||
      { why=${why:-"retires something else"}; diff $t.old.cut $t.new.cut | head -8 >> $t.log; }
  fi
fi
if [ -z "$why" ]; then
  times > $t.times  # its second line: the programs that this script started
  seconds=$(awk 'NR == 2 { split($1, t, /[ms]/); print t[1] * 60 + t[2] }' $t.times)
  echo "PASS $job $*: $(cycles) cycles$reference ($seconds s)" >> "$D/results"; rm -f $t.*
else
  echo "FAIL $job $*" >> "$D/results"; printf '%s\n%s\n' "FAIL [$(basename "$D")] $*: $why" "$(tail -20 $t.log)"
fi
END
chmod +x "$D/one"
vector=$(cat vector)
awk -v vector="$vector" -v only="${ONLY:-}" '
  /^#/ || !NF                                { next }
  FNR == NR                                  { uses[$2 ".bin"] = $1; next }
  uses[$2] == (vector ? "without" : "with")  { next }
  only == "" || uses[$2] ~ /^(with|both)$/
' "$HERE/vector_tests.txt" "$HERE/ooo_tests.txt" > "$D/list"
# A%..B%/N: how many cycles these programs take without the interrupt.
cat > "$D/count" <<'END'
#!/bin/bash
# count LINE same|own PROGRAM MOST-CYCLES...
"$CORE_TB" "$3" "$4" $EXTRA 2>&1 | sed -n 's/.*(\([0-9]*\) cycles).*/\1/p' > "$D/cycles.$1"
END
chmod +x "$D/count"
awk '/%\.\..*%\// { print NR, $0 }' "$D/list" | xargs -P "$JOBS" -L 1 "$D/count"
number=0
while read -r line; do
  number=$((number + 1))
  case $line in
    *-p-*)     read -r kind pattern most <<< "$line"
               for program in $pattern; do echo "$kind $program $most"; done ;;
    *%..*%/*) range=${line##* }; n=${range#*/}; range=${range%/*}; range=${range//%/}
               # Some tests fail without the interrupt. They must still report their
               # duration, or every offset in this sweep would silently become zero.
               cycles=$(cat "$D/cycles.$number")
               [[ $cycles =~ ^[1-9][0-9]*$ ]] ||
                 { echo "No cycle count for $line" >&2; exit 1; }
               for ((i = 0; i < n; i++)); do
                 echo "${line% *} $(((cycles * ${range%..*} + cycles * (${range#*..} - ${range%..*}) * i / n) / 100))"
               done ;;
    *)         echo "$line" ;;
  esac
done < "$D/list" | awk -v extra="$EXTRA" '{ print NR, $0, extra, "--mem-seed", NR }' > "$D/all"
# The longest runs start first, and each goes to the part that has the least to do so far.
# A program that is not in ooo_cycles.txt counts as a short one.
awk 'FNR == NR { if (!/^#/) thousands[$1] = $2; next }
     { print ($3 in thousands ? thousands[$3] : 12), $0 }' "$HERE/ooo_cycles.txt" "$D/all" |
  sort -k 1,1nr -k 2,2n | awk -v part="$PART" 'BEGIN { split(part, p, "/") }
    { to = 1; for (i = 2; i <= p[2]; i++) if (sum[i] < sum[to]) to = i
      sum[to] += $1; $1 = ""; if (to == p[1]) print substr($0, 2) }' > "$D/jobs"
# The nightly caught a missing final retirement at this seed (#505).
# Replay it once in the vector FPGA PR suite. Job 0 is free after splitting
# the numbered list, so no other run changes seed, part or trace file.
if [[ $TAG == vector-fpga && $vector == 1 && ${ONLY:-} == vector && $PART == 1/* ]]; then
  echo "0 same trap_misalign.bin 100000 --expect-trap 4 --mem-lat 1:6 --mem-gap 2 --mem-ready 70" \
       "+slop_slower_random +verilator+seed+1 --mem-seed 197" >> "$D/jobs"
fi
if [ -n "${LIST:-}" ]; then cat "$D/jobs"; exit; fi
xargs -P "$JOBS" -L 1 "$D/one" < "$D/jobs"
sort -n -k 2 "$D/results" | sed -n "s/^PASS [0-9]*/PASS [$TAG]/p"
total=$(wc -l < "$D/jobs") pass=$(grep -c '^PASS' "$D/results" || true)
echo "directed tests of the out-of-order core [$TAG, VECTOR=$vector]: $pass of $((total)) runs pass"
[ "$pass" -eq "$total" ] && [ "$total" -gt 0 ]
