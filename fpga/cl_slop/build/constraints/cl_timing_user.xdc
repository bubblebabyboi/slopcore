# AWS_CLK_GEN clk_extra_b1 follows the HDK recipe. With SLOP_MMCM_322,
# Vivado derives the core clock at CORE_MMCM/u_mmcm CLKOUT0 from the
# Shell's 4 ns clk_main_a0 (ratio 165/128, period 512/165 ns).
# Keep this relationship for timing analysis. The AXI clock converters
# (DDR_CDC, OCL_CDC) and XPM synchronizers carry their own constraints.
