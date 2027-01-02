#!/usr/bin/env bash
# make -C sim formal-walk. Use run.cpp's single-clock induction on the
# integrated core, separately from the unit proofs and planted bugs.
set -euo pipefail
bin=$1/bin
shift
for config in v0 v1 v0-d128; do
  case "$config" in
    v0)      v=0; kib=32;  cache= ;;
    v1)      v=1; kib=32;  cache= ;;
    v0-d128) v=0; kib=128; cache="-D SLOP_DCACHE_128" ;;
  esac
  dir=build/formal/ooo_walk/$config
  mkdir -p "$dir"
  rm -f "$dir/answers"
  echo "Proving the FPGA walker with SLOP_VECTOR=$v and ${kib} KiB L1D in $dir"
  cat > "$dir/model.ys" <<YS
read_slang --allow-use-before-declare --unroll-limit=100000 --top fv_ooo_walk -D FORMAL -D SYNTHESIS -D SLOP_FPGA_TIMING -D SLOP_VRF_OREG -D SLOP_VECTOR=$v $cache -G EXPECT_KIB=$kib -G EXPECT_VECTOR=$v -Irtl/core $* tb/formal/fv_ooo_walk.sv
prep -top fv_ooo_walk
flatten
scc -select; simplemap; select -clear
memory_nordff
async2sync
opt_clean
formalff -setundef -clk2ff -ff2anyinit -hierarchy
opt_clean
setundef -undriven -anyseq
opt -fast
formalff -assume
dffunmap
techmap t:\$shiftx
setundef -undriven -anyseq
# Keep the actual next-state logic for every register the assertions
# read. Other registers may take any value each cycle, even impossible
# ones. This avoids solving the rest of the CPU for a single step.
select -set direct t:\$assert t:\$assume t:\$cover %u %u %ci*:-\$anyinit[D]:-\$ff[D]
cutpoint t:\$anyinit t:\$ff %u @direct %d
opt_clean
write_smt2 $dir/model.smt2
YS
  "$bin/yosys" -q -l "$dir/yosys.log" "$dir/model.ys" > "$dir/console.log" 2>&1 || { tail -40 "$dir/console.log"; exit 1; }
  grep -q '^; yosys-smt2-assert [0-9]* a_allow$' "$dir/model.smt2"
  grep -q '^; yosys-smt2-assert [0-9]* a_cycle$' "$dir/model.smt2"
  grep -q '^; yosys-smt2-assert [0-9]* a_geometry$' "$dir/model.smt2"
  [[ $(grep -c '^; yosys-smt2-assert ' "$dir/model.smt2") == 13 ]]
  grep -q '^; yosys-smt2-cover 0 c_fill$' "$dir/model.smt2"
  {
    echo '(set-logic QF_AUFBV)'
    cat "$dir/model.smt2"
    cat <<'SMT'
(declare-fun s () |fv_ooo_walk_s|)
(assert (|fv_ooo_walk_h| s))
(assert (|fv_ooo_walk_u| s))
; No violation in any initial state.
(push 1)
(assert (|fv_ooo_walk_i| s))
(assert (not (|fv_ooo_walk_a| s)))
(check-sat)
(pop 1)
; No violation after any one transition from a state satisfying all assertions.
(declare-fun t () |fv_ooo_walk_s|)
(assert (|fv_ooo_walk_h| t))
(assert (|fv_ooo_walk_u| t))
(assert (|fv_ooo_walk_a| s))
(assert (|fv_ooo_walk_t| s t))
(push 1)
(assert (not (|fv_ooo_walk_a| t)))
(check-sat)
(pop 1)
; A permitted fill can end a step with reset released and all invariants true.
; A trace from boot would require a separate reachability check.
(assert (|fv_ooo_walk_a| t))
(assert (|fv_ooo_walk_c 0| t))
(check-sat)
SMT
  } > "$dir/prove.smt2"
  "$bin/bitwuzla" -t 900000 "$dir/prove.smt2" | tee "$dir/answers"
  [[ $(cat "$dir/answers") == $'unsat\nunsat\nsat' ]] || { echo "Walker proof failed for $config" >&2; exit 1; }
done
