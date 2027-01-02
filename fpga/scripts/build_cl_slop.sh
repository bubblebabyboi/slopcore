#!/usr/bin/env bash
# Build the Slopcore AWS F2 CL design checkpoint (issue #54) with the
# aws-fpga HDK (v2.3.5, Small Shell) on an F2 Developer AMI.
#
#   fpga/scripts/build_cl_slop.sh [--recipe-b B1 | --mmcm-250 | --mmcm-254 | --mmcm-266 | --mmcm-300 | --mmcm-322] [--recipe-hbm H0] [--tag YYYY_MM_DD-HHMMSS]
#                                  [--flow BuildAll|SynthCL|ImplCL] [--timing-placement]
#                                  [--vector|--no-vector] [--mmu|--no-mmu] [--reference-core]
#                                  [--dcache-kib 32|128] [--l2-kib 0|1024|4096] [--define NAME[=VALUE]]...
#
# Needs AWS_FPGA_REPO_DIR (an aws-fpga checkout at tag v2.3.5) or
# ~/src/project_data/aws-fpga, and Vivado on PATH (the Developer AMI's
# login shell). Always builds unencrypted (--no-encrypt) so the AFI
# can be published and rebuilt from this repository.
#
# The image has the out-of-order core, or with --reference-core the reference
# core of the tests (docs/VERIFICATION.md). Both have the structures that an
# FPGA needs for its clock (SLOP_FPGA_TIMING, SLOP_VRF_OREG). --fpga-timing,
# which older commands have, asks for the same and changes nothing.
# The MMU is on by default. --no-mmu builds for bare physical addresses.
# --dcache-kib 128 selects the experimental out-of-order data cache.
# Both cores default to 32 KiB. The instruction cache stays at 64 KiB.
# --l2-kib reserves UltraRAM at synthesis. Default 0. Use slop_host --l2
# to enable the cache at runtime on a 1024 or 4096 KiB image.
# --vector puts the vector unit into the image, --no-vector leaves it out. With
# neither, the line in rtl/core/slop_pkg.sv decides.
# --define adds any other Verilog define.
# --timing-placement selects ExtraTimingOpt in place of SSI_SpreadLogic_high.
# --mmcm-250 selects the 250 MHz fixed core clock.
# --mmcm-254 selects the nominal 254.605263 MHz fixed core clock.
# --mmcm-266 selects 800/3 MHz. --mmcm-300 selects 300 MHz.
# --mmcm-322 selects the experimental fixed 322.265625 MHz core clock.
# Otherwise core clock = AWS_CLK_GEN clk_extra_b1, frequency by group-B recipe:
#   B1 (default) 62.5 MHz, B4 75 MHz, B5 100 MHz  (B0 125, B2 225, B3 62.5)
# Groups A/C are unused (HDK defaults A1, C0). HBM group: clk_hbm_axi
# for the HBM AXI port, recipe H0 = 250 MHz by default (one port at
# 32 B x 250 MHz is twice what the core-clock memory engine can use; the
# HDK's 450 MHz H2 does not close the HBM port -> AXI3 slice CE path
# with the SoC floorplan, see docs/FPGA_F2.md).
#
# Output: fpga/cl_slop/build/checkpoints/<TAG>.Developer_CL.tar
# (+ <TAG>.slop_source.txt: the Slopcore and aws-fpga commits built, MMU
# and vector choices, cache sizes and the defines;
# a `git archive` export can carry the commit in a .git-rev file)
# (DCP + manifest for create-fpga-image, issue #55) and reports in
# fpga/cl_slop/build/reports/.
set -euo pipefail
RECIPE_B=B1
EXPLICIT_B=0
MMCM=0
RECIPE_HBM=H0
TAG=""
FLOW=BuildAll
PLACE=SSI_SpreadLogic_high
VECTOR=
MMU=
DCACHE_KIB=
L2_KIB=
DEFINES=(SLOP_FPGA_TIMING SLOP_VRF_OREG)
while [ $# -gt 0 ]; do
  case "$1" in
    --recipe-b) RECIPE_B="$2"; EXPLICIT_B=1; shift 2 ;;
    --mmcm-250|--mmcm-254|--mmcm-266|--mmcm-300|--mmcm-322)
      [ "$MMCM" = 0 ] || { echo "fixed clock options are mutually exclusive" >&2; exit 2; }
      MMCM=${1#--mmcm-}; shift ;;
    --recipe-hbm) RECIPE_HBM="$2"; shift 2 ;;
    --tag) TAG="$2"; shift 2 ;;
    --flow) FLOW="$2"; shift 2 ;;
    --timing-placement) PLACE=ExtraTimingOpt; shift ;;
    --fpga-timing) shift ;;
    --mmu|--no-mmu)
      [ -z "$MMU" ] || { echo "choose --mmu or --no-mmu only once" >&2; exit 2; }
      if [ "$1" = --mmu ]; then MMU=1; else MMU=0; fi
      shift ;;
    --dcache-kib)
      [ -z "$DCACHE_KIB" ] || { echo "choose --dcache-kib only once" >&2; exit 2; }
      case "${2:-}" in
        32|128) DCACHE_KIB=$2 ;;
        *) echo "--dcache-kib expects 32 or 128" >&2; exit 2 ;;
      esac
      shift 2 ;;
    --l2-kib)
      [ -z "$L2_KIB" ] || { echo "choose --l2-kib only once" >&2; exit 2; }
      case "${2:-}" in
        0|1024|4096) L2_KIB=$2 ;;
        *) echo "--l2-kib expects 0, 1024 or 4096" >&2; exit 2 ;;
      esac
      shift 2 ;;
    --vector) VECTOR=1; shift ;;
    --no-vector) VECTOR=0; shift ;;
    --reference-core) DEFINES+=(SLOP_INORDER); shift ;;
    --define)
      [[ "${2:-}" =~ ^[A-Za-z_][A-Za-z0-9_]*(=[A-Za-z0-9_]+)?$ ]] ||
        { echo "--define takes NAME or NAME=VALUE" >&2; exit 2; }
      [[ "${2%%=*}" != SLOP_MMU ]] || { echo "use --mmu or --no-mmu" >&2; exit 2; }
      [[ "${2%%=*}" != SLOP_DCACHE_128 ]] || { echo "use --dcache-kib" >&2; exit 2; }
      [[ "${2%%=*}" != SLOP_L2_KIB ]] || { echo "use --l2-kib" >&2; exit 2; }
      [[ "$2" != SLOP_VECTOR* ]] || { echo "use --vector or --no-vector" >&2; exit 2; }
      case "${2%%=*}" in
        SLOP_MMCM_*|SLOP_LOCAL_MMCM_HZ|SLOP_CORE_CLK_KHZ|SLOP_CORE_CLK_HZ)
          echo "use --mmcm-250, --mmcm-254, --mmcm-266, --mmcm-300, --mmcm-322 or --recipe-b to select the core clock" >&2; exit 2 ;;
      esac
      DEFINES+=("$2"); shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
if [ "$MMCM" != 0 ]; then
  [ "$EXPLICIT_B" = 0 ] || { echo "--mmcm-$MMCM and --recipe-b are mutually exclusive" >&2; exit 2; }
  [ "$FLOW" != ImplCL ] || { echo "--mmcm-$MMCM needs fresh synthesis (SynthCL or BuildAll)" >&2; exit 2; }
  DEFINES+=("SLOP_MMCM_$MMCM")
fi
[[ "$FLOW" =~ ^(BuildAll|SynthCL|ImplCL)$ ]] || { echo "unknown flow $FLOW" >&2; exit 2; }
if [[ $FLOW == SynthCL && $PLACE == ExtraTimingOpt ]]; then
  echo "--timing-placement requires a flow that runs placement" >&2
  exit 2
fi
[[ "$RECIPE_B" =~ ^B[0-5]$ ]] || { echo "unknown recipe $RECIPE_B" >&2; exit 2; }
[[ "$RECIPE_HBM" =~ ^H[0-5]$ ]] || { echo "unknown recipe $RECIPE_HBM" >&2; exit 2; }
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ -n "$VECTOR" ]; then
  DEFINES+=("SLOP_VECTOR=$VECTOR")
else
  VECTOR=$(sed -n 's/^ *localparam int unsigned VECTOR = \([01]\);.*/\1/p' "$REPO/rtl/core/slop_pkg.sv")
  [ -n "$VECTOR" ] || { echo "rtl/core/slop_pkg.sv does not say if there is a vector unit" >&2; exit 1; }
fi
if [ "$FLOW" = ImplCL ]; then
  [ -z "$MMU" ] || { echo "select --mmu or --no-mmu at synthesis" >&2; exit 2; }
  MMU=from-checkpoint
elif [ -n "$MMU" ]; then
  DEFINES+=("SLOP_MMU=$MMU")
else
  MMU=$(sed -n 's/^ *localparam int unsigned MMU = \([01]\);.*/\1/p' "$REPO/rtl/core/slop_pkg.sv")
  [ -n "$MMU" ] || { echo "rtl/core/slop_pkg.sv does not say if there is an MMU" >&2; exit 1; }
fi
if [ "$FLOW" = ImplCL ]; then
  [ -z "$DCACHE_KIB" ] || { echo "select --dcache-kib at synthesis" >&2; exit 2; }
  DCACHE_KIB=from-checkpoint
else
  DCACHE_KIB=${DCACHE_KIB:-32}
  if [ "$DCACHE_KIB" = 128 ]; then
    # --define SLOP_INORDER=0 also counts as defined in Verilog.
    for def in "${DEFINES[@]}"; do
      [[ "${def%%=*}" != SLOP_INORDER ]] ||
        { echo "--dcache-kib 128 requires the out-of-order core" >&2; exit 2; }
    done
    DEFINES+=(SLOP_DCACHE_128)
  fi
fi
if [ "$FLOW" = ImplCL ]; then
  [ -z "$L2_KIB" ] || { echo "select --l2-kib at synthesis" >&2; exit 2; }
  L2_KIB=from-checkpoint
else
  L2_KIB=${L2_KIB:-0}
  if [ "$L2_KIB" != 0 ]; then DEFINES+=("SLOP_L2_KIB=$L2_KIB"); fi
fi
AWS_FPGA_REPO_DIR="${AWS_FPGA_REPO_DIR:-$HOME/src/project_data/aws-fpga}"
export CL_DIR="$REPO/fpga/cl_slop"
# Verilog defines for synth_cl_slop.tcl (space separated).
export SLOP_CL_DEFINES="${DEFINES[*]}"
# hdk_setup.sh is not -u/-e clean.
set +euo pipefail
cd "$AWS_FPGA_REPO_DIR"
# shellcheck disable=SC1091
source hdk_setup.sh > "$CL_DIR/build/hdk_setup.log" 2>&1
set -euo pipefail
[ -n "${HDK_SHELL_DIR:-}" ] || {
  echo "hdk_setup.sh failed; see $CL_DIR/build/hdk_setup.log" >&2; exit 1; }
grep -q "RELEASE_VERSION=2.3.5" "$AWS_FPGA_REPO_DIR/release_version.txt" ||
  echo "WARNING: aws-fpga is not v2.3.5 ($(cat "$AWS_FPGA_REPO_DIR/release_version.txt"))" >&2
S="$CL_DIR/build/scripts"
for f in build_all.tcl build_level_1_cl.tcl; do
  ln -sf "$HDK_SHELL_DIR/build/scripts/$f" "$S/$f"
done
cd "$S"
# The tag is also the "date" in the manifest of the AFI, so it keeps the HDK's
# own timestamp format.
[ -n "$TAG" ] || TAG=$(date +%Y_%m_%d-%H%M%S)
[[ "$TAG" =~ ^[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{6}$ ]] ||
  { echo "--tag must look like YYYY_MM_DD-HHMMSS (manifest date field)" >&2; exit 2; }
REV=$(cat "$REPO/.git-rev" 2>/dev/null || git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)
mkdir -p "$CL_DIR/build/checkpoints"
if [ "$MMCM" != 0 ]; then
  for prior in "$CL_DIR/build/checkpoints/"{cl_slop.,}"$TAG".*; do
    [ ! -e "$prior" ] || { echo "--mmcm-$MMCM needs a new build tag" >&2; exit 2; }
  done
fi
{
  echo "slop $REV recipe_b=$RECIPE_B recipe_hbm=$RECIPE_HBM vector=$VECTOR defines=${SLOP_CL_DEFINES// /,} aws-fpga $(git -C "$AWS_FPGA_REPO_DIR" rev-parse HEAD 2>/dev/null)"
  echo "mmu=$MMU"
  echo "dcache_kib=$DCACHE_KIB"
  echo "l2_kib=$L2_KIB"
  if [[ $FLOW != SynthCL ]]; then echo "place=$PLACE"; fi
} > "$CL_DIR/build/checkpoints/$TAG.slop_source.txt"
echo "build_cl_slop: tag $TAG, slop $REV, recipe_b=$RECIPE_B recipe_hbm=$RECIPE_HBM mmu=$MMU vector=$VECTOR defines=${SLOP_CL_DEFINES// /,}"

# The rest is what the HDK's aws_build_dcp_from_cl.py does (v2.3.5), without
# Python (#257). build_all.tcl reads these variables and the arguments behind
# -tclargs: directives for place, phys_opt and route, then
# the clock recipes of the groups A, B, C and HBM.
RECIPES=(A1 "$RECIPE_B" C0 "$RECIPE_HBM")
export CL=cl_slop SHELL_MODE=small_shell BUILD_FLOW="$FLOW" ENCRYPT=0 BUILD_TAG="$TAG"
SECONDS=0
status=0
vivado -mode batch -source build_all.tcl -log "$TAG.vivado.log" \
  -tclargs "$PLACE" AggressiveExplore AggressiveExplore "${RECIPES[@]}" || status=$?
echo "build_cl_slop: vivado ended with status $status after $((SECONDS / 60)) min"

# Packs the routed design and the manifest that create-fpga-image reads.
pack() {
  local checkpoints="$CL_DIR/build/checkpoints" tool id0 id1
  local dcp="$checkpoints/cl_slop.$TAG.post_route.VIOLATED.dcp"
  if [ -f "$dcp" ]; then
    [ "$MMCM" = 0 ] || { echo "refusing to package a timing violation for --mmcm-$MMCM" >&2; return 1; }
    echo "WARNING: the design misses its timing, it may not work" >&2
  else
    dcp="$checkpoints/cl_slop.$TAG.post_route.dcp"
  fi
  [ -f "$dcp" ] || { echo "no routed design: $dcp" >&2; return 1; }
  if [ "$MMCM" != 0 ]; then
    # Re-open the exact routed Shell checkpoint. A clean file name alone
    # does not establish the core clock or hold and pulse width margins.
    local report="$checkpoints/$TAG.fixed_timing.rpt"
    if ! vivado -mode batch -source check_fixed_route.tcl -log "$TAG.check.log" \
            -tclargs "$dcp" "$MMCM" "$report" ||
        ! bash "$REPO/fpga/scripts/check_fixed_reports.sh" "$report"; then
      echo "refusing to package an unverified route for --mmcm-$MMCM" >&2
      return 1
    fi
  fi
  # "32'hF054_1D0F": the ID of the device, then that of the vendor
  id0=$(sed -n "s/^ *\`define *CL_SH_ID0 *32'h\([0-9A-F]*_[0-9A-F]*\).*/\1/p" "$CL_DIR/design/cl_id_defines.vh")
  id1=$(sed -n "s/^ *\`define *CL_SH_ID1 *32'h\([0-9A-F]*_[0-9A-F]*\).*/\1/p" "$CL_DIR/design/cl_id_defines.vh")
  tool=$(vivado -version | awk 'tolower($0) ~ /vivado/ && !v { v = $2 } END { print v }')
  [ "$tool" != v2023.2.2 ] || tool=v2023.2
  [ -n "$id0" ] && [ -n "$id1" ] && [ -n "$tool" ] || { echo "no PCIe IDs or no Vivado version" >&2; return 1; }
  rm -rf to_aws
  mkdir to_aws
  cp "$dcp" "to_aws/$TAG.SH_CL_routed.dcp"
  [ ! -f "$checkpoints/$TAG.debug_probes.ltx" ] || cp "$checkpoints/$TAG.debug_probes.ltx" to_aws/
  printf '%s\n\n' > "to_aws/$TAG.manifest.txt" \
    "pci_device_id=0x${id0%_*}" "pci_vendor_id=0x${id0#*_}" \
    "pci_subsystem_id=0x${id1%_*}" "pci_subsystem_vendor_id=0x${id1#*_}" \
    manifest_format_version=2 \
    "dcp_hash=$(sha256sum "$dcp" | cut -d' ' -f1)" \
    "shell_version=$(sed -n "s/^$SHELL_MODE=//p" "$HDK_SHELL_DIR/shell_version.txt")" \
    "hdk_version=$(sed -n 's/^RELEASE_VERSION=//p' "$AWS_FPGA_REPO_DIR/release_version.txt")" \
    "tool_version=$tool" "date=$TAG" \
    "clock_recipe_a=${RECIPES[0]}" "clock_recipe_b=${RECIPES[1]}" \
    "clock_recipe_c=${RECIPES[2]}" "clock_recipe_hbm=${RECIPES[3]}" \
    "dcp_file_name=$TAG.SH_CL_routed.dcp"
  tar -cf "$checkpoints/$TAG.Developer_CL.tar" ./to_aws
  rm -rf to_aws
  echo "build_cl_slop: $checkpoints/$TAG.Developer_CL.tar"
}
# Legacy builds can still recover a design written before Vivado failed.
if [ "$MMCM" != 0 ] && [ "$status" -ne 0 ]; then exit "$status"; fi
[ "$FLOW" != BuildAll ] || pack
exit "$status"
