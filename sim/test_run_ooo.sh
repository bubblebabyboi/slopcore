#!/bin/bash
# Checks run_ooo.sh with a stand-in for the simulators, in seconds: all parts together are the
# whole list, each run once and with its own seed; no two parts differ by more than the longest
# run; and a run that fails, or a part that does not exist, makes the script fail.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
unset PART ONLY LIST CORE_TB REFERENCE
export SIM_BUILD=$(mktemp -d)/sim JOBS=8
trap 'rm -rf "$(dirname "$SIM_BUILD")"' EXIT
mkdir -p "$SIM_BUILD" "$SIM_BUILD/../riscv-tests"
for suite in ui um ua uf ud uc mi si; do touch "$SIM_BUILD/../riscv-tests/rv64$suite-p-"{one,two}; done
# Every program takes as many cycles as its name has letters, 100 times; what is in FAILS fails.
cat > "$SIM_BUILD/core_tb" <<'END'
#!/bin/bash
for option in "$@"; do case $option in +slop_trace=*) echo "1 2 80000000 x" > "${option#*=}" ;; esac; done
if [ "$1" = "${FAILS:-}" ]; then echo "CORE TB FAIL $1 test 3 ($((${#1} * 100)) cycles)"; exit 1; fi
echo "CORE TB PASS $1 ($((${#1} * 100)) cycles)"
END
chmod +x "$SIM_BUILD/core_tb"; cp "$SIM_BUILD/core_tb" "$SIM_BUILD/core_tb_ooo"
fail() { echo "FAIL: $*"; exit 1; }
run() { bash "$HERE/run_ooo.sh" test --mem-lat 1:6; }
for vector in 0 1; do
  echo $vector > "$SIM_BUILD/vector"
  LIST=1 run | sort -n > "$SIM_BUILD/whole"
  [ "$(wc -l < "$SIM_BUILD/whole")" -gt 800 ] || fail "the list is too short"
  [ "$(cut -d' ' -f1 "$SIM_BUILD/whole" | uniq | wc -l)" -eq "$(wc -l < "$SIM_BUILD/whole")" ] || fail "a seed twice"
  for parts in 2 3 4; do
    for ((i = 1; i <= parts; i++)); do
      LIST=1 PART=$i/$parts run > "$SIM_BUILD/part$i"
      awk -v i=$i 'FNR == NR { if (!/^#/) thousands[$1] = $2; next }
        { t = $3 in thousands ? thousands[$3] : 12; sum += t; if (t > longest) longest = t }
        END { print sum, longest }' "$HERE/ooo_cycles.txt" "$SIM_BUILD/part$i"
    done > "$SIM_BUILD/sums"
    cat $(seq -f "$SIM_BUILD/part%.0f" $parts) | sort -n | cmp - "$SIM_BUILD/whole" || fail "$parts parts are not the whole list"
    sort -n "$SIM_BUILD/sums" | awk 'NR == 1 { least = $1 } { most = $1; if ($2 > longest) longest = $2 }
      END { exit most - least > longest }' || { cat "$SIM_BUILD/sums"; fail "$parts parts are uneven"; }
    echo "VECTOR=$vector, $parts parts, thousand cycles:" $(cut -d' ' -f1 "$SIM_BUILD/sums")
  done
done
PART=2/9 run | tail -1 | grep -q "runs pass" || fail "a list that passes"
! PART=2/9 FAILS=$(PART=2/9 LIST=1 run | awk 'NR == 3 { print $3 }') run > "$SIM_BUILD/log" || fail "a run that fails is not noticed"
grep -q "CORE TB FAIL .* test 3" "$SIM_BUILD/log" || fail "no output of the run that fails"
for part in 0/4 5/4 1 x; do ! PART=$part run 2> /dev/null || fail "PART=$part"; done
echo "run_ooo.sh: every run is in exactly one part"
