# Shared SoC files relative to rtl/. Packages precede their users.
# fpga/scripts/rtl_files.tcl appends the out-of-order core sources.
SLOP_SOC_RTL = \
  core/slop_pkg.sv \
  core/slop_cache_pkg.sv \
  core/slop_regfile.sv \
  core/slop_fpregfile.sv \
  core/slop_alu.sv \
  core/slop_muldiv.sv \
  core/slop_muldiv_mc.sv \
  core/slop_mul_pipe.sv \
  core/slop_fpu_pkg.sv \
  core/slop_fpu.sv \
  core/slop_bext_pkg.sv \
  core/slop_bext.sv \
  core/slop_aes.sv \
  core/slop_clmul.sv \
  core/slop_crypto_pipe.sv \
  core/slop_vregfile.sv \
  core/slop_vec_pkg.sv \
  core/slop_vec.sv \
  core/slop_rvc.sv \
  core/slop_decoder.sv \
  core/slop_pmp.sv \
  core/slop_csr.sv \
  core/slop_tlb2.sv \
  core/slop_mmu.sv \
  core/slop_bpred.sv \
  core/slop_jpred.sv \
  core/slop_vlegal.sv \
  core/slop_amo.sv \
  core/slop_vls.sv \
  core/slop_fetch.sv \
  core/slop_core.sv \
  core/slop_sram_sp.sv \
  core/slop_icache.sv \
  core/slop_dcache.sv \
  core/slop_bus_arb.sv \
  core/slop_cpu.sv \
  soc/slop_clint.sv \
  soc/slop_plic.sv \
  soc/slop_uart16550.sv \
  soc/slop_bootrom.sv \
  soc/slop_test_finisher.sv \
  soc/slop_rtc_goldfish.sv \
  soc/slop_soc_fabric.sv \
  soc/slop_soc_top.sv
