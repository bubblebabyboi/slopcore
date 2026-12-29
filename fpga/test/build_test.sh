#!/usr/bin/env bash
# Runs the scripts that build and time the F2 image, on a copy of rtl/ and fpga/
# and with a stand-in for Vivado (fpga/test/vivado), so it costs nothing. For
# both cores, and with and without the vector unit: does Vivado get the right
# arguments, files and defines, does Verilator take exactly these, is the
# vector unit in the design or not, and does the archive for AWS come out? The same
# for the defines of the simulation in XSIM.
#   fpga/test/build_test.sh [aws-fpga checkout]
# Without a checkout of the HDK (v2.3.5) a few lines stand in for its scripts. With
# one Verilator reads cl_slop.sv, too. It has to know MODMISSING for that: 5.044 does,
# 5.020 of Ubuntu 24.04 does not.
# Leaves build/fpga-image/<name>/cl_slop.f: what Vivado gets, for Verilator, and
# parameters.f: what cl_slop.sv gives to slop_fpga_ocl.
set -euo pipefail
command -v tclsh > /dev/null || { echo "build_test: tclsh is missing, the stand-in for Vivado needs it (Ubuntu: apt-get install tcl)" >&2; exit 1; }
unset MAKEFLAGS MFLAGS MAKELEVEL  # ooo_clock.tcl calls make, and not as a part of the caller's
root=$(cd "$(dirname "$0")/../.." && pwd)
hdk=${1:+$(cd "$1" && pwd)}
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

# The modules that only the vector unit has, those of them that are in the design.
# Verilator lists the design after it has left out what no parameter asks for.
# The reference core always has them, but without SLOP_VECTOR it never uses them.
unit="slop_ooo_vec slop_vec slop_vls slop_vregfile"
json=--json-only; verilator --help | grep -q -e --json-only || json=--xml-only
vector_modules() {  # top module, file with the list for Verilator, its log
  local dir=$3.design module
  verilator $json --Mdir "$dir" -Wno-fatal -Wno-lint -Wno-DECLFILENAME --top-module "$1" -f "$2" > "$3" 2>&1 ||
    { tail -20 "$3" >&2; fail "Verilator cannot read $2"; }
  for module in $unit; do
    ! grep -qrE "origName[^a-z]*$module\"" "$dir" || echo "$module"
  done | words
  rm -r "$dir"
}
default=$(sed -n 's/^ *localparam int unsigned VECTOR = \([01]\);.*/\1/p' "$root/rtl/core/slop_pkg.sv")

build() {  # name, module of the core, extra defines, 1 with vectors or 0, options of the script
  local core=$1 module=$2 define=$3 vector=$4 dir=$out/$1 list=$out/$1/cl_slop.f checkpoints=$copy/fpga/cl_slop/build/checkpoints
  local recipe=B5 want="$image" opts=(--recipe-b B5) params=$out/parameters.f
  shift 4
  if [[ "$define" == *SLOP_MMCM_322* ]]; then
    recipe=B1
    opts=(--mmcm-322)
    want=${image/100000/322266}
    params=$dir/parameters.f
  fi
  mkdir -p "$dir"
  if [ "$recipe" = B1 ]; then
    sed "s/100000/322266 -GCORE_CLK_HZ=32'd322265625/" "$out/parameters.f" > "$params"
  fi
  STANDIN_OUT=$dir STANDIN_ROOT=$copy \
    "$copy/fpga/scripts/build_cl_slop.sh" "${opts[@]}" --tag $tag "$@" > "$dir/build.log" 2>&1 ||
    { tail -20 "$dir/build.log" >&2; fail "the build $core failed"; }
  same "arguments of Vivado" "$(cat "$dir/arguments")" \
    "-mode batch -source build_all.tcl -log $tag.vivado.log -tclargs SSI_SpreadLogic_high AggressiveExplore AggressiveExplore A1 $recipe C0 H0"
  same "defines, $core" "$(defines "$list")" "$(words <<< "$want $define")"
  tar -xOf "$checkpoints/$tag.Developer_CL.tar" "./to_aws/$tag.manifest.txt" | grep -q "^clock_recipe_b=$recipe$" ||
    fail "the archive has no manifest with the clock recipe"
  grep -q " vector=$vector defines=SLOP_FPGA_TIMING,SLOP_VRF_OREG${define:+,${define// /,}} " "$checkpoints/$tag.slop_source.txt" ||
    fail "the record of the build has other defines, or not vector=$vector"
  rm -r "$checkpoints"
  sed "s|$copy/|$root/|" "$list" > "$list.new" && mv "$list.new" "$list"
  # The right core inside, and no complaint with the parameters of cl_slop.sv.
  same "the core in slop_cpu" "$(core_in "$list")" "$module"
  [ "$module" = slop_core ] ||
    same "modules of the vector unit, $core" "$(vector_modules slop_fpga_ocl "$list" "$dir/design.log")" \
      "$([ "$vector" = 0 ] || words <<< "$unit")"
  verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL --top-module slop_fpga_ocl \
    -f "$params" -f "$list" > "$dir/lint.log"
  # With the HDK also cl_slop.sv around it. Its Xilinx IP counts as empty.
  [ -z "$cl_lint" ] || verilator --lint-only -Wno-MODMISSING -Wno-DECLFILENAME --top-module cl_slop \
    "-I$root/fpga/cl_slop/design" "-I$hdk/hdk/common/shell_stable/design/interfaces" \
    "$hdk/hdk/common/lib/interfaces.sv" -f "$list" "$root"/fpga/cl_slop/design/{slop_mmcm_322,cl_slop_hbm,cl_slop}.sv >> "$dir/lint.log"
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
reject_clock "mutually exclusive" --mmcm-322 --recipe-b B1
reject_clock "mutually exclusive" --recipe-b B5 --mmcm-322
reject_clock "needs fresh synthesis" --mmcm-322 --flow ImplCL
for def in SLOP_MMCM_322 SLOP_MMCM_322=0 SLOP_CORE_CLK_KHZ=100000 SLOP_CORE_CLK_HZ=322266000; do
  reject_clock "select the core clock" --define "$def"
done
mkdir -p "$copy/fpga/cl_slop/build/checkpoints"
touch "$copy/fpga/cl_slop/build/checkpoints/cl_slop.$tag.post_route.dcp"
reject_clock "needs a new build tag" --mmcm-322
STANDIN_NO_CLOCK=1 reject_clock "expected one derived core clock" --mmcm-322
STANDIN_PERIOD=3.333 reject_clock "unexpected core period" --mmcm-322
STANDIN_VIOLATED=1 reject_clock "refusing to package" --mmcm-322
if "$copy/fpga/scripts/build_cl_slop.sh" --define SLOP_VECTOR=0 > /dev/null 2>&1; then
  fail "--define SLOP_VECTOR must be refused: the record would say something else"
fi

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
echo "all: ; @echo '\$(DEFAULT_DEFINES)'" > "$standin/verif/tb/scripts/Makefile.common.inc"
xsim_defines() {  # expected defines, options
  local expected=$1; shift
  AWS_FPGA_REPO_DIR=$standin "$copy/fpga/scripts/sim_cl_slop.sh" "$@" "$copy/sw/fpga-tests" test_slop_regs > /dev/null
  same "defines of sim_cl_slop.sh $*" "$(words < "$copy/fpga/cl_slop/verif/test_slop_regs.make.log")" "$(words <<< "$expected")"
}
xsim_defines ""
xsim_defines "+define+SLOP_INORDER" --reference-core
xsim_defines "+define+SLOP_VECTOR=1" --vector
xsim_defines "+define+SLOP_INORDER +define+SLOP_VECTOR=0" --reference-core --no-vector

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
  same "modules of the vector unit in the SoC alone" "$(vector_modules slop_soc_top "$list" "$out/soc/design.log")" \
    "$([ $vector = 0 ] || words <<< "$unit")"
done
F0_STRATEGY=closure clock soc fpga/f0/f0_ooc.tcl 5.0 SLOP_INORDER    # with the region of this core
same "defines of f0_ooc.tcl" "$(defines "$out/soc/slop_soc_top.f")" "SLOP_FPGA_TIMING SLOP_INORDER SLOP_VRF_OREG SYNTHESIS "
same "the core in slop_cpu" "$(core_in "$out/soc/slop_soc_top.f")" slop_core
clock circuits fpga/scripts/ooo_clock.tcl
if grep failed "$out/circuits/table.txt"; then fail "ooo_clock.tcl cannot build a circuit"; fi
echo "build_test: the SoC alone, and $(($(wc -l < "$out/circuits/table.txt") - 1)) circuits alone"
