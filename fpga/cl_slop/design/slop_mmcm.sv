// The F2 Shell supplies 250 MHz. The fixed profiles use integer output
// dividers (UG572, DS923).
// 250: PFD = 250 MHz, VCO = 250 * 5 MHz, output = 1250/5 MHz.
// 254: PFD = 250/19 MHz, VCO = 250/19 * 96.75 MHz, output = 9675/38 MHz.
// 266: PFD = 250/3 MHz, VCO = 4000/3 MHz, output = 800/3 MHz.
// 300: PFD = 50 MHz, VCO = 1200 MHz, output = 300 MHz.
// 322: PFD = 62.5 MHz, VCO = 62.5 * 20.625 MHz, output = 322.265625 MHz.
// The direct feedback connection selects internal compensation (UG572).
`default_nettype none
module slop_mmcm #(
  parameter int unsigned CORE_HZ = 322265625
) (
  input  wire clk_main_i,
  input  wire rst_main_ni,
  input  wire sdk_rst_ni,
  output wire clk_core_o,
  output wire rst_src_no
);
  wire feedback, raw_clk, locked;
  logic [3:0] restart_q;

  localparam bit USE_250 = CORE_HZ == 250000000;
  localparam bit USE_254 = CORE_HZ == 254605263;
  localparam bit USE_266 = CORE_HZ == 266666667;
  localparam bit USE_300 = CORE_HZ == 300000000;
  if (!USE_250 && !USE_254 && !USE_266 && !USE_300 && CORE_HZ != 322265625) begin : g_bad_profile
    $error("Unsupported F2 MMCM clock profile");
  end

  MMCME4_BASE #(
    .CLKIN1_PERIOD    (4.000),
    .DIVCLK_DIVIDE    (USE_250 ? 1 : USE_254 ? 19 : USE_266 ? 3 : USE_300 ? 5 : 4),
    .CLKFBOUT_MULT_F  (USE_250 ? 5.000 : USE_254 ? 96.750 : USE_266 ? 16.000 : USE_300 ? 24.000 : 20.625),
    .CLKOUT0_DIVIDE_F ((USE_250 || USE_254 || USE_266) ? 5.000 : 4.000)
  ) u_mmcm (
    .CLKIN1   (clk_main_i),
    .RST      (restart_q[3]),
    .PWRDWN   (1'b0),
    .CLKFBOUT (feedback),
    .CLKFBIN  (feedback),
    .CLKOUT0  (raw_clk),
    .LOCKED   (locked),
    .CLKFBOUTB (), .CLKOUT0B (),
    .CLKOUT1 (), .CLKOUT1B (), .CLKOUT2 (), .CLKOUT2B (),
    .CLKOUT3 (), .CLKOUT3B (), .CLKOUT4 (), .CLKOUT5 (), .CLKOUT6 ()
  );
  BUFG u_bufg (.I(raw_clk), .O(clk_core_o));

  // Assert both converter resets immediately on loss of lock, even if
  // the clock stops. Stretch the low pulse across four main clock edges.
  // CDC_RST_CORE and CDC_RST_CVT_MAIN release each side on its own clock.
  wire lock_ok;
  xpm_cdc_async_rst CDC_LOCK (
    .src_arst  (locked),
    .dest_clk  (clk_main_i),
    .dest_arst (lock_ok)
  );

  // UG572 requires a reset after losing lock. Sample the asynchronous
  // falling edge as data before using it to restart the MMCM. Four
  // cycles (16 ns) exceed DS923's 5 ns minimum pulse. The SDK can hold
  // the core in reset independently while the MMCM acquires lock.
  (* ASYNC_REG = "TRUE" *) logic [1:0] lock_sync_q;
  logic was_locked_q;
  always_ff @(posedge clk_main_i or negedge rst_main_ni) begin
    if (!rst_main_ni) begin
      lock_sync_q  <= '0;
      was_locked_q <= 1'b0;
      restart_q    <= '1;
    end else begin
      lock_sync_q  <= {lock_sync_q[0], lock_ok};
      was_locked_q <= lock_sync_q[1];
      if (was_locked_q && !lock_sync_q[1]) restart_q <= '1;
      else restart_q <= {restart_q[2:0], 1'b0};
    end
  end
  assign rst_src_no = sdk_rst_ni & lock_ok & was_locked_q & !restart_q[3];
endmodule
`default_nettype wire
