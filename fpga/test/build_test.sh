#!/usr/bin/env bash
# Runs the scripts that build and time the F2 image, on a copy of rtl/ and fpga/
# and with a stand-in for Vivado (fpga/test/vivado), so it costs nothing. For
# both cores, with and without the vector unit and MMU: does Vivado get the right
# arguments, files and defines, does Verilator take exactly these, is the
# right hardware in the design, and does the archive for AWS come out? The same
# for the defines of the simulation in XSIM.
#   fpga/test/build_test.sh [aws-fpga checkout | --launcher-only]
# Without a checkout of the HDK (v2.3.5) a few lines stand in for its scripts. With
# one Verilator reads cl_slop.sv, too. It has to know MODMISSING for that: 5.044 does,
# 5.020 of Ubuntu 24.04 does not.
# Leaves build/fpga-image/<name>/cl_slop.f: what Vivado gets, for Verilator, and
# parameters.f: what cl_slop.sv gives to slop_fpga_ocl.
set -euo pipefail
command -v tclsh > /dev/null || { echo "build_test: tclsh is missing, the stand-in for Vivado needs it (Ubuntu: apt-get install tcl)" >&2; exit 1; }
unset MAKEFLAGS MFLAGS MAKELEVEL  # ooo_clock.tcl calls make, and not as a part of the caller's
root=$(cd "$(dirname "$0")/../.." && pwd)
hdk=
if [ -n "${1:-}" ] && [ "$1" != --launcher-only ]; then hdk=$(cd "$1" && pwd); fi
out=$root/build/fpga-image
rm -rf "$out"
mkdir -p "$out/copy" "$out/aws-fpga"
cp -R "$root/rtl" "$root/fpga" "$out/copy/"
mkdir "$out/copy/sw" && cp -R "$root/sw/fpga-tests" "$out/copy/sw/"
copy=$(cd "$out/copy" && pwd -P)
rm -rf "$copy"/fpga/cl_slop/build/{checkpoints,reports,src_post_encryption} "$copy"/fpga/cl_slop/build/scripts/build_*.tcl

fail() { echo "build_test: $*" >&2; exit 1; }
same() { [ "$2" = "$3" ] || fail "$1"$'\n'"  expected: $3"$'\n'"  got:      $2"; }  # what, got, expected

# The HDK, or as much of it as build_cl_slop.sh and synth_cl_slop.tcl need.
if [ -n "$hdk" ]; then
  ln -s "$hdk/hdk" "$hdk/release_version.txt" "$out/aws-fpga/"
else
  shell=$out/aws-fpga/hdk/common/shell_stable
  mkdir -p "$shell/build/scripts" "$shell/design/interfaces"
  echo RELEASE_VERSION=2.3.5 > "$out/aws-fpga/release_version.txt"
  echo small_shell=0x10212415 > "$shell/shell_version.txt"
  touch "$shell/design/interfaces/cl_ports.inc"
  cat > "$shell/build/scripts/build_all.tcl" <<'TCL'
set fh [open $::env(STANDIN_OUT)/environment w]
puts $fh "cwd=[pwd]"
foreach v {CL CL_DIR SHELL_MODE BUILD_FLOW ENCRYPT BUILD_TAG SLOP_CL_DEFINES} { puts $fh "$v=$::env($v)" }
close $fh
foreach v {CL SHELL_MODE BUILD_FLOW CL_DIR ENCRYPT HDK_SHELL_DIR HDK_SHELL_DESIGN_DIR
           HDK_IP_SRC_DIR HDK_BD_SRC_DIR HDK_BD_GEN_DIR} { set $v $::env($v) }
lassign $argv PLACE_DIRECT PHY_OPT_DIRECT ROUTE_DIRECT clock_recipe_a clock_recipe_b clock_recipe_c clock_recipe_hbm
set TAG $::env(BUILD_TAG)
set DEVICE_TYPE xcvu47p-fsvh2892-2-e
set design_dir $CL_DIR/design
foreach {v d} {scripts_dir scripts constraints_dir constraints reports_dir reports
               checkpoints_dir checkpoints src_post_enc_dir src_post_encryption} {
  set $v $CL_DIR/build/$d
  file mkdir $CL_DIR/build/$d
}
proc print {message} { puts $message }
source encrypt.tcl
if {$BUILD_FLOW ne "ImplCL"} { source $scripts_dir/synth_$CL.tcl }
if {$BUILD_FLOW ne "SynthCL"} { source $scripts_dir/build_level_1_cl.tcl }
TCL
  cat > "$shell/build/scripts/build_level_1_cl.tcl" <<'TCL'
# In ImplCL the real HDK gets these cells from a synthesis checkpoint.
if {$BUILD_FLOW eq "ImplCL"} { read_verilog -sv $design_dir/cl_slop.sv }
read_xdc $constraints_dir/${SHELL_MODE}_cl_pnr_user.xdc
write_checkpoint -force $checkpoints_dir/$CL.$TAG.post_route.dcp
TCL
  touch "$shell"/build/scripts/synth_cl_{header,footer}.tcl
fi
cat > "$out/aws-fpga/hdk_setup.sh" <<'SH'
export HDK_COMMON_DIR=$AWS_FPGA_REPO_DIR/hdk/common VIVADO_TOOL_VERSION=2025.2
export HDK_SHELL_DIR=$HDK_COMMON_DIR/shell_stable
export HDK_SHELL_DESIGN_DIR=$HDK_SHELL_DIR/design ip=$HDK_COMMON_DIR/ip/cl_ip
export HDK_IP_SRC_DIR=$ip/cl_ip.srcs/sources_1/ip HDK_BD_SRC_DIR=$ip/cl_ip.srcs/sources_1/bd
export HDK_BD_GEN_DIR=$ip/cl_ip.gen/sources_1/bd
SH
export AWS_FPGA_REPO_DIR=$out/aws-fpga PATH=$root/fpga/test:$PATH

words() { tr ' ' '\n' | sed '/^$/d' | LC_ALL=C sort | tr '\n' ' '; }
defines() { sed -n 's/^+define+//p' "$1" | words; }
core_in() { verilator -E -f "$1" | sed -nE 's/^ *(slop_(ooo_)?core) #\(.*/\1/p'; }
files() { sed -n 's|.*/\(rtl/.*\.sv\)$|\1|p' "$1" | LC_ALL=C sort; }
image="SLOP_CORE_CLK_KHZ=100000 SLOP_FPGA_TIMING SLOP_HBM_RECIPE=0 SLOP_VRF_OREG SYNTHESIS XSDB_SLV_DIS"
tag=2026_01_31-120000

# HDK v2.3.5 launcher contract (#257). Exercise both non-default recipes
# and the optional probe file. Only the legacy recipe flow can pack a
# checkpoint that missed timing. Fixed clocks must reject it below.
launcher() {
  local flow=$1 dir=$out/$1${STANDIN_VIOLATED:+-violated} checkpoints=$copy/fpga/cl_slop/build/checkpoints
  local dcp=$checkpoints/cl_slop.$tag.post_route${STANDIN_VIOLATED:+.VIOLATED}.dcp
  local archive=$checkpoints/$tag.Developer_CL.tar probe=$tag.debug_probes.ltx hash
  mkdir -p "$dir" "$checkpoints"
  if [ -n "${STANDIN_VIOLATED:-}" ]; then echo probes > "$checkpoints/$probe"; fi
  STANDIN_OUT=$dir STANDIN_ROOT=$copy COPYFILE_DISABLE=1 \
    "$copy/fpga/scripts/build_cl_slop.sh" --flow "$flow" --recipe-b B4 --recipe-hbm H1 --no-vector --tag "$tag" \
    > "$dir/build.log" 2>&1 || { tail -20 "$dir/build.log" >&2; fail "launcher $flow"; }
  same "Vivado arguments in $flow" "$(cat "$dir/arguments")" \
    "-mode batch -source build_all.tcl -log $tag.vivado.log -tclargs SSI_SpreadLogic_high AggressiveExplore AggressiveExplore A1 B4 C0 H1"
  same "Vivado environment in $flow" "$(cat "$dir/environment")" "cwd=$copy/fpga/cl_slop/build/scripts
CL=cl_slop
CL_DIR=$copy/fpga/cl_slop
SHELL_MODE=small_shell
BUILD_FLOW=$flow
ENCRYPT=0
BUILD_TAG=$tag
SLOP_CL_DEFINES=SLOP_FPGA_TIMING SLOP_VRF_OREG SLOP_VECTOR=0"
  case "$flow" in
    SynthCL)
      [ -s "$dir/cl_slop.f" ] && [ ! -e "$dcp" ] || fail "expected synthesis only"
      grep -Fxq 'dcache_kib=32' "$checkpoints/$tag.slop_source.txt" || fail "wrong default L1 data cache size"
      grep -Fxq 'l2_kib=0' "$checkpoints/$tag.slop_source.txt" || fail "wrong default cache size" ;;
    ImplCL)
      [ ! -e "$dir/cl_slop.f" ] && [ -s "$dcp" ] || fail "expected implementation only"
      grep -Fxq 'dcache_kib=from-checkpoint' "$checkpoints/$tag.slop_source.txt" || fail "L1 size must come from checkpoint"
      grep -Fxq 'l2_kib=from-checkpoint' "$checkpoints/$tag.slop_source.txt" || fail "cache size must come from checkpoint" ;;
    BuildAll)
      [ -s "$dir/cl_slop.f" ] && [ -s "$dcp" ] || fail "expected synthesis and implementation"
      printf '%s\n' ./to_aws/ "./to_aws/$tag.SH_CL_routed.dcp" "./to_aws/$tag.manifest.txt" > "$dir/members"
      if [ -n "${STANDIN_VIOLATED:-}" ]; then
        grep -q 'misses its timing' "$dir/build.log" || fail "no timing warning"
        echo "./to_aws/$probe" >> "$dir/members"
        tar -xOf "$archive" "./to_aws/$probe" | cmp - "$checkpoints/$probe"
      fi
      same "archive members" "$(tar -tf "$archive" | LC_ALL=C sort)" "$(LC_ALL=C sort "$dir/members")"
      tar -xOf "$archive" "./to_aws/$tag.SH_CL_routed.dcp" | cmp - "$dcp"
      hash=$(sha256sum "$dcp")
      printf '%s\n\n' pci_device_id=0xF054 pci_vendor_id=0x1D0F pci_subsystem_id=0x5160 \
        pci_subsystem_vendor_id=0x1D0F manifest_format_version=2 "dcp_hash=${hash%% *}" \
        shell_version=0x10212415 hdk_version=2.3.5 tool_version=v2025.2 "date=$tag" \
        clock_recipe_a=A1 clock_recipe_b=B4 clock_recipe_c=C0 clock_recipe_hbm=H1 \
        "dcp_file_name=$tag.SH_CL_routed.dcp" > "$dir/manifest"
      tar -xOf "$archive" "./to_aws/$tag.manifest.txt" | diff -u "$dir/manifest" -
      ;;
  esac
  [ "$flow" = BuildAll ] || [ ! -e "$archive" ] || fail "$flow should not package an image"
  rm -r "$checkpoints"
}
if [ -z "$hdk" ]; then
  launcher SynthCL
  launcher ImplCL
  launcher BuildAll
  STANDIN_VIOLATED=1 launcher BuildAll
  echo "build_test: HDK launcher arguments, environment and archives passed"
  if [ "${1:-}" = --launcher-only ]; then exit 0; fi
fi

# slop_fpga_ocl alone gets the parameters that it has in cl_slop.sv. The clock comes from $image.
cl=$root/fpga/cl_slop/design/cl_slop.sv
same "parameters in cl_slop.sv; parameters.f needs the same" \
  "$(sed -nE 's!^ *((parameter EN_HBM|localparam .* RAM_SIZE|\.(RAM_SIZE|HBM_PRESENT|CORE_CLK_KHZ)) [^/]*[^/ ]).*!\1!p' "$cl" | tr -s " ")" \
  "parameter EN_HBM = 1
localparam logic [63:0] RAM_SIZE = EN_HBM ? 64'h0000_0014_0000_0000
.RAM_SIZE (RAM_SIZE),
.CORE_CLK_KHZ (32'(\`SLOP_CORE_CLK_KHZ)),
.HBM_PRESENT (EN_HBM != 0),"
echo "-GRAM_SIZE=64'h1400000000 -GHBM_PRESENT=1'b1 -GCORE_CLK_KHZ=32'd100000" > "$out/parameters.f"

# Check the elaborated design. Source files alone cannot tell which units are present.
json=--json-only; verilator --help | grep -q -e --json-only || json=--xml-only
check_modules() {  # top, Verilator file list, log, core, vector, mmu, optional L2 size in KiB
  local dir=$3.design module want got l2arg=''
  if [ "${7:-0}" != 0 ]; then l2arg="-GL2_KIB=$7"; fi
  verilator $json --Mdir "$dir" -Wno-fatal -Wno-lint -Wno-DECLFILENAME --top-module "$1" ${l2arg:+"$l2arg"} -f "$2" > "$3" 2>&1 ||
    { tail -20 "$3" >&2; fail "Verilator cannot read $2"; }
  for module in "$4" slop_mmu slop_tlb2 slop_l2cache slop_ooo_vec slop_vec slop_vls slop_vregfile; do
    case "$module" in
      "$4") want=1 ;;
      slop_mmu|slop_tlb2) want=$6 ;;
      slop_l2cache) if [ -n "$l2arg" ]; then want=1; else want=0; fi ;;
      *) # The reference core always has the vector modules but can leave them idle.
        [ "$4" = slop_core ] && continue
        want=$5 ;;
    esac
    if grep -qrE "origName[^a-z]*$module\"" "$dir"; then got=1; else got=0; fi
    same "$module in $2" "$got" "$want"
  done
  rm -r "$dir"
}
default=$(sed -n 's/^ *localparam int unsigned VECTOR = \([01]\);.*/\1/p' "$root/rtl/core/slop_pkg.sv")

build() {  # name, module of the core, extra defines, 1 with vectors or 0, options of the script
  local core=$1 module=$2 define=$3 vector=$4 dir=$out/$1 list=$out/$1/cl_slop.f checkpoints=$copy/fpga/cl_slop/build/checkpoints
  local recipe=B5 want="$image" opts=(--recipe-b B5) params=$out/parameters.f mmcm='' khz hz
  shift 4
  local place=SSI_SpreadLogic_high
  local l2=0 dcache=32
  if [[ " $define " == *' SLOP_DCACHE_128 '* ]]; then dcache=128; fi
  if [[ " $define " =~ [[:space:]]SLOP_L2_KIB=([0-9]+)[[:space:]] ]]; then l2=${BASH_REMATCH[1]}; fi
  if [[ " $* " == *' --timing-placement '* ]]; then place=ExtraTimingOpt; fi
  mkdir -p "$dir"
  case " $define " in
    *" SLOP_MMCM_250 "*) mmcm=250; khz=250000; hz=250000000 ;;
    *" SLOP_MMCM_254 "*) mmcm=254; khz=254605; hz=254605263 ;;
    *" SLOP_MMCM_266 "*) mmcm=266; khz=266667; hz=266666667 ;;
    *" SLOP_MMCM_300 "*) mmcm=300; khz=300000; hz=300000000 ;;
    *" SLOP_MMCM_322 "*) mmcm=322; khz=322266; hz=322265625 ;;
  esac
  if [ -n "$mmcm" ]; then
    recipe=B1
    opts=("--mmcm-$mmcm")
    want=${image/100000/$khz}
    params=$dir/parameters.f
    sed "s/100000/$khz -GCORE_CLK_HZ=32'd$hz/" "$out/parameters.f" > "$params"
  fi
  if [ "$l2" != 0 ]; then
    if [ "$params" != "$dir/parameters.f" ]; then cp "$params" "$dir/parameters.f"; params=$dir/parameters.f; fi
    echo "-GL2_KIB=$l2" >> "$params"
  fi
  STANDIN_OUT=$dir STANDIN_ROOT=$copy \
    "$copy/fpga/scripts/build_cl_slop.sh" "${opts[@]}" --tag $tag "$@" > "$dir/build.log" 2>&1 ||
    { tail -20 "$dir/build.log" >&2; fail "the build $core failed"; }
  same "arguments of Vivado" "$(cat "$dir/arguments")" \
    "-mode batch -source build_all.tcl -log $tag.vivado.log -tclargs $place AggressiveExplore AggressiveExplore A1 $recipe C0 H0"
  grep -Fxq "place=$place" "$checkpoints/$tag.slop_source.txt" || fail "missing placement directive for $core"
  grep -Fxq "dcache_kib=$dcache" "$checkpoints/$tag.slop_source.txt" || fail "wrong data cache size recorded for $core"
  grep -Fxq "l2_kib=$l2" "$checkpoints/$tag.slop_source.txt" || fail "wrong L2 size recorded for $core"
  same "defines, $core" "$(defines "$list")" "$(words <<< "$want $define")"
  if [ -n "$mmcm" ]; then
    # Preprocess the real wrapper with the synthesis defines even without
    # the HDK. Check both the clock generator and the exact RTC timebase.
    touch "$dir/cl_ports.vh"
    grep '^+define+' "$list" > "$dir/defines.f"
    verilator -E -I"$root/fpga/cl_slop/design" -I"$dir" -f "$dir/defines.f" "$cl" |
      tr -d '[:blank:]' > "$dir/cl.sv"
    grep -Fq ".CORE_HZ(32'd$hz))CORE_MMCM(" "$dir/cl.sv" || fail "wrong MMCM clock in $core"
    grep -Fq ".CORE_CLK_HZ(32'd$hz)," "$dir/cl.sv" || fail "wrong RTC clock in $core"
    if [ "$l2" != 0 ]; then
      grep -Fq ".L2_KIB($l2)," "$dir/cl.sv" || fail "wrong L2 size in $core"
    elif grep -Fq '.L2_KIB(' "$dir/cl.sv"; then
      fail "unexpected L2 override in $core"
    fi
  fi
  tar -xOf "$checkpoints/$tag.Developer_CL.tar" "./to_aws/$tag.manifest.txt" | grep -q "^clock_recipe_b=$recipe$" ||
    fail "the archive has no manifest with the clock recipe"
  local mmu=1
  [[ " $define " != *" SLOP_MMU=0 "* ]] || mmu=0
  grep -qx "mmu=$mmu" "$checkpoints/$tag.slop_source.txt" || fail "expected mmu=$mmu in the build record"
  grep -q " vector=$vector defines=SLOP_FPGA_TIMING,SLOP_VRF_OREG${define:+,${define// /,}} " "$checkpoints/$tag.slop_source.txt" ||
    fail "expected vector=$vector and matching defines in the build record"
  rm -r "$checkpoints"
  sed "s|$copy/|$root/|" "$list" > "$list.new" && mv "$list.new" "$list"
  # The right core inside, and no complaint with the parameters of cl_slop.sv.
  same "the core in slop_cpu" "$(core_in "$list")" "$module"
  check_modules slop_fpga_ocl "$list" "$dir/design.log" "$module" "$vector" "$mmu" "$l2"
  verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL --top-module slop_fpga_ocl \
    -f "$params" -f "$list" > "$dir/lint.log"
  # With the HDK also cl_slop.sv around it. Its Xilinx IP counts as empty.
  [ -z "$cl_lint" ] || verilator --lint-only -Wno-MODMISSING -Wno-DECLFILENAME --top-module cl_slop \
    "-I$root/fpga/cl_slop/design" "-I$hdk/hdk/common/shell_stable/design/interfaces" \
    "$hdk/hdk/common/lib/interfaces.sv" -f "$list" "$root"/fpga/cl_slop/design/{slop_mmcm,cl_slop_hbm,cl_slop}.sv >> "$dir/lint.log"
  echo "build_test: F2 image, $core: vector=$vector, $(files "$list" | wc -l | tr -d ' ') files, $(defines "$list")"
}
cl_lint=$hdk
echo "module empty; endmodule" > "$out/empty.sv"
if [ -n "$hdk" ] && ! verilator --lint-only -Wno-MODMISSING "$out/empty.sv" > /dev/null 2>&1; then
  cl_lint=
  echo "build_test: cl_slop.sv is NOT checked, $(verilator --version | cut -d" " -f1,2) does not know MODMISSING"
fi
build out-of-order slop_ooo_core "" "$default"
build vector slop_ooo_core SLOP_VECTOR=1 1 --vector
build no-vector slop_ooo_core SLOP_VECTOR=0 0 --no-vector
build reference slop_core SLOP_INORDER "$default" --reference-core
build mmcm-vector slop_ooo_core "SLOP_MMCM_322 SLOP_VECTOR=1" 1 --vector
build mmcm-scalar slop_ooo_core "SLOP_MMCM_322 SLOP_VECTOR=0" 0 --no-vector
build mmcm-300-scalar slop_ooo_core "SLOP_MMCM_300 SLOP_VECTOR=0" 0 --no-vector
build mmcm-266-scalar slop_ooo_core "SLOP_MMCM_266 SLOP_VECTOR=0" 0 --no-vector
build mmcm-254-vector slop_ooo_core "SLOP_MMCM_254 SLOP_VECTOR=1" 1 --vector
build mmcm-254-scalar slop_ooo_core "SLOP_MMCM_254 SLOP_VECTOR=0" 0 --no-vector
build mmcm-250-vector slop_ooo_core "SLOP_MMCM_250 SLOP_VECTOR=1" 1 --vector
build mmcm-250-scalar slop_ooo_core "SLOP_MMCM_250 SLOP_VECTOR=0" 0 --no-vector
build mmcm-250-zero slop_ooo_core "SLOP_MMCM_250 SLOP_VECTOR=0" 0 --no-vector --dcache-kib 32 --l2-kib 0
diff "$out/mmcm-250-scalar/cl_slop.f" "$out/mmcm-250-zero/cl_slop.f" || fail "explicit zero changed the default image"
for kib in 1024 4096; do
  build "mmcm-250-l2-$kib" slop_ooo_core "SLOP_MMCM_250 SLOP_VECTOR=0 SLOP_MMU=1 SLOP_L2_KIB=$kib" 0 \
    --no-vector --mmu --l2-kib "$kib"
done
build mmcm-250-dcache-128 slop_ooo_core "SLOP_MMCM_250 SLOP_VECTOR=0 SLOP_MMU=1 SLOP_DCACHE_128 SLOP_L2_KIB=4096" 0 \
  --no-vector --mmu --dcache-kib 128 --l2-kib 4096
STANDIN_DESIGN_STATE='Physopt postRoute' \
  build mmcm-250-timing slop_ooo_core "SLOP_MMCM_250 SLOP_VECTOR=0 SLOP_MMU=1" 0 --no-vector --mmu --timing-placement

reject_clock() { # expected error, build options
  local expected=$1 dir=$out/bad-clock checkpoints=$copy/fpga/cl_slop/build/checkpoints
  shift
  mkdir -p "$dir"
  if STANDIN_OUT=$dir STANDIN_ROOT=$copy "$copy/fpga/scripts/build_cl_slop.sh" --tag "$tag" "$@" > "$dir/log" 2>&1; then
    fail "accepted $* ($expected)"
  fi
  grep -qF "$expected" "$dir/log" || { tail -20 "$dir/log" >&2; fail "expected $expected"; }
  [ ! -e "$checkpoints/$tag.Developer_CL.tar" ] || fail "packaged failed build"
  rm -rf "$checkpoints"
}
for def in SLOP_MMCM_250 SLOP_MMCM_250=0 SLOP_MMCM_254 SLOP_MMCM_254=0 SLOP_MMCM_266 SLOP_MMCM_266=0 SLOP_MMCM_300 SLOP_MMCM_300=0 SLOP_MMCM_322 SLOP_MMCM_322=0 \
           SLOP_LOCAL_MMCM_HZ=1 SLOP_CORE_CLK_KHZ=100000 SLOP_CORE_CLK_HZ=322266000; do
  reject_clock "select the core clock" --define "$def"
done
profiles=(--mmcm-250 --mmcm-254 --mmcm-266 --mmcm-300 --mmcm-322)
reject_clock "requires a flow that runs placement" --timing-placement --flow SynthCL
STANDIN_VIOLATED=1 reject_clock "refusing to package" --mmcm-250 --timing-placement
STANDIN_DESIGN_STATE='Physopt postRoute' STANDIN_BAD_TIMING=mixed_state \
  reject_clock "mixed design states" --mmcm-250
STANDIN_DESIGN_STATE='Physopt postPlace' reject_clock "unexpected design state" --mmcm-250
STANDIN_DESIGN_STATE=$'Routed\n| Design State      : Routed' reject_clock "unexpected design state" --mmcm-250
for profile in "${profiles[@]}"; do
  for other in "${profiles[@]}"; do
    reject_clock "mutually exclusive" "$profile" "$other"
  done
  reject_clock "mutually exclusive" "$profile" --recipe-b B1
  reject_clock "mutually exclusive" --recipe-b B5 "$profile"
  reject_clock "needs fresh synthesis" "$profile" --flow ImplCL
  mkdir -p "$copy/fpga/cl_slop/build/checkpoints"
  touch "$copy/fpga/cl_slop/build/checkpoints/cl_slop.$tag.post_route.dcp"
  reject_clock "needs a new build tag" "$profile"
  STANDIN_NO_CLOCK=1 reject_clock "expected one derived core clock" "$profile"
  STANDIN_TWO_CLOCKS=1 reject_clock "expected one derived core clock" "$profile"
  STANDIN_PERIOD=3.500 reject_clock "unexpected core period" "$profile"
  STANDIN_NO_ROUTE=1 reject_clock "no routed design" "$profile"
  STANDIN_VIOLATED=1 reject_clock "refusing to package" "$profile"
  STANDIN_ROUTE_ERROR=1 reject_clock "error after checkpoint" "$profile"
  for bad in missing truncated setup hold pulse no_paths failing unmet \
             no_clock unconstrained missing_clock missing_endpoints \
             missing_pcie missing_cl missing_soc extra_cl extra_soc \
             missing_skew skew duplicate_skew \
             unrouted route_errors missing_max missing_min negative_max negative_min; do
    STANDIN_BAD_TIMING=$bad reject_clock "refusing to package" "$profile"
  done
  # The synthesis clock still matches here. The reopened design must too.
  STANDIN_ROUTED_PERIOD=3.500 reject_clock "unexpected core period" "$profile"
done
STANDIN_PERIOD=3.928 reject_clock "unexpected core period" --mmcm-250
STANDIN_PERIOD=4.000 reject_clock "unexpected core period" --mmcm-254
STANDIN_PERIOD=3.103 reject_clock "unexpected core period" --mmcm-254
STANDIN_PERIOD=3.928 reject_clock "unexpected core period" --mmcm-322
if "$copy/fpga/scripts/build_cl_slop.sh" --define SLOP_VECTOR=0 > /dev/null 2>&1; then
  fail "--define SLOP_VECTOR must be refused: the record would say something else"
fi
build mmu slop_ooo_core SLOP_MMU=1 "$default" --mmu
build bare slop_ooo_core "SLOP_VECTOR=1 SLOP_MMU=0" 1 --no-mmu --vector
build reference-bare slop_core "SLOP_INORDER SLOP_MMU=0" "$default" --reference-core --no-mmu
diff "$out/out-of-order/cl_slop.f" <(grep -v '^+define+SLOP_MMU=1$' "$out/mmu/cl_slop.f") ||
  fail "the default F2 image differs from --mmu"
reject_config() {  # script, expected diagnostic, options
  local script=$1 expected=$2 status=0
  shift 2
  "$copy/fpga/scripts/$script.sh" "$@" > "$out/bad-config.log" 2>&1 || status=$?
  if [ "$status" != 2 ] || ! grep -qF -- "$expected" "$out/bad-config.log"; then
    cat "$out/bad-config.log" >&2
    fail "$script must reject $* with '$expected'"
  fi
}
for script in build_cl_slop sim_cl_slop; do
  reject_config "$script" "expects 32 or 128" --dcache-kib
  reject_config "$script" "expects 32 or 128" --dcache-kib 64
  reject_config "$script" "only once" --dcache-kib 32 --dcache-kib 128
  reject_config "$script" "requires the out-of-order core" --dcache-kib 128 --reference-core
  reject_config "$script" "requires the out-of-order core" --reference-core --dcache-kib 128
  reject_config "$script" "only once" --mmu --no-mmu
  reject_config "$script" "only once" --no-mmu --mmu
  reject_config "$script" "unknown option" --mmu=2
done
for def in SLOP_MMU SLOP_MMU=1 SLOP_MMU=0 SLOP_MMU=2; do
  reject_config build_cl_slop "use --mmu or --no-mmu" --define "$def"
done
reject_config build_cl_slop "at synthesis" --no-mmu --flow ImplCL
reject_config build_cl_slop "at synthesis" --dcache-kib 32 --flow ImplCL
reject_config build_cl_slop "at synthesis" --flow ImplCL --dcache-kib 128
reject_config build_cl_slop "use --dcache-kib" --define SLOP_DCACHE_128
reject_config build_cl_slop "use --dcache-kib" --define SLOP_DCACHE_128=0
reject_config build_cl_slop "requires the out-of-order core" --dcache-kib 128 --define SLOP_INORDER=0
reject_config build_cl_slop "expects 0, 1024 or 4096" --l2-kib
for kib in -1 1 2048 4097 0x1000; do
  reject_config build_cl_slop "expects 0, 1024 or 4096" --l2-kib "$kib"
done
reject_config build_cl_slop "only once" --l2-kib 0 --l2-kib 4096
reject_config build_cl_slop "use --l2-kib" --define SLOP_L2_KIB
reject_config build_cl_slop "use --l2-kib" --define SLOP_L2_KIB=4096
reject_config build_cl_slop "at synthesis" --l2-kib 4096 --flow ImplCL
reject_config build_cl_slop "at synthesis" --flow ImplCL --l2-kib 0

# The simulation of the CL in XSIM has the same files and settings.
xsim=$root/fpga/cl_slop/verif/scripts/top.xsim.f
diff <(files "$xsim") <(files "$out/out-of-order/cl_slop.f") || fail "top.xsim.f has other files than the image"
same "settings in top.xsim.f" "$(sed -n 's/^-define \(SLOP_[A-Z_]*\)$/\1/p' "$xsim" | words)" \
  "SLOP_FPGA_TIMING SLOP_HBM_BFM SLOP_VRF_OREG "
# Its options choose the core. A makefile that prints the defines stands in for the HDK's.
standin=$out/xsim-hdk
mkdir -p "$standin/verif/tb/scripts"
echo "export HDK_COMMON_DIR=$standin" > "$standin/hdk_setup.sh"
echo "include Makefile.tests" > "$standin/verif/tb/scripts/Makefile.header.inc"
cat > "$standin/verif/tb/scripts/Makefile.common.inc" <<'MAKE'
all:
	@echo '$(DEFAULT_DEFINES)'
	@d="$(CL_DIR)/verif/sim/xsim/$(TEST)_sv_fast"; mkdir -p "$$d"; log="$$d/$(TEST).log"; \
	case "$(TEST):$(XSIM_FAULT)" in \
	  test_slop_regs:missing) exit 0 ;; \
	  test_slop_regs:incomplete) echo 'simulation started' > "$$log" ;; \
	  test_slop_regs:failed) echo 'TEST FAILED' > "$$log" ;; \
	  test_slop_regs:mixed) printf 'TEST FAILED\nTEST PASSED\n' > "$$log" ;; \
	  test_slop_regs:make) echo 'TEST PASSED' > "$$log"; exit 1 ;; \
	  *) echo 'TEST PASSED' > "$$log" ;; \
	esac
MAKE
xsim_defines() {  # expected defines, options
  local expected=$1; shift
  AWS_FPGA_REPO_DIR=$standin "$copy/fpga/scripts/sim_cl_slop.sh" "$@" "$copy/sw/fpga-tests" test_slop_regs > /dev/null
  same "defines of sim_cl_slop.sh $*" "$(words < "$copy/fpga/cl_slop/verif/test_slop_regs.make.log")" "$(words <<< "$expected")"
}
xsim_defines ""
xsim_defines "+define+SLOP_INORDER" --reference-core
xsim_defines "+define+SLOP_VECTOR=1" --vector
xsim_defines "+define+SLOP_INORDER +define+SLOP_VECTOR=0" --reference-core --no-vector
xsim_defines "+define+SLOP_MMU=1" --mmu
xsim_defines "+define+SLOP_MMU=0 +define+SLOP_VECTOR=1" --no-mmu --vector
xsim_defines "+define+SLOP_INORDER +define+SLOP_MMU=0" --reference-core --no-mmu
xsim_defines "" --dcache-kib 32
xsim_defines "+define+SLOP_MMU=1 +define+SLOP_VECTOR=0 +define+SLOP_DCACHE_128" --mmu --no-vector --dcache-kib 128

# A stale success from the 32 KiB build must not pass the 128 KiB run.
# The second test must still run, and its success must not mask the first failure.
for fault in missing incomplete failed mixed make; do
  old=$copy/fpga/cl_slop/verif/sim/xsim/test_slop_regs_sv_fast/test_slop_regs.log
  echo 'TEST PASSED (previous build)' > "$old"
  if AWS_FPGA_REPO_DIR=$standin XSIM_FAULT=$fault "$copy/fpga/scripts/sim_cl_slop.sh" \
      --dcache-kib 128 "$copy/sw/fpga-tests" test_slop_regs test_slop_cpu > "$out/xsim-$fault.log"; then
    fail "XSIM accepted $fault"
  fi
  grep -q '^test_slop_cpu: TEST PASSED' "$out/xsim-$fault.log" || fail "XSIM stopped after $fault"
  if grep -q '^test_slop_regs: .*TEST PASSED' "$out/xsim-$fault.log"; then fail "false XSIM pass on $fault"; fi
done

# The scripts that only measure the clock. They run in the repository.
cd "$root"
bash fpga/test/mmcm/test.sh
tclsh fpga/test/timing_test.tcl "$out/one-failing-path"
bash fpga/test/vector_reports_test.sh
clock() {  # name, script, its arguments
  mkdir -p "$out/$1"
  STANDIN_OUT=$out/$1 STANDIN_ROOT=$root \
    vivado -mode batch -source "$2" -tclargs "$out/$1" "${@:3}" > "$out/$1/log" 2>&1 ||
    { tail -20 "$out/$1/log" >&2; fail "$2 failed"; }
}
for strategy in base iter closure; do
  F0_STRATEGY=$strategy clock soc fpga/f0/f0_ooc.tcl 5.0
  same "defines of f0_ooc.tcl" "$(defines "$out/soc/slop_soc_top.f")" "SLOP_FPGA_TIMING SLOP_VRF_OREG SYNTHESIS "
done
for vector in 0 1; do
  # Check the local synthesis commands without running Yosys. The decoder
  # named decode_novec must stay scalar even in a vector build.
  levels=$(make -s -n -C sim MAKE=true VECTOR="$vector" LIST=10 \
    ooo-levels_cpu ooo-levels_core ooo-levels_decode ooo-levels_decode_novec ooo-levels_fpu |
    awk '$1 ~ /\/ooo_levels$/ { for (i=3; i<=NF; i++) if ($i ~ /^(-DSLOP_VECTOR|STREAM)=/) print $2, $i }')
  same "local clock checks with VECTOR=$vector" "$levels" "slop_cpu -DSLOP_VECTOR=$vector
slop_ooo_head -DSLOP_VECTOR=$vector
slop_ooo_decode_top -DSLOP_VECTOR=$vector
slop_ooo_decode_top -DSLOP_VECTOR=0
slop_fpu STREAM=$vector"
  clock soc fpga/f0/f0_ooc.tcl 5.0 SLOP_VECTOR=$vector
  list=$out/soc/slop_soc_top.f
  same "defines of f0_ooc.tcl" "$(defines "$list")" "SLOP_FPGA_TIMING SLOP_VECTOR=$vector SLOP_VRF_OREG SYNTHESIS "
  check_modules slop_soc_top "$list" "$out/soc/design.log" slop_ooo_core "$vector" 1
done
clock bare-soc fpga/f0/f0_ooc.tcl 5.0 SLOP_MMU=0
check_modules slop_soc_top "$out/bare-soc/slop_soc_top.f" "$out/bare-soc/design.log" slop_ooo_core "$default" 0
for def in SLOP_MMU SLOP_MMU=2 "SLOP_MMU=0 SLOP_MMU=1"; do
  read -ra args <<< "$def"
  if STANDIN_OUT=$out STANDIN_ROOT=$root vivado -mode batch -source fpga/f0/f0_ooc.tcl \
      -tclargs "$out/bad-mmu" 5.0 "${args[@]}" > "$out/bad-config.log" 2>&1; then
    fail "F0 accepted $def"
  fi
  grep -qF "at most one of SLOP_MMU=0 and SLOP_MMU=1" "$out/bad-config.log" || fail "unexpected F0 error"
done
F0_STRATEGY=closure clock soc fpga/f0/f0_ooc.tcl 5.0 SLOP_INORDER    # with the region of this core
same "defines of f0_ooc.tcl" "$(defines "$out/soc/slop_soc_top.f")" "SLOP_FPGA_TIMING SLOP_INORDER SLOP_VRF_OREG SYNTHESIS "
same "the core in slop_cpu" "$(core_in "$out/soc/slop_soc_top.f")" slop_core
clock circuits fpga/scripts/ooo_clock.tcl
if grep failed "$out/circuits/table.txt"; then fail "ooo_clock.tcl cannot build a circuit"; fi
echo "build_test: the SoC alone, and $(($(wc -l < "$out/circuits/table.txt") - 1)) circuits alone"
