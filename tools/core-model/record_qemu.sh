#!/usr/bin/env bash
# Records traces of real programs for the core model (docs/CORE_MODEL.md, "Real
# programs"): Slopcore Debian runs in QEMU, and the plugin qemu_trace.cpp writes
# down what the processor does.
#
#   tools/core-model/record_qemu.sh check   is the recorder right? Runs programs
#                                           that record.sh has recorded in the RTL
#   tools/core-model/record_qemu.sh         records the real programs
#   tools/core-model/record_qemu.sh memory  the same for replay_rtl.sh: one window
#                                           of each, and the memory at its start
#
# The traces are build/core-model/real/PROGRAM-N.trc.gz. COUNT=N sets the
# instructions of each, WINDOWS=N how many there are of each program.
#
# Needs Linux, QEMU 10 or newer with its plugins, a C++ compiler and GLib. In
# Debian 13 (a container will do, root is not needed):
#   apt-get install qemu-system-riscv g++ make pkgconf libglib2.0-dev curl zstd \
#     e2fsprogs device-tree-compiler
set -euo pipefail
cd "$(dirname "$0")/../.."

OUT=build/core-model
REAL=${REAL:-$OUT/real}
RELEASE=https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-2026-12-26
DTS=sw/linux/dts/slop-qemu.dts
DEBIAN=http://snapshot.debian.org/archive/debian/20261020T000000Z/pool/main
PROGRAMS=(boot gcc python gzip ssh)  # the numbers that guest.sh gives them
# What runs and is measured: a quarter more than 10 million, because the model
# only warms up in the first quarter.
COUNT=${COUNT:-13333334}
WINDOWS=${WINDOWS:-9}
SAVE=

# The extensions of the core with the vector unit, which record.sh simulates, and
# no other. The device tree names no vectors, so Linux does not use them. Like the
# core, this processor sets the A and D bits of page tables itself.
CPU=rv64i,m=true,a=true,f=true,d=true,c=true,s=true,u=true,mmu=true,pmp=true,sv39=on
CPU+=,zicsr=true,zifencei=true,zicntr=true,zihpm=true,zca=true,zcb=true,zcd=true
CPU+=,zba=true,zbb=true,zbc=true,zbs=true,zbkb=true,zbkc=true,zbkx=true,zicond=true
CPU+=,zkne=true,zknd=true,zknh=true,zve64d=true,vlen=512,elen=64

fetch() {  # fetch URL SHA256: into $OUT/download
  local file
  file=$OUT/download/$(basename "$1")
  mkdir -p $OUT/download
  [ -f "$file" ] || curl -fsSL --retry 5 -o "$file" "$1"
  echo "$2  $file" | sha256sum -c --quiet -
}

plugin() {
  local version
  version=$(qemu-system-riscv64 --version | sed -n 's/^QEMU emulator version \([0-9.]*\).*/\1/p')
  mkdir -p $OUT/qemu
  [ -f $OUT/qemu/qemu-plugin.h ] || curl -fsSL --retry 5 -o $OUT/qemu/qemu-plugin.h \
    "https://raw.githubusercontent.com/qemu/qemu/v$version/include/qemu/qemu-plugin.h"
  make -s -C tools/core-model all plugin
}

# ---- Is the recorder right? ----

# bare NAME IMAGE: a program without an operating system, from the reset on
bare() {
  local qemu
  rm -f "$OUT/check/$1".*
  qemu-system-riscv64 -M virt -cpu "$CPU" -m 2G -display none -monitor none \
    -serial "file:$OUT/check/$1.log" -bios "$2" \
    -plugin "$OUT/libqemu_trace.so,out=$OUT/check,count=1000000000,window=$1:0:0" &
  qemu=$!
  until grep -qs 'SLOP TEST' "$OUT/check/$1.log"; do kill -0 $qemu; sleep 0.2; done
  kill $qemu
  wait $qemu || true
}

# The counters of the RTL, summed over the measured regions, by the names of
# `misses`. Today's caches have 8 KiB in 2 ways and 16 KiB in 4 ways.
rtl_counters() {
  grep -o 'SLOP_PERF v1.*' "$1" | tr ' ' '\n' | awk -F= '
    BEGIN { split("instret ret_branch br_taken ret_jal ret_load ret_store ic_miss dc_miss", from, " ")
            split("instructions branches taken jal loads stores icache.8K.2way dcache.16K.4way", to, " ")
            for (i in from) name[from[i]] = to[i] }
    $1 in name { sum[name[$1]] += $2 }
    END { for (n in sum) print n, sum[n] }'
}

check() {
  local name failed=0
  mkdir -p $OUT/check
  for name in coremark programs; do
    bare $name $OUT/$name/$name.bin
    $OUT/misses $OUT/traces/$name.trc.gz > $OUT/check/$name.rtl
    $OUT/misses $OUT/check/$name.trc.gz > $OUT/check/$name.qemu
    rtl_counters $OUT/traces/$name.log > $OUT/check/$name.counters
    # Every event must come out the same from both traces. Before the measured
    # regions they differ: the programs wait for a different UART there.
    $OUT/misses cold $OUT/traces/$name.trc.gz > $OUT/check/$name.rtl.cold
    $OUT/misses cold $OUT/check/$name.trc.gz > $OUT/check/$name.qemu.cold
    awk -v program=$name '
      FILENAME ~ /counters$/ { rtl[$1] = $2; next }
      FILENAME ~ /rtl$/ { trace[$1] = $2; next }
      FILENAME ~ /qemu$/ { qemu[$1] = $2; next }
      FILENAME ~ /rtl.cold$/ { cold[$1] = $2; next }
      FNR == 1 { printf "%-26s %13s %13s %13s\n", program, "RTL counter", "RTL trace", "QEMU trace" }
      { differs = $2 != cold[$1]; bad += differs
        if (differs || $1 in rtl)
          printf "%-26s %13s %13s %13s%s\n", $1, rtl[$1], trace[$1], qemu[$1], differs ? "  DIFFERENT" : "" }
      END { printf "%d of %d events are different\n\n", bad, FNR; exit bad > 0 }' \
      $OUT/check/$name.{counters,rtl,qemu,rtl.cold,qemu.cold} || failed=1
  done
  return $failed
}

# ---- Real programs ----

# boot [QEMU ARGUMENTS]: Debian from the prepared disk, on a fresh copy of it
boot() {
  SLOP_LINUX_DIR=$OUT/download SLOP_ROOTFS_IMG=$REAL/disk.ext4 \
    timeout 3600 bash scripts/qemu_slop_boot.sh --icount --disk "$REAL/run.img" \
    -- -cpu "$CPU" -rtc base=2026-01-01,clock=vm "$@" < /dev/null
}

# Debian with an SSH server and guest.sh, which installs that server and runs
# in every boot.
disk() {
  [ ! -f "$REAL/disk.ext4" ] || return 0
  local file deb
  fetch $RELEASE/fw_jump.bin d98908b4ce2187b3a7e26b27f78747b03eb9bd2ee457e4e974d05a49649cacbf
  fetch $RELEASE/Image 2c716086d2d280d70d0dde05903fc00b0238ad40fb05ad4d32c73cf5692a2fad
  file=slop-debian-13-riscv64.ext4.zst
  fetch $RELEASE/$file 5b06b971093808e89d4141acc086ddf785db673e9b582483261a24c36cfec8d3
  zstd -dqf --sparse $OUT/download/$file -o "$REAL/run.img"
  cat > "$REAL/service" <<'END'
[Unit]
Description=Real programs for the core model
DefaultDependencies=no
After=multi-user.target
[Service]
Type=oneshot
ExecStart=/bin/sh /root/real-programs/guest.sh
StandardOutput=journal+console
StandardError=journal+console
END
  {
    echo "mkdir /root/real-programs"
    echo "cd /root/real-programs"
    echo "write tools/core-model/guest.sh guest.sh"
    echo "write tools/linux-check/qemu_slop_check.c qemu_slop_check.c"
    while read -r sha deb; do
      fetch "$DEBIAN/$deb" "$sha" >&2
      echo "write $OUT/download/$(basename "$deb") $(basename "$deb")"
    done <<'END'
06f57163981c90431762a3e69277134855b3df41479b54478e061559f44c8dee o/openssh/openssh-server_10.0p1-7+deb13u4_riscv64.deb
8297b413c7c0cd617879b620139cd43c8524797b559ff272b92787d13788fba9 o/openssh/openssh-client_10.0p1-7+deb13u4_riscv64.deb
9aa7e12ac1e9b76237f6cf230fa2d794f5ac6fac1ea80259ed28ae828c8fbff8 o/openssh/openssh-sftp-server_10.0p1-7+deb13u4_riscv64.deb
8a5866d3036a1645a1cff2bfe7dcf5b62e8d2c30ec31a115d4ccd2486645a54e d/dh-runit/runit-helper_2.16.4_all.deb
06a0a674f3cc98a25aa9f68409bb5fbad1d6ac6bbadc1cc8919d4cf28dd149bc t/tcp-wrappers/libwrap0_7.6.q-36_riscv64.deb
05b9964dfe8bd3ab260ad2aedde938142ec8ba6fe9142cd9e3e0a971b5ea1259 w/wtmpdb/libwtmpdb0_0.73.0-3+deb13u1_riscv64.deb
e50984d2e1ef6300e3fd51303839842189a077b10cb5cadff1923df10c61c493 a/adduser/adduser_3.152_all.deb
7a770e1c14a7b587e46423fd29f531f4af0e7beca543a241ce9628dd50256d5e libe/libedit/libedit2_3.1-20250104-1_riscv64.deb
2a545409c81404e0cebb612697084a13dfbe5f9ce9cabf5c5cb57b017153d3f3 libf/libfido2/libfido2-1_1.15.0-1+b1_riscv64.deb
6a74db76cbd5ea64d9fd718af2befe792d110cc6a3693c606173131e7eadaf7b libc/libcbor/libcbor0.10_0.10.2-2_riscv64.deb
END
    echo "cd /etc/systemd/system"
    echo "write $REAL/service real-programs.service"
    echo "mkdir multi-user.target.wants"
    echo "cd multi-user.target.wants"
    echo "symlink real-programs.service ../real-programs.service"
  } > "$REAL/debugfs"
  debugfs -w -f "$REAL/debugfs" "$REAL/run.img" > "$REAL/debugfs.log" 2>&1
  boot > "$REAL/prepare.log"
  grep -q 'REAL PROGRAMS: ready' "$REAL/prepare.log"
  mv "$REAL/run.img" "$REAL/disk.ext4"
}

# The windows of all programs, in order: evenly spread, none at a program's
# start. $1: the instructions of each program.
windows() {
  local number total k start
  while read -r number total; do
    [ "$number" -lt ${#PROGRAMS[@]} ] || continue
    for ((k = 1; k <= WINDOWS; k++)); do
      start=$((total * k / (WINDOWS + 1) - COUNT / 2))
      [ $start -ge 0 ] || continue
      printf ',window=%s-%d:%d:%d' "${PROGRAMS[number]}" $k "$number" $start
    done
  done < "$1"
}

real() {
  mkdir -p "$REAL/count" $OUT/download
  # The device tree of the release still has the hypervisor extension.
  dtc -q -O dtb -p 4096 -i sw/linux/dts -o $OUT/download/slop-qemu.dtb "$DTS"
  disk
  # Once to count the instructions, once to record.
  rm -f "$REAL/run.img"
  boot -plugin "$OUT/libqemu_trace.so,out=$REAL/count" > "$REAL/count.log"
  grep 'REAL PROGRAMS' "$REAL/count.log"
  cat "$REAL/count/instructions.txt"
  rm -f "$REAL/run.img"
  boot -plugin "$OUT/libqemu_trace.so,out=$REAL,count=$COUNT$SAVE$(windows "$REAL/count/instructions.txt")" \
    > "$REAL/record.log"
  rm -f "$REAL/run.img"
}

# With little memory, because all of it is saved, and with the clock of the F2, so
# that the kernel sets its timer for the RTL.
memory() {
  REAL=$OUT/rtl WINDOWS=1 DTS=$OUT/rtl/memory.dts
  SAVE=,memory=$((2 << 30)),disk=$REAL/run.img
  mkdir -p "$REAL"
  cat > "$DTS" <<END
/include/ "slop-qemu.dts"
/ {
	chosen { bootargs = "$(sed -n 's/.*bootargs = "\(.*\)";/\1/p' sw/linux/dts/slop-f2.dts) mem=2G"; };
	cpus { timebase-frequency = <62500000>; };
};
END
  real
}

plugin
case ${1:-real} in
  check) check ;;
  real) real ;;
  memory) memory ;;
  *) echo "record_qemu.sh: check, memory or nothing" >&2; exit 2 ;;
esac
