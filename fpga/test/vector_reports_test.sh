#!/usr/bin/env bash
# Exercise the #430 checker with synthetic reports. Never execute the plan.
set -euo pipefail
cd "$(dirname "$0")/../.."
check=fpga/f0/vector_reports.sh
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
bash "$check" --plan > "$out/plan"
bash -n "$out/plan"
grep -Fq 'report_route_status -boolean_check ROUTED_FULLY' "$out/plan"
grep -Fq 'report_route_status -boolean_check ERRORS_IN_ROUTES' "$out/plan"
diff -u <(printf 'run %s\n' 'iter 0' 'iter 1' 'closure 0' 'closure 1') <(grep '^run ' "$out/plan")

fixture() { # effort, vector, failing endpoints
  local dir=$out/$1-v$2 slack=-0.250 mhz=250.0 mmu=u_mmu
  if [[ $1 == closure ]]; then mmu=g_mmu.u_mmu; fi
  mkdir -p "$dir"
  if [[ $3 == 0 ]]; then slack=0.250 mhz=285.7; fi
  echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa > "$dir/commit"
  cat > "$dir/vivado.log" <<EOF
F0_RESULT strategy=$1 defines=SYNTHESIS SLOP_FPGA_TIMING SLOP_VRF_OREG SLOP_VECTOR=$2 period=3.75 wns=$slack fmax_est=${mhz}MHz
F0_REPORTS failing_endpoints=$3
EOF
  if [[ $3 != 0 ]]; then echo 'F0_REPORTS done 1s' >> "$dir/vivado.log"; fi
  cat > "$dir/impl_timing.rpt" <<EOF
| Tool Version : Vivado v.2025.2
| Design State : Routed
WNS(ns) TNS(ns) TNS Failing Endpoints
------- ------- ---------------------
$slack 0.000 $3
core_clock {0.000 1.875} 3.750 266.667
EOF
  cat > "$dir/impl_util_hier.rpt" <<EOF
| Tool Version : Vivado v.2025.2
| Design State : Routed
| Instance | Module | Total LUTs | Logic LUTs | LUTRAMs | SRLs | FFs | RAMB36 | RAMB18 |
|   u_cpu | slop_cpu | 800 | 800 | 0 | 0 | 200 | 21 | 1 |
|     u_core | slop_ooo_core | 400 | 400 | 0 | 0 | 100 | 10 | 1 |
|       (u_core) | slop_ooo_core | 5 | 5 | 0 | 0 | 5 | 0 | 0 |
|       $mmu | slop_mmu | 40 | 40 | 0 | 0 | 20 | 6 | 0 |
|         ($mmu) | slop_mmu | 30 | 30 | 0 | 0 | 15 | 0 | 0 |
|         g_tlb2.u_tlb2 | slop_tlb2 | 10 | 10 | 0 | 0 | 5 | 6 | 0 |
EOF
  if [[ $2 == 1 ]]; then
    echo '|       g_vec.u_vec | slop_ooo_vec | 30 | 30 | 0 | 0 | 10 | 2 | 0 |' >> "$dir/impl_util_hier.rpt"
  fi
  {
    printf 'slack\tlevels\tdatapath\tlogic\tnet\tstart_pin\tend_pin\tstart_group\tend_group\tthrough\tnets\n'
    if [[ $3 != 0 ]]; then printf -- '-0.250\t7\t4\t1\t3\ta/C\tb/D\ta\tb\tu_cpu/u_core/u_fpu/a\t\n'; fi
    if [[ $3 == 2 ]]; then printf -- '-0.125\t8\t3\t2\t1\ta/C\tc/D\ta\tc\tu_cpu/u_core/u_fpu\tfoo\n'; fi
  } > "$dir/impl_fail_endpoints.tsv"
}
reject() {
  if bash "$check" "$out" > "$out/table" 2> "$out/error" || [[ -s $out/table ]]; then
    echo "unexpected table for $1" >&2
    exit 1
  fi
}

fixture iter 0 1
fixture iter 1 2
fixture closure 0 0
reject "incomplete matrix"
fixture closure 1 1
bash "$check" "$out" > "$out/table"
grep -Fxq '| closure | 0 | 400 | 100 | 10 | 1 | 0.250 | 285.7 | 0 |' "$out/table"
grep -Fxq '| iter | 1 | u_fpu | -0.250 | 7 | 75.0% | a/C | b/D |' "$out/table"
grep -Fxq '| closure | +0 | +0 | +0 | +0 | -0.500 | -35.7 | +1 |' "$out/table"

dir=$out/closure-v1
cp "$dir/vivado.log" "$out/default.log"
sed 's/SLOP_VECTOR=1/SLOP_MMU=1 SLOP_VECTOR=1/' "$out/default.log" > "$dir/vivado.log"
bash "$check" "$out" > "$out/explicit"
diff -u "$out/table" "$out/explicit"
sed 's/SLOP_VECTOR=1/SLOP_VECTOR=1 SLOP_MMU=0/' "$out/default.log" > "$dir/vivado.log"
reject "MMU disabled"
sed 's/SLOP_VECTOR=1/SLOP_VECTOR=1 SLOP_MMU=1/' "$out/default.log" > "$dir/vivado.log"
bash "$check" "$out" > "$out/explicit"
cp "$dir/impl_util_hier.rpt" "$out/full.rpt"
reject_hierarchy() {
  sed "$2" "$out/full.rpt" > "$dir/impl_util_hier.rpt"
  reject "$1"
  grep -Eq 'MMU|TLB2' "$out/error"
}
reject_hierarchy "MMU local cells only" '/ g_mmu[.]u_mmu /d'
reject_hierarchy "MMU without registers" '/ g_mmu[.]u_mmu /s/20 |/0 |/'
reject_hierarchy "missing TLB2" '/slop_tlb2/d'
reject_hierarchy "TLB2 beside the MMU" 's/  g_tlb2/g_tlb2/'
reject_hierarchy "TLB2 local cells only" 's/g_tlb2[.]u_tlb2/(g_tlb2.u_tlb2)/'
reject_hierarchy "TLB2 without RAM" '/slop_tlb2/s/6 | 0 |$/0 | 0 |/'
sed 's/ g_vec.u_vec / (g_vec.u_vec) /' "$out/full.rpt" > "$dir/impl_util_hier.rpt"
reject "vector local cells only"
sed 's/       g_vec.u_vec/     g_vec.u_vec/' "$out/full.rpt" > "$dir/impl_util_hier.rpt"
reject "vector outside the core"
fixture closure 1 1
sed 's/Routed/Physopt postRoute/' "$dir/impl_timing.rpt" > "$out/phys"
mv "$out/phys" "$dir/impl_timing.rpt"
echo 'F0_ROUTE complete' >> "$dir/vivado.log"
reject "mismatched design states"
sed -e 's/Routed/Physopt postRoute/' -e '/ u_core /s/400 | 400 | 0 | 0 | 100 | 10 | 1/430 | 430 | 0 | 0 | 110 | 12 | 1/' \
  "$out/full.rpt" > "$dir/impl_util_hier.rpt"
bash "$check" "$out" > "$out/paired"
grep -Fxq '| closure | +30 | +10 | +2 | +0 | -0.500 | -35.7 | +1 |' "$out/paired"
cp "$out/default.log" "$dir/vivado.log"
reject "post-route optimization without route status"
echo 'F0_ROUTE incomplete' >> "$dir/vivado.log"
reject "route failed"
fixture closure 1 1
sed '/Design State/d' "$dir/impl_timing.rpt" > "$out/no-state"
mv "$out/no-state" "$dir/impl_timing.rpt"
echo '| Design State : Routed' >> "$dir/impl_util_hier.rpt"
reject "duplicate state hides missing state in the other report"
fixture closure 1 1
echo bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb > "$dir/commit"
reject "different source"
fixture closure 1 1
cp "$out/iter-v0/vivado.log" "$dir/"
reject "wrong strategy and vector setting"
fixture closure 1 1
cp "$out/closure-v0/impl_util_hier.rpt" "$dir/"
reject "wrong vector hierarchy"
fixture closure 1 1
cp "$out/closure-v0/impl_timing.rpt" "$dir/"
reject "wrong timing summary"
fixture closure 1 1
sed 's/3\.750/4.000/' "$dir/impl_timing.rpt" > "$out/other.rpt"
mv "$out/other.rpt" "$dir/impl_timing.rpt"
reject "wrong clock period"
fixture closure 1 1
cp "$out/closure-v0/impl_fail_endpoints.tsv" "$dir/"
reject "one failing endpoint missing"
echo 'vector_reports_test: four saved runs checked'
