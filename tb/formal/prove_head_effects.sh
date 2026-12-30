#!/usr/bin/env bash
# Sourced by prove_interfaces.sh or run from the root with the OSS CAD
# Suite path as argument. All deliberate faults need witnesses from reset.
(
set -euo pipefail
yosys=${yosys:-$1/bin/yosys}
out=build/formal/ooo_interfaces
mkdir -p "$out"
top=fv_ooo_head_effects

effects() {
  local file=$out/effects_$1 src=rtl/ooo/slop_ooo_head.sv vector=$2 want=sat i test
  if [[ $# == 3 ]]; then
    sed "$3" "$src" >"$file.sv"
    if cmp -s "$file.sv" "$src"; then echo "Missing mutation $1" >&2; exit 1; fi
    src=$file.sv
  fi
  cat >"$file.ys" <<YS
read_slang --allow-use-before-declare -Wno-unconnected-output-port -D SLOP_VECTOR=$vector -D FORMAL -D SYNTHESIS --top $top rtl/core/slop_pkg.sv rtl/core/slop_vec_pkg.sv rtl/ooo/slop_ooo_pkg.sv rtl/core/slop_cache_pkg.sv rtl/core/slop_amo.sv rtl/core/slop_vlegal.sv $src tb/formal/$top.sv
prep -top $top
memory_nordff
async2sync
opt_clean
formalff -setundef -clk2ff -ff2anyinit -hierarchy
opt -fast
formalff -assume
dffunmap
techmap t:\$shiftx
setundef -undriven -anyseq
check -assert
write_smt2 $file.model
YS
  "$yosys" -q -l "$file.log" "$file.ys" >"$file.console" 2>&1 || { tail -25 "$file.console"; exit 1; }
  {
    echo '(set-logic QF_AUFBV)'
    cat "$file.model"
    for i in {0..11}; do
      echo "(declare-fun s$i () |${top}_s|)"
      echo "(assert (|${top}_h| s$i)) (assert (|${top}_u| s$i))"
      if (( i )); then echo "(assert (|${top}_n rst_ni| s$i))"; fi
    done
    if [[ $# == 2 ]]; then
      # No stimulus constraints, initialization or reset history.
      echo "(push 1) (assert (|${top}_t| s1 s2))"
      echo "(assert (not (|${top}_n ok| s2))) (check-sat) (pop 1)"
      want=unsat
    fi
    echo "(assert (not (|${top}_n rst_ni| s0)))"
    for i in {1..11}; do
      echo "(assert (|${top}_t| s$((i-1)) s$i))"
      echo "(assert (= (|${top}_n cycle_i| s$i) (_ bv$i 4)))"
      echo "(assert (= (|${top}_n example_i| s$i) (|${top}_n example_i| s1)))"
      echo "(assert (|${top}_n stimulus| s$i))"
      if [[ $# == 2 ]]; then echo "(assert (|${top}_n reached| s$i))"; fi
    done
    if [[ $# == 2 ]]; then
      for test in 0 1 2 3; do
        echo "(push 1) (assert (= (|${top}_n example_i| s1) (_ bv$test 2))) (check-sat) (pop 1)"
        want+=$'\nsat'
      done
    else
      echo '(assert (not (and'
      for i in {2..11}; do echo "(|${top}_n ok| s$i)"; done
      echo '))) (check-sat)'
    fi
  } >"$file.smt2"
  "${yosys%/*}/bitwuzla" -t 45000 "$file.smt2" >"$file.answers"
  if [[ $(cat "$file.answers") != "$want" ]]; then
    echo "effects_$1: expected $want, got $(cat "$file.answers")" >&2
    exit 1
  fi
  echo "ok effects_$1"
}

effects scalar 0
effects vector 1
effects controls 0 '/if (in\[l\].stop .*STOP_INSN/d'
effects cancel 0 '/if (run_q.stop.*next_o <=/s/to_head: 1.b1/to_head: 0/'
effects spur 0 '/effect_q <= exec_traps/s/exec_traps ?/(exec_traps || run_q.stop) ?/'
effects request 0 '/assign uses_port =/s/ \&\& !refused//'
effects pmp 0 '/assign refused =/s/!pa_allow_i || //'
effects high 0 '/assign refused =/s/ || (|pa_i\[63:56\])//'
effects page 0 '/cause_q  <= {60.d0/s/pa_fault_i \&\& pa_fault_page_i/pa_fault_i \&\& !pa_fault_page_i/'
effects tval 0 '/tval_q   <= {va_o/s/va_o\[63:3\]/pa_i[63:3]/'
effects halt 0 's/if (!trap_halt_i) begin/if (1) begin/'
effects completed 0 '/if (!trap_halt_i) begin/,/end$/s/report_o.fail}/report_o.fail, report_o.done}/'
effects slot 0 '/report_o.at <=/s/run_q.rob\[ROB_W-1:0\]/0/'
effects early 0 '/assign takes_effect =/s/ \&\& flush_i.valid//'
effects repeat 0 '/if (flush_i.valid) state_q <= IDLE;/s/IDLE/FAIL/'
)
