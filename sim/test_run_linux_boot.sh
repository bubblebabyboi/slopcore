#!/bin/bash
# Check that run_linux_boot.sh fails when it must. The testbench is a
# stand-in that writes a short console log, so this takes a second.
set -euo pipefail
cd "$(dirname "$0")/.."
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
cat > "$D/tb" <<'TB'
#!/bin/bash
echo "$*" > "${0%/*}/arguments"
while [ "$1" != --uart-log ]; do shift; done
[ -z "$CONSOLE" ] || printf '%b' "$CONSOLE" > "$2"
[ "$TB_EXIT" = 0 ] || echo "[0] %Error: slop_x.sv:1: Assertion failed: a check in the RTL"
echo "SOC RTL TB PASS (stand-in)" >&2
exit "$TB_EXIT"
TB
chmod +x "$D/tb"

GOOD='[1.6] initcall dmi_id_init+0x0/0x364 returned -19 after 0 usecs\n[3.1] initcall riscv_kvm_init+0x0/0x17c returned -19 after 2179 usecs\n[5.2] probe of 10000000.serial returned 0 after 9 usecs\n'
END='SLOP_LINUX_BOOT_OK'
bad=0
check() {  # check PASS|FAIL <what> <console> [testbench exit status]
  local got=PASS
  CONSOLE=$3 TB_EXIT=${4:-0} bash sim/run_linux_boot.sh "$D/tb" "$D" "$D/uart.log" > "$D/out" 2>&1 || got=FAIL
  [ "$got" = "$1" ] || { echo "$2: $got, expected $1"; cat "$D/out"; bad=1; }
}
check PASS "good boot"       "$GOOD$END"
check FAIL "no log written"  ""             # the good boot's log is still there
check FAIL "no end marker"   "$GOOD"
check FAIL "testbench error" "$GOOD$END" 1
grep -q 'a check in the RTL' "$D/out" || { echo "the simulator's error is not shown"; bad=1; }
while IFS= read -r line; do
  check FAIL "$line" "$GOOD$line\n$END"
done <<'LINES'
[5.1] of_serial 10000000.serial: probe with driver of_serial failed with error -12
[5.1] initcall of_platform_serial_driver_init+0x0/0x22 returned -12 after 5 usecs
[5.1] WARNING: CPU: 0 PID: 1 at init/main.c:1282 do_one_initcall+0x1a4/0x1c2
[5.1] Oops [#1]
[5.1] Kernel panic - not syncing: Attempted to kill init!
sbi_trap_error: hart0: trap0: illegal instruction handler failed (error -2)
LINES
# The tree names the vectors only if the simulator has them.
for vector in 0 1; do
  mkdir "$D/sim-v$vector"
  cp "$D/tb" "$D/sim-v$vector/"
  CONSOLE=$END TB_EXIT=0 bash sim/run_linux_boot.sh "$D/sim-v$vector/tb" "$D" "$D/uart.log" > "$D/out" 2>&1 || bad=1
  tree=$([ $vector = 0 ] && echo slop-sim.dtb || echo slop-sim-v.dtb)
  grep -q "=$D/$tree " "$D/sim-v$vector/arguments" || { echo "sim-v$vector does not get $tree"; bad=1; }
done
[ "$bad" -eq 0 ] && echo "run_linux_boot.sh: all checks pass"
