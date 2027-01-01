#!/usr/bin/env bash
# Sourced by prove_interfaces.sh or run from the root with the OSS CAD Suite path.
(
set -euo pipefail
yosys=${yosys:-$1/bin/yosys}
out=build/formal/pmp_table
mkdir -p "$out"
check_pmp() {
  local src=rtl/core/slop_pmp.sv file=$out/$1
  if [[ $# == 3 ]]; then
    sed "$3" "$src" >"$file.sv"
    if cmp -s "$src" "$file.sv"; then echo "Missing PMP mutation $1" >&2; exit 1; fi
    src=$file.sv
  fi
  cat >"$file.ys" <<YS
read_slang -D SYNTHESIS -D FORMAL --top fv_pmp_table $src tb/formal/fv_pmp_table.sv
prep -top fv_pmp_table
async2sync
opt -full
check -assert
YS
  if [[ $# == 1 ]]; then
    # Reset establishes the relation. Any related pair gives identical
    # outputs and stays related after one arbitrary transition.
    cat >>"$file.ys" <<'YS'
sat -verify -timeout 60 -seq 1 -set rst_ni 0 -prove aligned 1 -prove cleared 1
sat -verify -timeout 60 -seq 1 -set aligned 1 -prove verdicts 1
sat -verify -timeout 60 -seq 2 -set-at 1 aligned 1 -prove-skip 1 -prove aligned 1
sat -verify -timeout 60 -seq 2 -set-at 1 kill_i 1 -prove-skip 1 -prove cleared 1
# A fill and kill from reset actually change the unobservable payload.
sat -falsify -timeout 60 -seq 4 -set-at 1 rst_ni 0 -set-at 3 collision 1 -prove-skip 3 -prove hidden 0
YS
  else
    echo "sat -falsify -timeout 60 $2" >>"$file.ys"
  fi
  if ! "$yosys" -q -l "$file.log" "$file.ys" >"$file.console" 2>&1 ||
     ! grep -Fq "SAT proof finished - model found: FAIL" "$file.log" ||
     [[ $# == 1 && $(grep -Fc "SAT proof finished - no model found: SUCCESS" "$file.log") != 4 ]]; then
    tail -15 "$file.log" >&2
    exit 1
  fi
  echo "ok pmp_$1"
}

check_pmp table
step='-seq 2 -set-at 1 aligned 1 -prove-skip 1 -prove aligned 1'
look='-seq 1 -set aligned 1 -prove verdicts 1'
check_pmp reset '-seq 1 -set rst_ni 0 -prove aligned 1' '/if (!rst_ni) b_q <=/s/0;/1;/'
check_pmp hit "$step" '/wire replace =/s/ && !hit\[ptr_q\]//'
check_pmp payload "$step -set-at 1 evict 1" '/b_q\[b\] <= fill/s/<= fill/<= ~fill/'
check_pmp pointer "$step -set-at 1 evict 1" '/ptr_q <= ptr_q/s/ + 1.b1//'
check_pmp cancelled "$step -set-at 1 collision 1" '/ptr_q <= .0;/,$s/if (kill_i)/if (0)/'
check_pmp busy '-seq 2 -set-at 1 collision 1 -prove-skip 1 -prove cleared 1' \
  '/{busy_q, step_q, b_v_q, done_q}/s/b_v_q, done_q/b_v_q/'
check_pmp invalid "$look" '/hit\[b\] =/s/v_q\[b\] && //'
check_pmp page "$look" '/can_big |=/s/care\[18\]/care[9]/'
)
