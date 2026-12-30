#!/usr/bin/env bash
# Sourced by prove_interfaces.sh or run from the root with the OSS CAD
# Suite path as argument. The queue is identical with and without vectors.
set -euo pipefail
fq_yosys=${yosys:-$1/bin/yosys}
fq_out=build/formal/ooo_interfaces
mkdir -p "$fq_out"

fq_check() {
  local name=fq_$1 src=rtl/ooo/slop_ooo_fetch.sv top=fv_ooo_fetch_queue
  local file=$fq_out/$name want=sat state witness
  if [[ $# == 2 ]]; then
    sed "/^module slop_ooo_fetch_queue /,/^endmodule/ { $2
    }" "$src" >"$file.sv"
    if cmp -s "$file.sv" "$src"; then echo "Missing mutation $name" >&2; exit 1; fi
    src=$file.sv
  fi
  # Keep all RAMs. Bitwuzla can handle their read/write addresses
  # symbolically even at the full queue size.
  cat >"$file.ys" <<YS
read_slang -D FORMAL -D SYNTHESIS --top $top rtl/core/slop_pkg.sv rtl/core/slop_cache_pkg.sv rtl/ooo/slop_ooo_pkg.sv rtl/core/slop_rvc.sv $src tb/formal/$top.sv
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
  "$fq_yosys" -q -l "$file.log" "$file.ys" >"$file.console" 2>&1 || { tail -25 "$file.console"; exit 1; }
  {
    echo '(set-logic QF_AUFBV)'
    cat "$file.model"
    for state in boot r s t; do
      echo "(declare-fun $state () |${top}_s|)"
      echo "(assert (|${top}_h| $state))"
      echo "(assert (|${top}_u| $state))"
    done
    echo "(assert (|${top}_t| s t))"
    if [[ $# == 1 ]]; then
      # Check every transition, without assumptions on the starting state.
      echo "(push 1) (assert (not (|${top}_n ok| t))) (check-sat) (pop 1)"
      # Crossing the lap bit starts at a correctly aligned, empty ring
      # at place 63. Reaching it from reset would need a longer trace.
      echo "(push 1) (assert (|${top}_n wrap| t)) (check-sat) (pop 1)"
      want=$'unsat\nsat'
    fi
    # Covers and counterexamples must be reachable from a reset.
    echo "(assert (not (|${top}_n rst_ni| boot)))"
    echo "(assert (|${top}_t| boot r)) (assert (|${top}_t| r s))"
    for state in r s t; do echo "(assert (|${top}_n rst_ni| $state))"; done
    if [[ $# == 1 ]]; then
      for witness in pair rollback trap conflict; do
        echo "(push 1) (assert (|${top}_n $witness| t)) (check-sat) (pop 1)"
        want+=$'\nsat'
      done
    else
      echo "(assert (not (|${top}_n ok| t))) (check-sat)"
    fi
  } >"$file.smt2"
  "${fq_yosys%/*}/bitwuzla" -t 45000 "$file.smt2" >"$file.answers"
  if [[ $(cat "$file.answers") != "$want" ]]; then
    echo "$name: expected $want, got $(cat "$file.answers")" >&2
    exit 1
  fi
  echo "ok $name"
}

fq_check queue
fq_check room       's/gives = room_i \&\&/gives =/'
fq_check clear      '/assign gives =/s/ \&\& !clear_i//'
fq_check overrun    '/assign d_whole\[1\] =/s/d_end\[1\]/d_end[0]/'
fq_check split      '/assign d_code\[0\]/s/low_i/~low_i/'
fq_check second     "/assign pc\[1\]/s/{second, !second}/2'd1/"
fq_check jump_pair  's/ \&\& !(w_jumps\[0\] \&\& w_jumps\[1\])//'
fq_check fault_pair '/!w\[0\].fault/s/ \&\& !w\[1\].fault//'
fq_check fault_pc   '/fault_pc_q <=/s/pc_i/low_pc_i/'
fq_check ram        '/if (here_i) ram\[/s/row(put_q, 2.(b))/put_q[4:2]/'
fq_check overwrite  '/if (here_i) ram\[/s/if (here_i)/if (here_i || bad_i)/'
fq_check advance    '/take_row_q\[b\] <= (AW-2)/s/give_o\[0\]/0/'
fq_check guess      '/jumps_ram\[row/s/sel == jump_i/sel != jump_i/'
fq_check late       '/put_q <= !late_i/s/count(ends_q, late_jump_i)/count(ends_q, 0)/'
fq_check rollback   's/take_back_o = bad_i \&\& gave_q/take_back_o = bad_i/'
fq_check restore    's/if (take_back_o) begin/if (0) begin/'
