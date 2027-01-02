# AWS_CLK_GEN clk_extra_b1 follows the HDK recipe. For each local MMCM,
# Vivado derives the core clock at CORE_MMCM/u_mmcm CLKOUT0 from the
# Shell's 4 ns clk_main_a0. SLOP_MMCM_250 uses 1/1 (4 ns).
# SLOP_MMCM_254 uses 387/380 (1520/387 ns).
# SLOP_MMCM_266 uses 16/15 (3.750 ns). SLOP_MMCM_300 uses 6/5 (10/3 ns).
# SLOP_MMCM_322 uses 165/128 (512/165 ns). Keep these relationships for
# timing analysis. The AXI clock converters (DDR_CDC, OCL_CDC) and XPM
# synchronizers carry their own constraints.
