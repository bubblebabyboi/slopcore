// Wiring and reset test only. The clock and feedback outputs have
// distinct test patterns. Neither models the MMCM's analog behavior.
module MMCME4_BASE #(
    parameter real CLKIN1_PERIOD = 0, CLKFBOUT_MULT_F = 0, CLKOUT0_DIVIDE_F = 0,
    parameter int DIVCLK_DIVIDE = 1
) (
    input wire CLKIN1, RST, PWRDWN, CLKFBIN,
    output wire CLKFBOUT, CLKOUT0, LOCKED,
    output wire CLKFBOUTB, CLKOUT0B, CLKOUT1, CLKOUT1B, CLKOUT2, CLKOUT2B,
                CLKOUT3, CLKOUT3B, CLKOUT4, CLKOUT5, CLKOUT6
);
  if (CLKIN1_PERIOD != 4.0 || DIVCLK_DIVIDE != 4 ||
      CLKFBOUT_MULT_F != 20.625 || CLKOUT0_DIVIDE_F != 4.0)
    $error("wrong 322 MHz profile");
  wire grant;
  assign LOCKED = grant && !RST && !PWRDWN;
  assign CLKOUT0 = !CLKIN1;
  assign CLKFBOUT = grant;
endmodule

module BUFG (input wire I, output wire O);
  assign O = I;
endmodule

module xpm_cdc_async_rst (input wire src_arst, dest_clk, output wire dest_arst);
  logic [3:0] sync_q;
  always_ff @(posedge dest_clk or negedge src_arst)
    if (!src_arst) sync_q <= '0;
    else sync_q <= {sync_q[2:0], 1'b1};
  assign dest_arst = sync_q[3];
endmodule

module mmcm_test (
    input wire clk, shell_n, sdk_n, grant,
    output wire core_n, reset, wired,
    output wire [31:0] rtc_inc
);
  // The hardware timer resets to the Q8.24 increment for the exact rate.
  /* verilator lint_off PINMISSING */
  slop_ocl_regs #(.CORE_CLK_KHZ(322266), .CORE_CLK_HZ(322265625)) regs (
    .clk_i(clk), .rst_ni(shell_n), .s_axil_awvalid(1'b0), .s_axil_wvalid(1'b0),
    .s_axil_arvalid(1'b0), .rtc_inc_o(rtc_inc)
  );
  /* verilator lint_on PINMISSING */
  wire core_clk;
  slop_mmcm_322 dut (clk, shell_n, sdk_n, core_clk, core_n);
  assign dut.u_mmcm.grant = grant;
  assign reset = dut.u_mmcm.RST;
  assign wired = dut.u_mmcm.CLKIN1 == clk && !dut.u_mmcm.PWRDWN &&
                 dut.u_mmcm.CLKFBIN == grant && dut.u_bufg.I == !clk && core_clk == !clk;
endmodule
