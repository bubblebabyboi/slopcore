# XSIM file list for the Slopcore CL (issues #54, #66). Maintained by hand:
# the same files under rtl/ as the image has (fpga/test/build_test.sh compares).

-define CL_NAME=cl_slop
-define DISABLE_VJTAG_DEBUG
-define SLOP_CORE_CLK_KHZ=62500
# The FPGA settings of the image. It has the out-of-order core; sim_cl_slop.sh
# --reference-core adds SLOP_INORDER, --vector and --no-vector SLOP_VECTOR=1 and =0.
-define SLOP_FPGA_TIMING
-define SLOP_VRF_OREG
# XSIM cannot simulate the HBM IP (the HDK needs VCS/Questa for it): a
# behavioural memory stands in for cl_slop_hbm's HBM stack.
-define SLOP_HBM_BFM

-include $CL_DIR/../../rtl/core
$CL_DIR/../../rtl/core/slop_pkg.sv
$CL_DIR/../../rtl/core/slop_cache_pkg.sv
$CL_DIR/../../rtl/core/slop_regfile.sv
$CL_DIR/../../rtl/core/slop_fpregfile.sv
$CL_DIR/../../rtl/core/slop_alu.sv
$CL_DIR/../../rtl/core/slop_muldiv.sv
$CL_DIR/../../rtl/core/slop_muldiv_mc.sv
$CL_DIR/../../rtl/core/slop_mul_pipe.sv
$CL_DIR/../../rtl/core/slop_fpu_pkg.sv
$CL_DIR/../../rtl/core/slop_fpu.sv
$CL_DIR/../../rtl/core/slop_bext_pkg.sv
$CL_DIR/../../rtl/core/slop_bext.sv
$CL_DIR/../../rtl/core/slop_aes.sv
$CL_DIR/../../rtl/core/slop_clmul.sv
$CL_DIR/../../rtl/core/slop_crypto_pipe.sv
$CL_DIR/../../rtl/core/slop_vregfile.sv
$CL_DIR/../../rtl/core/slop_vec_pkg.sv
$CL_DIR/../../rtl/core/slop_vec.sv
$CL_DIR/../../rtl/core/slop_rvc.sv
$CL_DIR/../../rtl/core/slop_decoder.sv
$CL_DIR/../../rtl/core/slop_pmp.sv
$CL_DIR/../../rtl/core/slop_csr.sv
$CL_DIR/../../rtl/core/slop_tlb2.sv
$CL_DIR/../../rtl/core/slop_mmu.sv
$CL_DIR/../../rtl/core/slop_bpred.sv
$CL_DIR/../../rtl/core/slop_jpred.sv
$CL_DIR/../../rtl/core/slop_vlegal.sv
$CL_DIR/../../rtl/core/slop_amo.sv
$CL_DIR/../../rtl/core/slop_vls.sv
$CL_DIR/../../rtl/core/slop_fetch.sv
$CL_DIR/../../rtl/core/slop_core.sv
$CL_DIR/../../rtl/core/slop_sram_sp.sv
$CL_DIR/../../rtl/core/slop_icache.sv
$CL_DIR/../../rtl/core/slop_dcache.sv
$CL_DIR/../../rtl/core/slop_bus_arb.sv
$CL_DIR/../../rtl/core/slop_cpu.sv
$CL_DIR/../../rtl/soc/slop_clint.sv
$CL_DIR/../../rtl/soc/slop_plic.sv
$CL_DIR/../../rtl/soc/slop_uart16550.sv
$CL_DIR/../../rtl/soc/slop_bootrom.sv
$CL_DIR/../../rtl/soc/slop_test_finisher.sv
$CL_DIR/../../rtl/soc/slop_rtc_goldfish.sv
$CL_DIR/../../rtl/soc/slop_soc_fabric.sv
$CL_DIR/../../rtl/soc/slop_soc_top.sv
$CL_DIR/../../rtl/ooo/slop_ooo_pkg.sv
$CL_DIR/../../rtl/ooo/slop_ooo_alu.sv
$CL_DIR/../../rtl/ooo/slop_ooo_branch.sv
$CL_DIR/../../rtl/ooo/slop_ooo_core.sv
$CL_DIR/../../rtl/ooo/slop_ooo_dcache.sv
$CL_DIR/../../rtl/ooo/slop_ooo_decode.sv
$CL_DIR/../../rtl/ooo/slop_ooo_exec.sv
$CL_DIR/../../rtl/ooo/slop_ooo_fetch.sv
$CL_DIR/../../rtl/ooo/slop_ooo_head.sv
$CL_DIR/../../rtl/ooo/slop_ooo_iq.sv
$CL_DIR/../../rtl/ooo/slop_ooo_mem.sv
$CL_DIR/../../rtl/ooo/slop_ooo_pages.sv
$CL_DIR/../../rtl/ooo/slop_ooo_regfile.sv
$CL_DIR/../../rtl/ooo/slop_ooo_rename.sv
$CL_DIR/../../rtl/ooo/slop_ooo_rob.sv
$CL_DIR/../../rtl/ooo/slop_ooo_slow.sv
$CL_DIR/../../rtl/ooo/slop_ooo_sq.sv
$CL_DIR/../../rtl/ooo/slop_ooo_vec.sv
$CL_DIR/../../rtl/fpga/slop_fifo.sv
$CL_DIR/../../rtl/fpga/slop_mbus_axi4.sv
$CL_DIR/../../rtl/fpga/slop_l2_ram.sv
$CL_DIR/../../rtl/fpga/slop_l2cache.sv
$CL_DIR/../../rtl/fpga/slop_axi_memeng.sv
$CL_DIR/../../rtl/fpga/slop_fpga_top.sv
$CL_DIR/../../rtl/fpga/slop_ocl_regs.sv
$CL_DIR/../../rtl/fpga/slop_fpga_ocl.sv
$CL_DIR/../../rtl/fpga/slop_axi_decerr.sv

-include $CL_DIR/design
$CL_DIR/design/cl_slop_hbm.sv
$CL_DIR/design/cl_slop.sv

-include $CL_DIR/verif/tests
-f ${HDK_COMMON_DIR}/verif/tb/filelists/tb.${SIMULATOR}.f
${TEST_NAME}
