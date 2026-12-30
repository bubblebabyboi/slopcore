#!/usr/bin/env bash
# Exercise the F2 session driver locally. The driver sees a private SDK, host
# and payload. No privileged command, terminal, hardware or large file needed.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
work=$(cd "$work" && pwd -P)
export TMPDIR=$work/tmp
payload=$work/payload
image=agfi-0123456789abcdef0
tree=slop-f2-100.dtb
mkdir -p "$work"/{bin,host,scripts,tmp} "$payload"/{fw,examples,linux}
cp scripts/f2_platform_tests.sh "$work/scripts/"
if grep -q '/tmp/slop-' "$work/scripts/f2_platform_tests.sh"; then
  echo 'refusing to test a script with shared bulk files' >&2
  exit 1
fi
for f in fw/{cpu_soc_test,fpga_smoke_test,f2_platform_test,f2_memtest,ram_range_test}.bin \
         fw/fpga_smoke_uart_in.txt examples/{hello,vector_dot,timer_irq,sha256,aes,crypto_instr,fp_math,block_timer,event_counters,hbm_touch}.bin \
         linux/{fw_jump.bin,s_hello.bin,slop-f2.dtb,"$tree",slop-f2-100-v.dtb}; do
  echo "mock $f" > "$payload/$f"
done

# Do not fall back to the system's sudo, dd, script, AWS CLI or FPGA SDK.
for cmd in awk basename bash cat cp date dirname grep gzip head ls mkdir mktemp rm sed sha256sum tail tee uname; do
  ln -s "$(type -P "$cmd")" "$work/bin/$cmd"
done
cat > "$work/mock" <<'MOCK'
#!/bin/bash
set -euo pipefail
inject() { echo "$1" >> "$MOCK_DIR/injected"; }
wrong=agfi-aaaaaaaaaaaaaaaaa
case ${0##*/} in
  sudo)
    case "$1" in "$MOCK_DIR/host/slop_host"|fpga-load-local-image|fpga-describe-local-image) exec "$@" ;; esac
    exit 1 ;;
  sleep) exit 0 ;;
  lscpu) echo 'Model name: fixture' ;;
  wc)
    [[ $* == -c ]]
    read -r text
    if [[ $MOCK_FAULT == short ]]; then inject short; echo 4096; exit 0; fi
    case "$text" in
      'tiny DDR and HBM sample'|damaged) echo 4294967296 ;;
      *) exit 1 ;;
    esac ;;
  fpga-load-local-image)
    [[ " $* " == *" -I $MOCK_IMAGE "* ]]
    echo "$MOCK_IMAGE" > "$MOCK_DIR/loaded"
    # A correct slot ID must not hide a failed load.
    if [[ $MOCK_FAULT == load ]]; then inject load; exit 1; fi ;;
  fpga-describe-local-image)
    id=$wrong
    if [[ -f $MOCK_DIR/loaded ]]; then
      id=$MOCK_IMAGE
      if [[ $MOCK_FAULT == wrong-image ]]; then inject wrong-image; id=$wrong; fi
    fi
    echo "AFI 0 $id loaded 0 ok 0 0x10212415" ;;
  dd)
    [[ " $* " == *" bs=1M "* && " $* " == *" count=4096 "* ]]
    for arg; do
      if [[ $arg == "of=$TMPDIR/"*/* ]]; then
        echo 'tiny DDR and HBM sample' > "${arg#of=}"
        echo "${arg#of=}" > "$MOCK_DIR/source"
        exit 0
      fi
    done
    exit 1 ;;
  script)
    [[ $* == *--console* && $* == *--log* && $(cat) == *$'\035' ]]
    if [[ $MOCK_FAULT == console-marker ]]; then inject console-marker; echo 'wrong text'
    else echo 'FPGA SMOKE PASS'; fi > "$MOCK_OUT/console.uart"
    if [[ $MOCK_FAULT == console-exit ]]; then inject console-exit; exit 0; fi
    exit 4 ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$work/mock"
for cmd in sudo sleep lscpu wc fpga-load-local-image fpga-describe-local-image dd script; do
  ln -s ../mock "$work/bin/$cmd"
done

cat > "$work/host/slop_host" <<'HOST'
#!/bin/bash
set -euo pipefail
inject() { echo "$1" >> "$MOCK_DIR/injected"; }
fail() { echo "[slop_host] result: FAIL ($1)" >&2; exit 1; }
echo "$*" >> "$MOCK_DIR/calls"
case " $* " in
  *" --info "*)
    if [[ $MOCK_FAULT == host-image && $* == *"--calibrate 5"* ]]; then
      inject host-image
      MOCK_IMAGE=agfi-00000000000000000
    fi
    printf 'slot=0\nafi=%s\ncore_clk_khz=100000\nvector_bits=%s\n' "$MOCK_IMAGE" "$MOCK_BITS"
    if [[ $* == *"--calibrate 5"* ]]; then echo core_clk_hz=100000137
    else echo core_clk_hz=100000000; fi
    if [[ $MOCK_BITS == 0 ]]; then echo "dtb=$MOCK_TREE"; else echo dtb=slop-f2-100-v.dtb; fi
    if [[ $* == *"--calibrate 5"* ]]; then
      echo '[slop_host] calibrated core clock: 100000000.0 Hz over 5.0 s' >&2
    fi
    exit 0 ;;
  *" --threads "*)
    src=$(cat "$MOCK_DIR/source")
    [[ $* == *"--load 0x100000000=$src"* && $* == *"--load 0x1100000000=$src"* ]]
    for arg; do
      [[ $arg == *"=$TMPDIR/"*/*:4G ]] || continue
      dst=${arg#*=}
      # A missing second save must not be mistaken for the first one.
      case "$MOCK_FAULT ${arg%%=*} $* " in
        "stale 0x1100000000 "*"--threads 8 "*) inject stale ;;
        "ddr 0x100000000 "*"--threads 1 "*|"hbm 0x1100000000 "*"--threads 8 "*)
          inject "$MOCK_FAULT"; echo damaged > "${dst%:4G}" ;;
        *) cp "$src" "${dst%:4G}" ;;
      esac
    done ;;
  *" --memtest "*) if [[ $MOCK_FAULT == host ]]; then inject host; exit 2; fi ;;
  *cpu_soc_test.bin*" --scrub never "*|*" --scrub never "*cpu_soc_test.bin*)
    if [[ $MOCK_FAULT == ecc ]]; then inject ecc; fail timeout; fi
    case "$MOCK_FAULT" in
      clean|missing-pass|masked-error|unexpected-scrub)
        inject "$MOCK_FAULT"
        if [[ $MOCK_FAULT != missing-pass ]]; then echo 'SOC CPU PASS'; fi
        if [[ $MOCK_FAULT == masked-error ]]; then echo '[slop_host] first memory error: SLVERR' >&2; fi
        if [[ $MOCK_FAULT == unexpected-scrub ]]; then echo '[slop_host] scrubbed DDR4 (64 GiB)' >&2; fi
        echo '[slop_host] result: PASS (SOC CPU PASS)' >&2
        exit 0 ;;
    esac
    echo '[slop_host] first memory error: read of SoC PA 0x80000000: SLVERR' >&2
    fail 'memory error (STATUS.mem_err)' ;;
  *cpu_soc_test.bin*)
    if [[ $MOCK_FAULT == no-scrub ]]; then inject no-scrub
    else echo '[slop_host] scrubbed DDR4 (64 GiB)' >&2; fi
    echo 'SOC CPU PASS'
    echo '[slop_host] result: PASS (SOC CPU PASS)' >&2
    exit 0 ;;
  *" --ignore-mem-err "*)
    addr=0x0000001480000000
    if [[ $MOCK_FAULT == missing-capture && $* == *f2_platform_test.bin* ]]; then
      inject missing-capture
    else
      if [[ $MOCK_FAULT == wrong-address && $* == *ram_range_test.bin* ]]; then
        inject wrong-address
        addr=0x0000001480000040
      fi
      echo "[slop_host] first memory error: read of SoC PA $addr (len 0): outside the RAM window (no AXI transaction)" >&2
    fi ;;
  *" --mailbox 0x100 "*)
    if [[ $MOCK_FAULT == code ]]; then inject code; fail 'finisher: fail'; fi
    echo '[slop_host] finisher fail code 42 (0x002a3333)' >&2
    fail 'finisher: fail' ;;
  *" --mailbox 0x202 "*)
    [[ $* == *"--save 0xC80000000=$MOCK_OUT/pmem-after.bin:4K"* ]]
    if [[ $MOCK_FAULT == pmem ]]; then inject pmem; echo PMEMDISK
    else echo REBOOTED; fi > "$MOCK_OUT/pmem-after.bin" ;;
  *block_timer.bin*)
    [[ $* == *"--exit SLOP TEST PASS block_timer" ]]
    case "$MOCK_FAULT" in
      timer-clock) inject timer-clock; echo 'block timer clock: 250000000 Hz' ;;
      timer-missing) inject timer-missing ;;
      *) printf 'block timer clock: 100000000 Hz\r\n' ;;
    esac
    if [[ $MOCK_FAULT == timer-failed ]]; then inject timer-failed
    else printf 'SLOP TEST PASS block_timer'; fi ;;
  *vector_dot.bin*)
    if [[ $MOCK_BITS == 0 ]]; then
      if [[ $MOCK_FAULT == vector ]]; then inject vector; fail FAIL; fi
      echo 'error: built for vectors (VECTOR=1), but this core has no vector unit'
      fail FAIL
    fi ;;
  *" --linux "*)
    for arg; do
      if [[ $arg == *.dtb ]]; then dtb=$arg; fi
    done
    if [[ $MOCK_FAULT == timebase ]]; then
      inject timebase
      echo "[slop_host] WARNING: $dtb: timebase-frequency 62500000 Hz, but the core clock is 100000000 Hz: loaded with 100000000 Hz" >&2
    else
      echo "[slop_host] $dtb: timebase-frequency 100000000 Hz = the core clock" >&2
    fi
    if [[ $MOCK_FAULT == linux-marker ]]; then inject linux-marker; echo 'wrong text'
    else echo SLOP_LINUX_BOOT_OK; fi ;;
esac
echo '[slop_host] result: PASS (fixture)' >&2
HOST
chmod +x "$work/host/slop_host"

check() {  # fault or good, vector width, optional required Linux DTB
  local fault=$1 bits=$2 out=$work/$1-$2-${3:-optional}
  shift 2
  rm -f "$work"/{loaded,source,calls,injected}
  if [[ $fault == missing || $# == 0 ]]; then rm -f "$payload/linux/Image"
  else echo kernel > "$payload/linux/Image"; fi
  echo 'mock HBM' > "$payload/examples/hbm_touch.bin"
  if [[ $fault == missing-hbm ]]; then rm "$payload/examples/hbm_touch.bin"; fi
  if [[ $fault == existing ]]; then mkdir "$out"; echo old > "$out/results.txt"; fi
  local rc=0
  PATH=$work/bin MOCK_DIR=$work MOCK_OUT=$out MOCK_FAULT=$fault MOCK_BITS=$bits \
    MOCK_IMAGE=$image MOCK_TREE=$tree bash "$work/scripts/f2_platform_tests.sh" "$image" "$payload" "$out" "$@" \
    > "$work/log" 2>&1 || rc=$?
  if [[ $fault == good || $fault == clean ]]; then
    [[ $rc == 0 ]] || { cat "$work/log" >&2; exit 1; }
    if [[ $fault == clean ]]; then
      grep -Fq '#62 not reproduced' "$out/results.txt"
    fi
    for step in ecc62-noscrub cpu-scrub memtest-engine platform platform-oob platform-failcode platform-reboot \
                memtest-core ram-range ram-range-outside smoke s_hello ex-hello ex-vector_dot ex-hbm_touch console bulk-t1 bulk-t8; do
      grep -q "^$step " "$out/results.txt" || { echo "missed $step" >&2; exit 1; }
    done
    if [[ $# != 0 ]]; then
      grep -F -- '--linux' "$work/calls" | grep -Fq -- "--dtb $payload/linux/$1" ||
        { echo "Linux did not use $1" >&2; exit 1; }
      grep -q '^linux ' "$out/results.txt"
    else
      ! grep -q -- '--linux' "$work/calls" || exit 1
    fi
  else
    [[ $rc != 0 ]] || { echo "accepted $fault" >&2; exit 1; }
    if [[ $fault == missing || $fault == missing-hbm || $fault == existing ]]; then
      [[ ! -e $work/loaded ]] || { echo "loaded despite $fault" >&2; exit 1; }
    else
      grep -qx "$fault" "$work/injected" || { echo "did not reach $fault" >&2; cat "$work/log" >&2; exit 1; }
    fi
  fi
  [[ -z $(ls -A "$TMPDIR") ]] || { echo "bulk files left after $fault" >&2; exit 1; }
}
check good 0
check clean 0 "$tree"
check good 0 "$tree"
check good 512 "$tree"
check good 512 slop-f2-100-v.dtb
for bad in load wrong-image host-image host ecc missing-pass masked-error unexpected-scrub no-scrub \
           code vector pmem missing-capture wrong-address short ddr hbm stale existing \
           console-exit console-marker missing missing-hbm linux-marker timebase \
           timer-clock timer-missing timer-failed; do
  check "$bad" 0 "$tree"
done
echo 'platform_test: mock F2 sessions and failure checks passed'
