#!/bin/bash
# shellcheck disable=SC2024  # Only the device commands need sudo. The operator owns the logs.
# F2 hardware test session for the Slopcore Linux platform AFI (issues #62,
# #63, #65, #66, #67). Run on an f2.6xlarge with the aws-fpga SDK set up
# and fpga/host/slop_host built:
#
#   fpga/scripts/f2_platform_tests.sh AGFI PAYLOAD_DIR OUT_DIR [DTB_NAME]
#
# For a release, give the matching F2 device tree filename, e.g. slop-f2-100.dtb.
# This requires a kernel and a successful boot at the unmodified DTB timebase.
# Use a new output directory. TMPDIR needs 12 GiB free for the bulk transfers.
#
# PAYLOAD_DIR: fw/*.bin (make -C sim: cpu_soc_test fpga_smoke_test
# f2_platform_test f2_memtest ram_range_test) +
# fw/fpga_smoke_uart_in.txt, examples/*.bin (SDK examples), linux/
# (fw_jump.bin, Image, *.dtb, s_hello.bin). The examples come from make -C sim
# examples-bins, with VECTOR=1 for an image with the vector unit and VECTOR=0
# for one without. Match the timer to the image. For 250 MHz use
# make -C sim examples-bins VECTOR=0 SLOP_CORE_HZ=250000000
# Every step writes
# OUT_DIR/<step>.host (slop_host stderr) and OUT_DIR/<step>.uart, and
# a line to OUT_DIR/results.txt.
set -euo pipefail
die() { echo "F2 test failed: $*" >&2; exit 1; }
[[ $# -ge 3 && $# -le 4 ]] || die "usage: $0 AGFI PAYLOAD_DIR OUT_DIR [DTB_NAME]"
AGFI=$1
[[ $AGFI =~ ^agfi-[0-9a-f]{17}$ ]] || die "invalid AGFI"
P=$(cd "$2" && pwd)
FW=$P/fw
for f in "$FW"/{cpu_soc_test,fpga_smoke_test,f2_platform_test,f2_memtest,ram_range_test}.bin \
         "$FW/fpga_smoke_uart_in.txt" "$P"/examples/*.bin "$P"/linux/{fw_jump,s_hello}.bin; do
  [[ -s $f ]] || die "missing payload $f"
done
if [[ $# == 4 ]]; then
  [[ $4 =~ ^slop-f2(-[0-9]+)?(-v)?[.]dtb$ && -s $P/linux/$4 && -s $P/linux/Image ]] ||
    die "release tests require the requested F2 DTB and Linux Image"
  # EXAMPLES and F2_EXAMPLES from sim/Makefile, common to both builds.
  for program in hello timer_irq sha256 aes crypto_instr fp_math block_timer event_counters hbm_touch; do
    [[ -s $P/examples/$program.bin ]] || die "missing release example $program"
  done
fi
OUT=$(mkdir -p "$3" && cd "$3" && pwd)
[[ -z $(ls -A "$OUT") ]] || die "output directory must be empty"
H=$(cd "$(dirname "${BASH_SOURCE[0]}")/../host" && pwd)/slop_host
[[ -x $H ]] || die "build slop_host first"
R=$OUT/results.txt
: > "$R"
cpu_pass() {
  grep -Eq '^SOC CPU PASS[[:space:]]*$' "$1" &&
    grep -Fq '[slop_host] result: PASS (SOC CPU PASS)' "$2" &&
    ! grep -Eq 'first memory error:|result: (FAIL|TIMEOUT)|finisher: reboot|reboots:' "$2"
}
step() {  # step NAME EXPECTED_RC slop_host args...
  local name=$1 want=$2 start=$SECONDS rc=0 verdict=OK
  shift 2
  local host="$OUT/$name.host" uart="$OUT/$name.uart"
  sudo "$H" "$@" > "$uart" 2> "$host" || rc=$?
  # Uninitialized DDR can already have valid ECC for every line read by
  # this program. Distinguish that observation from reproducing #62.
  if [[ $name == ecc62-noscrub && $rc == 0 ]]; then
    want=0
    cpu_pass "$uart" "$host" || verdict=MISMATCH
    if grep -Fq 'scrubbed DDR4' "$host"; then verdict=MISMATCH; fi
    if [[ $verdict == OK ]]; then
      echo 'No ECC error observed before scrub (#62 not reproduced)' | tee -a "$R"
    fi
  fi
  # A different failure returning 1 must not pass a negative test.
  [[ $rc == "$want" ]] || verdict=MISMATCH
  case $name in
    ecc62-noscrub)
      if [[ $rc != 0 ]]; then
        grep -Eq 'first memory error: read of SoC PA .*SLVERR' "$host" &&
          grep -Fq 'result: FAIL (memory error (STATUS.mem_err))' "$host" || verdict=MISMATCH
      fi ;;
    cpu-scrub)
      grep -Fq '[slop_host] scrubbed DDR4 (64 GiB)' "$host" &&
        cpu_pass "$uart" "$host" || verdict=MISMATCH ;;
    platform-oob|ram-range-outside)
      # --ignore-mem-err lets the program finish. The bridge must still
      # record the first byte above RAM and the right kind of error.
      grep -Eq 'first memory error: read of SoC PA 0x0000001480000000 .*outside the RAM window' "$host" ||
        verdict=MISMATCH ;;
    platform-failcode)
      grep -Fq 'finisher fail code 42 (0x002a3333)' "$host" &&
        grep -Fq 'result: FAIL (finisher: fail)' "$host" || verdict=MISMATCH ;;
    ex-block_timer)
      # A test can pass every cycle check and still print the wrong time.
      # Use the nominal image rate, not the separate five-second estimate.
      grep -Eq "^block timer clock: $image_hz Hz[[:space:]]*$" "$uart" &&
        grep -Eq '^SLOP TEST PASS block_timer[[:space:]]*$' "$uart" || verdict=MISMATCH ;;
    ex-vector_dot)
      if [[ $want == 1 ]]; then
        grep -Fq 'built for vectors (VECTOR=1), but this core has no vector unit' "$uart" &&
          grep -Fq 'result: FAIL (FAIL)' "$host" || verdict=MISMATCH
      fi ;;
  esac
  printf '%-22s rc=%d (want %d) %s  [%d s]  %s\n' "$name" "$rc" "$want" "$verdict" \
    "$((SECONDS-start))" "$(sed -n 's/.*result: //p' "$host" | tail -1)" | tee -a "$R"
  [[ $verdict == OK ]] || die "$name (see $host)"
}

{
  date -u
  sudo fpga-describe-local-image -S 0 -H
  lscpu | grep "Model name"
  uname -r
} > "$OUT/instance-info.txt" 2>&1

echo "== load $AGFI" | tee -a "$R"
sudo fpga-load-local-image -S 0 -I "$AGFI" -H >> "$OUT/instance-info.txt" 2>&1
sudo fpga-describe-local-image -S 0 -H | tee -a "$OUT/instance-info.txt" |
  awk -v id="$AGFI" '$1=="AFI" && $2=="0" && $3==id && $4=="loaded" {ok=1} END {exit !ok}' ||
  die "slot 0 did not load $AGFI"
sudo "$H" --info > "$OUT/image.txt" 2>> "$OUT/instance-info.txt"
sudo "$H" --info --calibrate 5 > "$OUT/calibrated.txt" 2> "$OUT/clock.host"
for info in "$OUT/image.txt" "$OUT/calibrated.txt"; do
  grep -Fxq 'slot=0' "$info" || die "host reports a different slot"
  grep -Fxq "afi=$AGFI" "$info" || die "host reports a different image"
done
grep -F 'calibrated core clock:' "$OUT/clock.host" | tee -a "$R"
image_hz=$(sed -n 's/^core_clk_hz=//p' "$OUT/image.txt")
[[ $image_hz =~ ^[1-9][0-9]*$ ]] || die "invalid nominal core frequency"
vector_bits=$(sed -n 's/^vector_bits=//p' "$OUT/image.txt")
[[ $vector_bits =~ ^[0-9]+$ ]] || die "invalid vector width"
if [[ $# == 4 && $vector_bits != 0 ]]; then
  [[ -s $P/examples/vector_dot.bin ]] || die "missing release example vector_dot"
fi
# Raw --load for s_hello bypasses Linux's automatic timebase adjustment.
dtb=$(sed -n 's/^dtb=//p' "$OUT/image.txt")
[[ $dtb =~ ^slop-f2(-[0-9]+)?(-v)?[.]dtb$ ]] || die "host did not identify an F2 device tree"
if [[ $dtb == *-v.dtb && ( ${4:-} == "${dtb%-v.dtb}.dtb" || ! -s $P/linux/$dtb ) ]]; then
  dtb=${dtb%-v.dtb}.dtb
fi
[[ ${4:-$dtb} == "$dtb" && -s $P/linux/$dtb ]] || die "expected $dtb for this image"
DTB=$P/linux/$dtb
(cd "$P" && sha256sum fw/* examples/* linux/*) >> "$OUT/instance-info.txt"
# 1. Probe for #62 on a fresh AFI before initializing DDR4.
step ecc62-noscrub 1 --scrub never --bin "$FW/cpu_soc_test.bin" --timeout 10
# 2. The fix: scrub DDR4 once (memory engine), then no memory error.
step cpu-scrub 0 --bin "$FW/cpu_soc_test.bin" --timeout 20
# 3. Full-range memory test of DDR4 and HBM at AXI speed (engine).
step memtest-engine 0 --memtest all --scrub never
# 4. Platform: RTC, window edges, UART bursts, finisher; out-of-window
#    read (mailbox bit 0) caught by the bridge error capture.
step platform 0 --no-markers --bin "$FW/f2_platform_test.bin" --mailbox 0 --timeout 30
step platform-oob 0 --no-markers --bin "$FW/f2_platform_test.bin" --mailbox 1 --ignore-mem-err --timeout 30
step platform-failcode 1 --no-markers --bin "$FW/f2_platform_test.bin" --mailbox 0x100 --timeout 30
# Reboot through the finisher: boot images reloaded, the pmem window kept
# ("PMEMDISK" loaded at 0xC_8000_0000, rewritten to "REBOOTED" by the
# first boot, checked by the second, then saved back).
printf 'PMEMDISK' > "$OUT/pmem-marker.bin"
step platform-reboot 0 --no-markers --bin "$FW/f2_platform_test.bin" --mailbox 0x202 --timeout 30 \
  --load 0xC80000000="$OUT/pmem-marker.bin" --save 0xC80000000="$OUT/pmem-after.bin:4K"
[[ $(head -c 8 "$OUT/pmem-after.bin") == REBOOTED ]] || die "reboot marker missing"
# 5. Sparse test of all DDR4 + HBM from the core, latency, read rate.
step memtest-core 0 --no-markers --bin "$FW/f2_memtest.bin" --mailbox 0 --timeout 600
# Both ends of the RAM: accesses inside must leave no memory error; with
# those outside (even mailbox) there is one.
step ram-range 0 --exit "RAM RANGE PASS" --fail "RAM RANGE FAIL" --bin "$FW/ram_range_test.bin" \
  --mailbox 0x1480000001 --timeout 30
step ram-range-outside 0 --exit "RAM RANGE PASS" --fail "RAM RANGE FAIL" --bin "$FW/ram_range_test.bin" \
  --mailbox 0x1480000000 --ignore-mem-err --timeout 30
# 6. Existing firmware and SDK examples (no --ignore-mem-err).
step smoke 0 --stdin --bin "$FW/fpga_smoke_test.bin" < "$FW/fpga_smoke_uart_in.txt"
step s_hello 0 --load 0x80000000="$P/linux/fw_jump.bin" --load 0x80200000="$P/linux/s_hello.bin" \
  --load 0x83000000="$DTB"
for e in "$P"/examples/*.bin; do
  want=0  # vector_dot says so and fails if there is no vector unit
  if [ "$(basename "$e")" = vector_dot.bin ] && [ "${vector_bits:-0}" = 0 ]; then want=1; fi
  if [[ ${e##*/} == block_timer.bin ]]; then
    # Reading just the common prefix may leave the program name in the FIFO.
    step ex-block_timer 0 --bin "$e" --exit "SLOP TEST PASS block_timer"
  else
    step "ex-$(basename "$e" .bin)" $want --bin "$e"
  fi
done
# 7. Console: raw terminal (pty), the smoke line typed, Ctrl-] detaches.
printf -v console 'sudo %q --console --bin %q --log %q' "$H" "$FW/fpga_smoke_test.bin" "$OUT/console.uart"
rc=0
(sleep 3; cat "$FW/fpga_smoke_uart_in.txt"; sleep 3; printf '\035') |
  SHELL=/bin/bash script -qfec "$console" "$OUT/console.typescript" > /dev/null 2> "$OUT/console.host" || rc=$?
echo "console                rc=$rc (want 4: detached)" | tee -a "$R"
[[ $rc == 4 ]] || die "console did not detach"
grep -Fq 'FPGA SMOKE PASS' "$OUT/console.uart" || die "console smoke marker missing"
# 8. Bulk load / save of multi-GB images, DDR4 and HBM.
bulk=$(mktemp -d "${TMPDIR:-/tmp}/bulk.XXXXXXXX")
trap 'rm -rf "$bulk"' EXIT
dd if=/dev/urandom of="$bulk/source" bs=1M count=4096 status=none
[[ $(wc -c < "$bulk/source") -eq 4294967296 ]] || die "short bulk input"
sha256sum "$bulk/source" > "$OUT/bulk.sha256"
read -r expected _ < "$OUT/bulk.sha256"
for t in 1 8; do
  step "bulk-t$t" 0 --threads "$t" --verify \
    --load 0x100000000="$bulk/source" --load 0x1100000000="$bulk/source" \
    --bin "$FW/cpu_soc_test.bin" \
    --save 0x100000000="$bulk/ddr-$t:4G" --save 0x1100000000="$bulk/hbm-$t:4G"
  for saved in "$bulk/ddr-$t" "$bulk/hbm-$t"; do
    hash=$(sha256sum "$saved")
    echo "$hash" >> "$OUT/bulk.sha256"
    [[ ${hash%% *} == "$expected" ]] || die "$saved does not match the input"
    rm -f -- "$saved"
  done
done
# 9. Linux is mandatory when the caller specified a release DTB.
if [[ $# == 4 || -f $P/linux/Image ]]; then
  step linux 0 --linux --fw "$P/linux/fw_jump.bin" --image "$P/linux/Image" \
    --dtb "$DTB" --timeout 900 --exit LINUX_BOOT_OK
  grep -Fq 'LINUX_BOOT_OK' "$OUT/linux.uart" || die "no Linux boot marker"
  if [[ $# == 4 ]]; then
    grep -Eq 'timebase-frequency [0-9]+ Hz = the core clock' "$OUT/linux.host" ||
      die "Linux DTB timebase does not match the image"
  fi
  gzip -f "$OUT/linux.uart"
fi
echo "done $(date -u)" | tee -a "$R"
