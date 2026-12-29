#!/usr/bin/env bash
# Compare the reference core with vectors on REF (default origin/main)
# and on this tree. Both use generic RAMs and leave SLOP_FPGA_TIMING off
# to check that FPGA timing changes leave the reference logic intact (#53).
#   core-default, core-oreg     slop_core (default, SLOP_SRAM_OREG)
#   soc-default, soc-oreg       slop_soc_top (default, SLOP_SRAM_OREG)
# Per side: sv2v -DSYNTHESIS of the rtl/slop_soc_files.mk list; Yosys
# read_verilog, hierarchy, proc, flatten, opt_clean -purge, memory_collect;
# scripts/netlist_canon.cpp; then synth -flatten (generic cells; -run :fine
# for "coarse") and stat -width on the canonical netlist. Yosys 0.33 counts
# from the source text depend on identifier order (the same RTL read after
# an unrelated module counts differently), so the comparison is made on
# the canonical netlists: identical files are the same elaborated logic
# up to names, and their stat must then match too.
#   SV2V=/path/to/sv2v scripts/fpga_timing_stat.sh [-v full|coarse|none] [config ...]
# Output: build/fpga_timing_stat/ (OUT=dir to run several at once); exit 1
# on any difference. On one,
#   build/tools/netlist_canon <ref|head>-<cfg>.raw.json x.json --rounds 2 <side>.rounds
#   build/tools/netlist_canon diff ref.rounds head.rounds
# names the source of the first differing cells.
set -euo pipefail
cd "$(dirname "$0")/.."
SV2V=${SV2V:-sv2v}
REF=${REF:-origin/main}
var=full
if [ "${1:-}" = -v ]; then var=$2; shift 2; fi
cfgs=("$@")
[ ${#cfgs[@]} -gt 0 ] || cfgs=(core-default core-oreg soc-default soc-oreg)
O=${OUT:-build/fpga_timing_stat}
rm -rf "$O/ref"; mkdir -p "$O/ref"
make -s build/tools/netlist_canon
git archive "$REF" rtl | tar x -C "$O/ref"
rc=0

side_run() { # side(ref|head) root cfg top
  local root=$2 top=$4 o=$O/$1-$3 srcs s
  srcs=$(sed -n '/^SLOP_SOC_RTL/,/^$/p' "$root/rtl/slop_soc_files.mk" |
         grep -oE '[a-z_0-9]+/[a-z_0-9]+\.sv' | sed "s|^|$root/rtl/|")
  # shellcheck disable=SC2086
  "$SV2V" -DSYNTHESIS -DSLOP_INORDER -DSLOP_VECTOR=1 ${defs[@]+"${defs[@]}"} -I"$root/rtl/core" $srcs > "$o.v"
  # Yosys rejects the unpacked arrays sv2v lists in sensitivity lists.
  perl -pi -e 's/always \@\((?!posedge|negedge)[^)]*\)/always \@*/' "$o.v"
  yosys -q -l "$o.elab.log" -p "read_verilog $o.v; hierarchy -check -top $top; proc; flatten; opt_clean -purge; memory_collect; write_json $o.raw.json" \
    > /dev/null 2>&1 || { echo "yosys failed, see $o.elab.log" >&2; return 1; }
  build/tools/netlist_canon "$o.raw.json" "$o.canon.json" --labels "$o.labels.tsv" 2> "$o.canon.log"
  [ "$var" != none ] || return 0
  s="synth -flatten -top $top"; [ "$var" = coarse ] && s="$s -run :fine"
  yosys -q -l "$o.$var.log" -p "read_json $o.canon.json; hierarchy -check -top $top; $s; tee -q -o $o.$var.stat stat -width" \
    > /dev/null 2>&1 || { echo "yosys failed, see $o.$var.log" >&2; return 1; }
}

# Total cell count of a stat report: "Number of cells: N" (Yosys 0.33)
# or "N cells" (newer Yosys, e.g. 0.69); no match must not end the run.
ncells() { awk '/Number of cells/ {print $NF; exit} $2 == "cells" {print $1; exit}' "$1"; }

for cfg in "${cfgs[@]}"; do
  top=slop_soc_top; defs=()
  case $cfg in core-*) top=slop_core ;; esac
  case $cfg in
    core-default|soc-default) ;;
    core-oreg|soc-oreg) defs=(-DSLOP_SRAM_OREG) ;;
    *) echo "unknown config $cfg" >&2; exit 2 ;;
  esac
  t0=$(date +%s)
  side_run ref "$O/ref" "$cfg" "$top" & p=$!
  side_run head . "$cfg" "$top"
  wait $p
  a=$(sha256sum < "$O/ref-$cfg.canon.json" | cut -c1-16)
  b=$(sha256sum < "$O/head-$cfg.canon.json" | cut -c1-16)
  if [ "$a" = "$b" ]; then r="netlists IDENTICAL ($a)"; else r="netlists DIFFER (ref $a, head $b)"; rc=1; fi
  if [ "$var" != none ]; then
    na=$(ncells "$O/ref-$cfg.$var.stat"); nb=$(ncells "$O/head-$cfg.$var.stat")
    if diff <(sed '1,/Printing/d' "$O/ref-$cfg.$var.stat") <(sed '1,/Printing/d' "$O/head-$cfg.$var.stat") > "$O/$cfg.$var.diff"; then
      r="$r, $var stat IDENTICAL ($na cells)"
    else r="$r, $var stat DIFFERS (ref $na, head $nb cells; $O/$cfg.$var.diff)"; rc=1; fi
  fi
  echo "$cfg ($top) vs $REF ($(git rev-parse --short "$REF")), FPGA_TIMING=0: $r, $(( $(date +%s) - t0 )) s"
done
exit $rc
