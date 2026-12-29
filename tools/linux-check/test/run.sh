#!/bin/bash
# Test of qemu_slop_check: fake_console plays recorded consoles, as they were
# and with a fault in them. The checker must accept the good ones, name the
# fault in the others within its time limit, and leave no process behind.
#
#   run.sh <directory of qemu_slop_check and fake_console>
#
# console/qemu.txt    QEMU 8.2 with the image of 2026-12-26, all checks
# console/icount.txt  the same with --icount
# console/board.txt   slop_host on the F2, 2026-10-22, the saved disk again
# All with the vector unit; the consoles without it are made from the first.
# They are shortened, with the names of today, and in board.txt the shell
# asks for the size of the terminal, as older images did.
set -u
export LC_ALL=C
B=$(cd "$1" && pwd) || exit 1
cd "$(dirname "$0")/console" || exit 1
D=$(mktemp -d) || exit 1
trap 'rm -rf "$D"' EXIT

# try <name> <exit status> <lines of the output> <console> [options]
# runs in the background. The lines are regular expressions. With SIGNAL
# set, the checker gets that signal after a second.
VECTOR=--vector
try() {
  local name=$1 want=$2 lines=$3 console=$4 pid got=0 t line bad=
  shift 4
  # The shell stays in front of the console, so two processes have to end.
  # shellcheck disable=SC2086
  "$B/qemu_slop_check" --log "$D/$name.log" $VECTOR "$@" \
    --cmd "echo \$\$ > '$D/$name.pid'; '$B/fake_console' < '$console'; true" > "$D/$name.out" 2>&1 &
  pid=$!
  for ((t = 0; t < 1200; t++)); do
    kill -0 $pid 2> /dev/null || break
    [ $t = 10 ] && [ -n "${SIGNAL:-}" ] && kill -"$SIGNAL" $pid
    sleep 0.1
  done
  [ $t -lt 1200 ] || { bad="still running after two minutes"; kill -9 $pid; }
  wait $pid 2> /dev/null || got=$?
  [ $got = "$want" ] || bad="exit status $got, not $want"
  while IFS= read -r line; do
    grep -qxE -- "$line" "$D/$name.out" || bad="no line '$line'"
  done <<< "$lines"
  kill -0 -- "-$(cat "$D/$name.pid")" 2> /dev/null && bad="the console is still running"
  if [ -z "$bad" ]; then
    echo "  ok   $name"
  else
    { echo "  FAIL $name: $bad"; sed 's/^/       /' "$D/$name.out"; } | tee -a "$D/failed"
  fi
}
# The console up to the line with the pattern $1, then $2.
stop_at() {
  sed "/$1/,\$d"
  printf '%s' "$2"
}

# ---- good consoles -------------------------------------------------------
PASS='SLOP DEBIAN CHECK PASS'
STAMP=1798344412   # the file that qemu.txt writes and reads
SAVED=1792687043   # and board.txt
F2=(--label F2 --release 'SoC released')
{ # The whole board session: start and end of board.txt, commands of qemu.txt.
  sed '/^slop login: /,$d' board.txt
  sed -n '/^slop login: {{line slop/,/slop-persist-[0-9]*$/p' qemu.txt
  echo 'SLOPPS> {{line sudo poweroff}}'
  sed '1,/{{line poweroff}}/d' board.txt
} > "$D/board-all.txt"
sed 's/^SLOPPS> {{line sudo poweroff}}$/&\n[sudo] password for slop: {{secret slop}}/' \
  "$D/board-all.txt" > "$D/board-ask.txt"

try qemu 0 "25/25 checks passed
QEMU $PASS" qemu.txt --stamp $STAMP &
try icount 0 "3/3 checks passed
QEMU $PASS" icount.txt --icount --scale 1 &
try board 0 "24/24 checks passed
F2 $PASS" "$D/board-all.txt" "${F2[@]}" --no-reboot --stamp $STAMP &
try board-sudo-asks-again 0 "24/24 checks passed
F2 $PASS" "$D/board-ask.txt" "${F2[@]}" --no-reboot --stamp $STAMP &
try board-saved-disk 0 "2/2 checks passed
F2 $PASS" board.txt "${F2[@]}" --persist-check $SAVED &

# ---- a core without the vector unit --------------------------------------
sed -e 's/_zve[0-9a-z_]*//' -e '/{{line .\/autovec/,/^vector insns/d' \
  -e '/^VLEN = /,/^RVV OK/d' -e 's/^\(.*hwprobe: \).*/\1zve32x 0 zve64x 0 zve64d 0 full-v 0\nthis core has no vector unit/' \
  qemu.txt > "$D/scalar.txt"
sed 's/^\(isa.*zknh\).*/\1_zve32f_zve32x_zve64d_zve64f_zve64x/' "$D/scalar.txt" > "$D/scalar-isa.txt"
sed 's/^this core has no vector unit/Illegal instruction/' "$D/scalar.txt" > "$D/scalar-traps.txt"
VECTOR= try no-vector 0 "24/24 checks passed
QEMU $PASS" "$D/scalar.txt" --stamp $STAMP &
VECTOR= try no-vector-but-in-isa 1 'FAILED: cpu isa has no vectors' "$D/scalar-isa.txt" --stamp $STAMP &
VECTOR= try no-vector-and-trap 1 'FAILED: RVV program says that there is no unit' "$D/scalar-traps.txt" --stamp $STAMP &

# ---- Linux does not boot -------------------------------------------------
stop_at 'Run .sbin.init' '{{hang}}' < qemu.txt > "$D/hang.txt"
stop_at 'Run .sbin.init' '{{deaf}}Kernel panic - not syncing{{hang}}' < qemu.txt > "$D/deaf.txt"
stop_at 'Run .sbin.init' 'qemu-system-riscv64: terminated' < qemu.txt > "$D/ends.txt"
stop_at 'SoC released' '{{hang}}' < board.txt > "$D/no-release.txt"
stop_at '^slop login: ' '{{hang}}' < qemu.txt > "$D/no-login.txt"
stop_at '^Linux slop' 'Login incorrect
slop login: {{hang}}' < qemu.txt > "$D/refused.txt"

try boot-hangs 1 'FAILED: no boot marker within 4.5 s' "$D/hang.txt" --scale 0.005 &
try boot-hangs-and-ignores-hangup 1 'FAILED: no boot marker within 4.5 s' "$D/deaf.txt" --scale 0.005 &
try console-ends-in-boot 1 'FAILED: the console ended before the boot marker' "$D/ends.txt" &
try no-image 1 'FAILED: the console ended before the boot marker' /nowhere &
try board-never-released 1 'FAILED: no start of the SoC within 9 s' "$D/no-release.txt" --scale 0.005 "${F2[@]}" &
try no-login-prompt 1 'FAILED: no login prompt within 3 s' "$D/no-login.txt" --scale 0.005 &
try login-refused 1 'FAILED: no shell after the login within 3 s' "$D/refused.txt" --scale 0.005 &
SIGNAL=TERM try stopped-by-signal 143 'FAILED: ended by signal 15' "$D/hang.txt" &

# ---- Linux boots, but something is wrong ---------------------------------
stop_at 'numa_hbm.c' '{{hang}}' < qemu.txt > "$D/make-hangs.txt"
stop_at '^node 1: 15.7 GiB total' '[slop_host] result: FAIL (memory error)' < qemu.txt > "$D/dies.txt"
stop_at 'reboot: Restarting system' '{{hang}}' < qemu.txt > "$D/no-restart.txt"
stop_at 'reboot: Power down' '{{hang}}' < board.txt > "$D/no-power-off.txt"
stop_at 'reboot: Power down' '' < board.txt > "$D/crash-at-power-off.txt"
sed '/{{line cat .home/{n;s/slop-persist.*/cat: No such file/;}' qemu.txt > "$D/file-lost.txt"
sed 's/{{sleep 10}}/{{sleep 9}}/' qemu.txt > "$D/short-sleep.txt"
sed '/{{sleep 10}}/,$s/{{clock 0}}/{{clock 1}}/' qemu.txt > "$D/fast-clock.txt"
sed '/{{sleep 10}}/,$s/{{clock 0}}/date: error/' qemu.txt > "$D/no-clock.txt"

try command-hangs 1 "FAILED: no end of 'make' within 12 s" "$D/make-hangs.txt" --scale 0.02 &
try console-ends-in-command 1 "FAILED: the console ended before the end of './numa_hbm 256'" "$D/dies.txt" &
try no-restart 1 'FAILED: no restart within 12 s' "$D/no-restart.txt" --scale 0.04 --stamp $STAMP &
END='FAILED: poweroff ends the run \(test finisher 0x5555\)'
try power-off-hangs 1 "$END" "$D/no-power-off.txt" --scale 0.01 --persist-check $SAVED &
try power-off-without-message 1 "$END" "$D/crash-at-power-off.txt" --persist-check $SAVED &
try other-file-on-saved-disk 1 'FAILED: file survived power-off, save and reload' board.txt --persist-check 1 &
try file-lost-in-reboot 1 'FAILED: file survived reboot' "$D/file-lost.txt" --stamp $STAMP &
try sleep-too-short 1 'FAILED: sleep 10 took 9[0-9.]* s host wall time' "$D/short-sleep.txt" --stamp $STAMP &
DRIFT='FAILED: guest clock drift [-+0-9.]* % over [0-9]* s'
try clock-too-fast 1 "$DRIFT" "$D/fast-clock.txt" --stamp $STAMP &
try clock-without-answer 1 "$DRIFT" "$D/no-clock.txt" --stamp $STAMP &

# A wrong answer to every question: each check must see its own.
names= edits=
while IFS='|' read -r name edit; do
  names+=", $name" edits+=$edit$'\n'
done <<'LIST'
kernel 6.12 \+ Debian 13|s/Linux slop 6.12.114-slop #1/Linux slop 6.6.30-slop #1/
cpu isa has zve64d|/isa.*: rv64/s/zve64d/zve64x/g
systemd running, no failed units|s/2004lrunning$/2004ldegraded/
root on /dev/pmem0 \(ext4, rw\)|s/pmem0 ext4 rw/pmem0 ext4 ro/
nodes 0-1 online|s/^0-1$/0/
numactl --hardware: 2 nodes, node 1 = 16 GiB|s/node 1 size: 16110 MB/node 1 size: 1611 MB/
gcc hello.c && ./a.out|s/Hello from slop on riscv64/Segmentation fault/
gcc 14 / binutils / glibc versions|s/14\.2\.0/13.3.0/g
make examples|/-o rvv_vadd/d
malloc test|s/^MALLOC OK/MALLOC FAILED/
numa_hbm \(libnuma onnode 0 and 1\)|s/^NUMA OK (2 nodes)/NUMA OK (1 nodes)/
default malloc lands in node 0|s/touched: node 0: 1024 MiB/touched: node 0: 1023 MiB node 1: 1 MiB/
numactl --membind=1 lands in node 1|s/touched: node 1: 1024 MiB/touched: node 0: 1024 MiB/
numactl --interleave=0,1 splits|s/node 0: 512 MiB node 1: 512 MiB/node 0: 1024 MiB/
RVV Zve64d user program|s/^RVV OK/RVV FAILED/
gcc auto-vectorized Zve64d program|s/^vector insns: 7/vector insns: 0/
sudo|s/^uid=0(root)/uid=1000(slop)/
python3|s/riscv64 3\./riscv64 2./
GNU tools present|s/UCB RISC-V/x86-64/
systemd-analyze|s/Startup finished in/Bootup is not yet finished/
sleep 10 took 5[0-9.]* s host wall time|s/{{sleep 10}}/{{sleep 5}}/
guest clock drift [-+0-9.]* % over [0-9]* s|/{{line uname/,$s/{{clock 0}}/{{clock 3}}/
write file on pmem disk|s/2004lslop-persist-.*/2004lslop-persist-0/
file survived reboot|
poweroff ends the run \(test finisher 0x5555\)|s/reboot: Power down/reboot: failed/
LIST
sed "$edits" qemu.txt > "$D/all-wrong.txt"
try all-answers-wrong 1 "0/25 checks passed
FAILED: ${names#, }" "$D/all-wrong.txt" --stamp $STAMP &

# ---- wrong options -------------------------------------------------------
wait
for options in --nope '--scale 0' '--scale x' '--release (' stray; do
  # shellcheck disable=SC2086
  "$B/qemu_slop_check" --log "$D/log" $options --cmd true > /dev/null 2>&1
  [ $? = 2 ] && echo "  ok   $options" || echo "  FAIL $options: exit status not 2" | tee -a "$D/failed"
done
"$B/qemu_slop_check" --log "$D/nowhere/log" --cmd true > /dev/null 2>&1
[ $? = 1 ] && echo "  ok   log cannot be written" ||
  echo "  FAIL log cannot be written: exit status not 1" | tee -a "$D/failed"

[ ! -e "$D/failed" ] || { echo "LINUX CHECK TEST FAIL"; exit 1; }
echo "LINUX CHECK TESTS PASS"
