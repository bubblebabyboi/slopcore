#!/bin/bash
# The tests of ooo_tests.txt on the out-of-order core, JOBS at a time
# (default: one per CPU). Those marked "same" run on the in-order core too, and both
# must retire the same instructions with the same results (+slop_trace); only
# the cycle numbers may differ.
#
# Usage: [JOBS=N] [PART=I/N] [CORE_TB=./core_tb_ooo] [REFERENCE=./core_tb] run_ooo.sh TAG [core_tb options...]
#   e.g. run_ooo.sh rand --mem-lat 1:6 --mem-gap 2 --mem-ready 70
# A build without the vector unit leaves out the programs that need it (vector_tests.txt).
# ONLY=vector runs only the programs of that list.
# PART=1/2 runs the first half: every second line of the list, with the same seeds as in
# the whole list. Prints a line for each run that passes, with its cycles and the CPU time of
# the simulations, and the output of each one that fails; exit status 1 if there is any.
set -euo pipefail
TAG=$1; shift
EXTRA="$*"
HERE=$(cd "$(dirname "$0")" && pwd)
cd "${SIM_BUILD:-$HERE/../build/sim}"
export CORE_TB=${CORE_TB:-./core_tb_ooo} REFERENCE=${REFERENCE:-./core_tb} D=$PWD/ooo_$TAG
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
  [ -s $t.old ] || why=${why:-"no trace"}
  trace $t.old; trace $t.new
  # They stop at another place behind the end of the program: in a loop there, of at
  # most 8 instructions.
  n=$(($(wc -l < $t.old.cut))) m=$(($(wc -l < $t.new.cut)))
  [ $m -lt $n ] && n=$m
  [ $(awk -v n=$n 'FNR > n && !seen[$3]++ { k++ } END { print k + 0 }' $t.old.cut $t.new.cut) -le 8 ] ||
    why=${why:-"retires more or less"}
  [ $n = 0 ] || cmp -s <(head -$n $t.old.cut) <(head -$n $t.new.cut) ||
    { why=${why:-"retires something else"}; diff $t.old.cut $t.new.cut | head -8 >> $t.log; }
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
' "$HERE/vector_tests.txt" "$HERE/ooo_tests.txt" | while read -r line; do
  case $line in
    *-p-*)     read -r kind pattern most <<< "$line"
               for program in $pattern; do echo "$kind $program $most"; done ;;
    *%..*%/*) set -- $line; range=${line##* }; n=${range#*/}; range=${range%/*}; range=${range//%/}
               cycles=$({ "$CORE_TB" "$2" "$3" $EXTRA 2>&1 || true; } | sed -n "s/.*(\([0-9]*\) cycles).*/\1/p")
               for ((i = 0; i < n; i++)); do
                 echo "${line% *} $(((cycles * ${range%..*} + cycles * (${range#*..} - ${range%..*}) * i / n) / 100))"
               done ;;
    *)         echo "$line" ;;
  esac
done | awk -v extra="$EXTRA" -v part="${PART:-1/1}" 'BEGIN { split(part, p, "/") }
  NR % p[2] == p[1] % p[2] { print NR, $0, extra, "--mem-seed", NR }' > "$D/jobs"
xargs -P "${JOBS:-$(getconf _NPROCESSORS_ONLN)}" -L 1 "$D/one" < "$D/jobs"
sort -n -k 2 "$D/results" | sed -n "s/^PASS [0-9]*/PASS [$TAG]/p"
total=$(wc -l < "$D/jobs") pass=$(grep -c '^PASS' "$D/results" || true)
echo "directed tests of the out-of-order core [$TAG, VECTOR=$vector]: $pass of $((total)) runs pass"
[ "$pass" -eq "$total" ]
