#!/usr/bin/env bash
# Compile the Slopcore device trees (issue #68) from the one source
# sw/linux/dts/slop.dtsi:
#   build/linux/slop-f2.dtb    AWS F2: 48 GiB DDR4 (node 0) + 16 GiB pmem
#                               disk + 16 GiB HBM (node 1), 62.5 MHz timebase
#                               (AFIs with the B1 core clock)
#   build/linux/slop-f2-100.dtb  the same F2 board with the 100 MHz
#                               timebase (AFIs with the B5 core clock, #53)
#   build/linux/slop-f2-250.dtb  the same board for the 250 MHz target
#   build/linux/slop-f2-254.dtb  the same board for the 254.605263 MHz target
#   build/linux/slop-f2-266.dtb  intermediate 800/3 MHz clock
#   build/linux/slop-f2-300.dtb  the same board at 300 MHz (intermediate)
#   build/linux/slop-f2-322.dtb  the same board for the 322.265625 MHz target
#   build/linux/slop-qemu.dtb  QEMU virt reference (same map, 10 MHz)
#   build/linux/slop-sim.dtb   Verilator: 128 MiB, embedded initramfs
#   build/linux/slop.dtb       sw/linux/slop.dts = slop-sim (historic name)
#   build/linux/slop-*-v.dtb   the same trees for a core with the vector unit
#                               (SLOP_VECTOR=1, docs/FPGA_F2.md). Those without
#                               -v also boot there; Linux then uses no vectors.
# Needs dtc (apt install device-tree-compiler). The blobs carry 4 KiB of
# padding for OpenSBI's in-place fixups.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/linux
# What Linux needs to know of the vector unit. VLEN has no entry: the kernel
# reads the CSR vlenb.
vector=(zve32x zve32f zve64x zve64f zve64d)
sums=()
for b in f2 f2-100 f2-250 f2-254 f2-266 f2-300 f2-322 qemu sim; do  # sw/linux/slop.dts == slop-sim.dts
  t=build/linux/slop-$b.dtb v=build/linux/slop-$b-v.dtb
  dtc -q -I dts -O dtb -p 4096 -o "$t" "sw/linux/dts/slop-$b.dts"
  cp "$t" "$v.tmp"
  isa=$(fdtget "$t" /cpus/cpu@0 riscv,isa)
  read -r -a list <<< "$(fdtget "$t" /cpus/cpu@0 riscv,isa-extensions)"
  fdtput -t s "$v.tmp" /cpus/cpu@0 riscv,isa "$isa$(printf '_%s' "${vector[@]}")"
  fdtput -t s "$v.tmp" /cpus/cpu@0 riscv,isa-extensions "${list[@]}" "${vector[@]}"
  dtc -q -I dtb -O dtb -p 4096 -o "$v" "$v.tmp"  # fdtput takes the padding away
  rm "$v.tmp"
  sums+=("slop-$b.dtb" "slop-$b-v.dtb")
done
# Check both final trees in Hz. OCL reports the core rate rounded to kHz.
check_timebase() {
  local board=$1 expected=$2 file hz
  for file in build/linux/slop-"$board"{,-v}.dtb; do
    hz=$(fdtget -t u "$file" /cpus timebase-frequency)
    if [[ $hz != "$expected" ]]; then
      echo "$file: expected a $expected Hz timebase, got $hz" >&2
      exit 1
    fi
  done
}
check_timebase f2-250 250000000
check_timebase f2-254 254605263
check_timebase f2-266 266666667
check_timebase f2-300 300000000
check_timebase f2-322 322265625
dtc -q -I dts -O dtb -p 4096 -o build/linux/slop.dtb sw/linux/slop.dts
cmp -s build/linux/slop.dtb build/linux/slop-sim.dtb
( cd build/linux && sha256sum "${sums[@]}" > dtb.sha256 && cat dtb.sha256 )
