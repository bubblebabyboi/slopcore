#!/usr/bin/env bash
# Exercise the optional F2 clock source without Vivado or the HDK.
set -euo pipefail
cd "$(dirname "$0")/../../.."
out=build/mmcm-test
mkdir -p "$out"
# Compile separate C++ files to avoid Verilator's Python includer (#247).
verilator --cc --exe --build -j 1 -MAKEFLAGS VM_PARALLEL_BUILDS=1 -CFLAGS -std=c++17 \
  -MAKEFLAGS OPT_GLOBAL=-O0 -MAKEFLAGS OPT_FAST=-O0 \
  --Mdir "$out" --top-module mmcm_test fpga/cl_slop/design/slop_mmcm_322.sv \
  -Irtl/core rtl/core/slop_pkg.sv rtl/fpga/slop_ocl_regs.sv \
  fpga/test/mmcm/mmcm_test.sv "$PWD/fpga/test/mmcm/mmcm_test.cpp"
"$out/Vmmcm_test"
