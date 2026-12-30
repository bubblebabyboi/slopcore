# Synthesis script for the Slopcore CL (issue #54), sourced by the HDK's
# build_all.tcl (aws-fpga v2.3.5); run it through
# fpga/scripts/build_cl_slop.sh, which sets CL_DIR and links the HDK build
# scripts. Follows the HDK cl_mem_perf synth script.
#
# Sources: the CL glue in $CL_DIR/design (copied to src_post_encryption
# by encrypt.tcl; never encrypted -- the AFI is meant to be public and
# rebuildable from this repository) plus the SoC RTL read straight
# from the repository (fpga/scripts/rtl_files.tcl + rtl/fpga).

source ${HDK_SHELL_DIR}/build/scripts/synth_cl_header.tcl

set repo_root [file normalize ${CL_DIR}/../..]
set rtl_dir   ${repo_root}/rtl

# Default core clock = AWS_CLK_GEN clk_extra_b1; its frequency per group-B
# recipe (HDK docs/Clock_Recipes_User_Guide.md), exposed to the host
# as the OCL CLK_KHZ register.
switch $clock_recipe_b {
  "B0" { set core_khz 125000 }
  "B1" { set core_khz 62500 }
  "B2" { set core_khz 225000 }
  "B3" { set core_khz 62500 }
  "B4" { set core_khz 75000 }
  "B5" { set core_khz 100000 }
  default { error "unknown clock_recipe_b $clock_recipe_b" }
}
# HBM AXI clock (clk_hbm_axi) recipe number, reported in OCL CAPS so the
# host reprograms the same recipe when it changes group B at run time.
if {![regexp {^H([0-9])$} $clock_recipe_hbm -> hbm_recipe]} {
  error "unknown clock_recipe_hbm $clock_recipe_hbm"
}
print "Slopcore HBM AXI clock: clk_hbm_axi, recipe $clock_recipe_hbm"
# Verilog defines from build_cl_slop.sh: the FPGA settings, with --reference-core
# also SLOP_INORDER.
set slop_defines {}
if {[info exists ::env(SLOP_CL_DEFINES)]} {
  set slop_defines [string trim $::env(SLOP_CL_DEFINES)]
}
set local_mmcm [expr {[lsearch -exact $slop_defines SLOP_MMCM_322] >= 0}]
if {$local_mmcm} {
  set core_khz 322266
  print "Slopcore core clock: local MMCM = 322265625 Hz"
} else {
  print "Slopcore core clock: clk_extra_b1, recipe $clock_recipe_b = ${core_khz} kHz"
}
set slop_define_args {}
foreach d $slop_defines { lappend slop_define_args -verilog_define $d }
print "Slopcore Verilog defines: [expr {[llength $slop_defines] ? $slop_defines : {none}}]"

print "Reading Slopcore SoC RTL from ${rtl_dir}"
source ${repo_root}/fpga/scripts/rtl_files.tcl
set soc_files [slop_rtl_files ${rtl_dir}]
lappend soc_files \
  ${rtl_dir}/fpga/slop_fifo.sv \
  ${rtl_dir}/fpga/slop_mbus_axi4.sv \
  ${rtl_dir}/fpga/slop_l2_ram.sv \
  ${rtl_dir}/fpga/slop_l2cache.sv \
  ${rtl_dir}/fpga/slop_axi_memeng.sv \
  ${rtl_dir}/fpga/slop_fpga_top.sv \
  ${rtl_dir}/fpga/slop_ocl_regs.sv \
  ${rtl_dir}/fpga/slop_fpga_ocl.sv \
  ${rtl_dir}/fpga/slop_axi_decerr.sv
read_verilog -sv $soc_files

print "Reading CL glue (src_post_encryption, not encrypted)"
read_verilog -sv [glob ${src_post_enc_dir}/*.{s,}v]
read_verilog -sv [glob ${src_post_enc_dir}/cl_slop_defines.vh]
set_property file_type {Verilog Header} [get_files ${src_post_enc_dir}/cl_slop_defines.vh]
set_property is_global_include true     [get_files ${src_post_enc_dir}/cl_slop_defines.vh]

print "Reading CL IP blocks"
read_ip [ list \
  ${HDK_IP_SRC_DIR}/cl_ddr4_32g/cl_ddr4_32g.xci \
  ${HDK_IP_SRC_DIR}/cl_ddr4_32g_ap/cl_ddr4_32g_ap.xci \
  ${HDK_IP_SRC_DIR}/cl_ddr4/cl_ddr4.xci \
  ${HDK_IP_SRC_DIR}/cl_ddr4_64g_ap/cl_ddr4_64g_ap.xci \
]
read_ip [ list \
  ${HDK_IP_SRC_DIR}/clk_mmcm_a/clk_mmcm_a.xci \
  ${HDK_IP_SRC_DIR}/clk_mmcm_b/clk_mmcm_b.xci \
  ${HDK_IP_SRC_DIR}/clk_mmcm_c/clk_mmcm_c.xci \
  ${HDK_IP_SRC_DIR}/clk_mmcm_hbm/clk_mmcm_hbm.xci \
  ${HDK_IP_SRC_DIR}/cl_clk_axil_xbar/cl_clk_axil_xbar.xci \
  ${HDK_IP_SRC_DIR}/cl_axi_register_slice_light/cl_axi_register_slice_light.xci \
]
read_ip [ list \
  ${HDK_IP_SRC_DIR}/axi_register_slice/axi_register_slice.xci \
  ${HDK_IP_SRC_DIR}/cl_axi_clock_converter/cl_axi_clock_converter.xci \
  ${HDK_IP_SRC_DIR}/cl_axi_clock_converter_light/cl_axi_clock_converter_light.xci \
]
read_ip [ list \
  ${HDK_IP_SRC_DIR}/cl_hbm/cl_hbm.xci \
  ${HDK_IP_SRC_DIR}/cl_axi3_256b_reg_slice/cl_axi3_256b_reg_slice.xci \
]
add_files [ list \
  ${HDK_BD_SRC_DIR}/cl_axi_sc_1x1/cl_axi_sc_1x1.bd \
  ${HDK_BD_SRC_DIR}/cl_axi_sc_2x2/cl_axi_sc_2x2.bd \
]
read_verilog [ list \
  ${HDK_BD_GEN_DIR}/cl_axi_sc_1x1/hdl/cl_axi_sc_1x1_wrapper.v \
  ${HDK_BD_GEN_DIR}/cl_axi_sc_2x2/hdl/cl_axi_sc_2x2_wrapper.v \
]

# HBM (issue #66): the HDK cl_mem_perf example's HBM wrapper (cl_hbm IP on
# AWS_CLK_GEN's clk_hbm_axi), read from the pinned aws-fpga checkout.
set hdk_mem_perf [file normalize ${HDK_SHELL_DESIGN_DIR}/../../../cl/examples/cl_mem_perf/design]
print "Reading HBM wrapper from ${hdk_mem_perf}"
read_verilog -sv [ list ${hdk_mem_perf}/cl_mem_hbm_wrapper.sv ]

print "Reading user constraints"
read_xdc [ list \
  ${constraints_dir}/cl_synth_user.xdc \
  ${constraints_dir}/cl_timing_user.xdc
]
set_property PROCESSING_ORDER LATE [get_files cl_synth_user.xdc]
set_property PROCESSING_ORDER LATE [get_files cl_timing_user.xdc]

print "Starting synthesizing customer design ${CL}"
update_compile_order -fileset sources_1

synth_design -mode out_of_context \
             -top ${CL} \
             -verilog_define XSDB_SLV_DIS \
             -verilog_define SYNTHESIS \
             -verilog_define SLOP_CORE_CLK_KHZ=${core_khz} \
             -verilog_define SLOP_HBM_RECIPE=${hbm_recipe} \
             {*}$slop_define_args \
             -include_dirs [list ${rtl_dir}/core ${src_post_enc_dir}] \
             -part ${DEVICE_TYPE} \
             -keep_equivalent_registers

# Require Vivado to derive the intended period from the Shell input clock.
# Creating a clock here could hide an incorrect MMCM configuration.
if {$local_mmcm} {
  set out_pin [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]
  if {[llength $out_pin] != 1} { error "cannot identify the core clock buffer" }
  set core_clock [get_clocks -of_objects $out_pin]
  if {[llength $core_clock] != 1} { error "expected one derived core clock" }
  set period [get_property PERIOD $core_clock]
  if {abs($period - 512.0/165.0) > 0.001} { error "unexpected core period: $period ns" }
  print "Slopcore MMCM clock constraint: $period ns"
}

# Down to the units of the core: SLOP, slop_fpga_top, SoC, CPU, core, unit.
report_utilization -hierarchical -hierarchical_depth 7 \
  -file ${reports_dir}/${CL}.${TAG}.post_synth_util_hier.rpt

source ${HDK_SHELL_DIR}/build/scripts/synth_cl_footer.tcl
