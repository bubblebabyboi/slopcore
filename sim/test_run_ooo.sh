#!/bin/bash
# Checks run_ooo.sh with a stand-in for the simulators, in seconds: all parts together are the
# whole list, each run once and with its own seed; no two parts differ by more than the longest
# run; and a run that fails, or a part that does not exist, makes the script fail.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
unset PART ONLY LIST CORE_TB REFERENCE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export SIM_BUILD="$tmp/sim" JOBS=${JOBS:-4}
mkdir -p "$SIM_BUILD" "$SIM_BUILD/../riscv-tests"
for suite in ui um ua uf ud uc mi si; do touch "$SIM_BUILD/../riscv-tests/rv64$suite-p-"{one,two}; done
# Every program takes as many cycles as its name has letters, 100 times; what is in FAILS fails.
cat > "$SIM_BUILD/core_tb" <<'END'
#!/bin/bash
for option in "$@"; do
  case $option in +slop_trace=*)
    value=x
    if [[ $option = *.new ]]; then
      case ${BAD_TRACE:-} in missing) continue ;; wrong) value=y ;; esac
    fi
    echo "1 2 80000000 $value" > "${option#*=}"
    if [[ ${BAD_TRACE:-} == short && $option == *.old && " $* " == *" --expect-trap "* ]]; then
      echo "1 3 80000004 x" >> "${option#*=}"
    fi ;;
  esac
done
if [ "$1" = "${FAILS:-}" ]; then echo "CORE TB FAIL $1 test 3 ($((${#1} * 100)) cycles)"; exit 1; fi
echo "CORE TB PASS $1 ($((${#1} * 100)) cycles)"
END
chmod +x "$SIM_BUILD/core_tb"; cp "$SIM_BUILD/core_tb" "$SIM_BUILD/core_tb_ooo"
fail() { echo "FAIL: $*"; exit 1; }
run() { bash "$HERE/run_ooo.sh" test --mem-lat 1:6 "$@"; }
for suite in 0 1 vector; do
  vector=$suite
  export ONLY=
  if [ "$suite" = vector ]; then vector=1; ONLY=vector; fi
  echo $vector > "$SIM_BUILD/vector"
  LIST=1 run | sort -n > "$SIM_BUILD/whole"
  awk '$1 != NR || $(NF-1) != "--mem-seed" || $NF != NR { exit 1 }' "$SIM_BUILD/whole" || fail "a missing or repeated seed"
  minimum=800
  [ -z "$ONLY" ] || minimum=100
  [ "$(wc -l < "$SIM_BUILD/whole")" -gt "$minimum" ] || fail "the list is too short"
  for parts in 2 3 4; do
    files=()
    for ((i = 1; i <= parts; i++)); do
      LIST=1 PART=$i/$parts run > "$SIM_BUILD/part$i"
      files+=("$SIM_BUILD/part$i")
      awk -v i=$i 'FNR == NR { if (!/^#/) thousands[$1] = $2; next }
        { t = $3 in thousands ? thousands[$3] : 12; sum += t; if (t > longest) longest = t }
        END { print sum, longest }' "$HERE/ooo_cycles.txt" "$SIM_BUILD/part$i"
    done > "$SIM_BUILD/sums"
    sort -n "${files[@]}" | cmp - "$SIM_BUILD/whole" || fail "$parts parts are not the whole list"
    sort -n "$SIM_BUILD/sums" | awk 'NR == 1 { least = $1 } { most = $1; if ($2 > longest) longest = $2 }
      END { exit most - least > longest }' || { cat "$SIM_BUILD/sums"; fail "$parts parts are uneven"; }
    echo "VECTOR=$vector, ONLY=$ONLY, $parts parts, thousand cycles: $(cut -d' ' -f1 "$SIM_BUILD/sums" | paste -sd ' ' -)"
  done
done
unset ONLY
# The three vector FPGA parts keep every vector run and add exactly one
# comparison of the complete trap traces, with the original nightly flags.
vector_part() {
  ONLY=vector bash "$HERE/run_ooo.sh" "$1" --mem-lat 1:6 --mem-gap 2 --mem-ready 70 \
    +slop_slower_random +verilator+seed+1
}
replay="trap_misalign.bin 100000 --expect-trap 4 --mem-lat 1:6 --mem-gap 2 --mem-ready 70"
replay+=" +slop_slower_random +verilator+seed+1 --mem-seed 197"
for i in 1 2 3; do
  LIST=1 PART=$i/3 vector_part vector > "$SIM_BUILD/expected"
  if [ "$i" = 1 ]; then echo "0 same $replay" >> "$SIM_BUILD/expected"; fi
  LIST=1 PART=$i/3 vector_part vector-fpga | cmp - "$SIM_BUILD/expected" || fail "vector FPGA part $i/3"
done
! PART=1/3 BAD_TRACE=missing vector_part vector-fpga > "$SIM_BUILD/log" || fail "unnoticed empty replay"
grep -Fxq "FAIL [ooo_vector-fpga] $replay: no trace from the out-of-order core" "$SIM_BUILD/log" || fail "missing trap trace"
! PART=1/3 BAD_TRACE=short vector_part vector-fpga > "$SIM_BUILD/log" || fail "unnoticed truncated replay"
grep -Fxq "FAIL [ooo_vector-fpga] $replay: trap traces differ" "$SIM_BUILD/log" || fail "missing trap comparison"
! LIST=1 CORE_TB=false run > /dev/null 2> "$SIM_BUILD/log" || fail "interrupt sweep without a cycle count"
grep -q "No cycle count" "$SIM_BUILD/log" || fail "no reason for the missing cycle count"
! PART=2/9 BAD_TRACE=missing run > "$SIM_BUILD/log" || fail "unnoticed missing trace"
grep -q "no trace from the out-of-order core" "$SIM_BUILD/log" || fail "no reason for the missing trace"
! PART=2/9 BAD_TRACE=wrong run > "$SIM_BUILD/log" || fail "unnoticed mismatch"
grep -q "retires something else" "$SIM_BUILD/log" || fail "no reason for the mismatch"
! PART=2/9 BAD_TRACE=short run --expect-trap 4 > "$SIM_BUILD/log" || fail "unnoticed truncated trap trace"
grep -q "trap traces differ" "$SIM_BUILD/log" || fail "no reason for the truncated trap trace"
PART=2/9 run | tail -1 | grep -q "runs pass" || fail "a list that passes"
! PART=2/9 FAILS=$(PART=2/9 LIST=1 run | awk 'NR == 3 { print $3 }') run > "$SIM_BUILD/log" || fail "a run that fails is not noticed"
grep -q "CORE TB FAIL .* test 3" "$SIM_BUILD/log" || fail "no output of the run that fails"
for part in 0/4 5/4 1 x; do ! PART=$part run 2> /dev/null || fail "PART=$part"; done
echo "run_ooo.sh: every run is in exactly one part"
