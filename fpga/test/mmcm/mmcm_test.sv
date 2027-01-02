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
    output wire [4:0] core_n, reset, wired,
    output wire [31:0] rtc_250, rtc_254, rtc_266, rtc_300, rtc_322
);
  for (genvar p = 0; p < 5; ++p) begin : g_profile
    localparam int HZ = p == 0 ? 250000000 : p == 1 ? 254605263 : p == 2 ? 266666667 : p == 3 ? 300000000 : 322265625;
    localparam int KHZ = p == 0 ? 250000 : p == 1 ? 254605 : p == 2 ? 266667 : p == 3 ? 300000 : 322266;
    wire core_clk;
    slop_mmcm #(.CORE_HZ(HZ)) dut (clk, shell_n, sdk_n, core_clk, core_n[p]);
    assign dut.u_mmcm.grant = grant;
    assign reset[p] = dut.u_mmcm.RST;
    assign wired[p] = dut.u_mmcm.CLKIN1 == clk && !dut.u_mmcm.PWRDWN &&
                      dut.u_mmcm.CLKFBIN == grant && dut.u_bufg.I == !clk && core_clk == !clk &&
                      dut.u_mmcm.CLKIN1_PERIOD == 4.0 &&
                      dut.u_mmcm.DIVCLK_DIVIDE == (p == 0 ? 1 : p == 1 ? 19 : p == 2 ? 3 : p == 3 ? 5 : 4) &&
                      dut.u_mmcm.CLKFBOUT_MULT_F == (p == 0 ? 5.000 : p == 1 ? 96.750 : p == 2 ? 16.000 : p == 3 ? 24.000 : 20.625) &&
                      dut.u_mmcm.CLKOUT0_DIVIDE_F == (p >= 3 ? 4.0 : 5.0);

    // The hardware timer resets to the Q8.24 increment for the nominal Hz.
    wire [31:0] inc;
    /* verilator lint_off PINMISSING */
    slop_ocl_regs #(.CORE_CLK_KHZ(KHZ), .CORE_CLK_HZ(HZ)) regs (
      .clk_i(clk), .rst_ni(shell_n), .s_axil_awvalid(1'b0), .s_axil_wvalid(1'b0),
      .s_axil_arvalid(1'b0), .rtc_inc_o(inc)
    );
    /* verilator lint_on PINMISSING */
    if (p == 0) assign rtc_250 = inc;
    else if (p == 1) assign rtc_254 = inc;
    else if (p == 2) assign rtc_266 = inc;
    else if (p == 3) assign rtc_300 = inc;
    else assign rtc_322 = inc;
  end
endmodule
