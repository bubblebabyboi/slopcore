// One step of an L2 write, starting with an arbitrary line buffer.
// Express the partial line as the original shift register. With n beats
// left, its bottom n words repeat word zero. At n=0 the layouts agree.
`default_nettype none
module fv_l2_write #(parameter bit PREFETCH = 1'b0) (
    input wire clk_i, rst_ni, valid_i, line_i, flush_i, en_i, ready_i,
    input wire [63:0] data_i,
    output wire ok
);
  slop_l2cache #(.SIZE_KIB(4096), .WAYS(8), .DATA_LAT(3), .PREFETCH(PREFETCH),
                 .MEM_SIZE(64'h14_0000_0000)) dut (
      .clk_i, .rst_ni, .flush_i, .en_i, .s_req_write_i(1'b1),
      .s_req_valid_i(valid_i), .s_req_wdata_i(data_i),
      .s_req_len_i(line_i ? 8'd7 : 8'd0), .m_req_ready_i(ready_i));

  // Match state_e in slop_l2cache.
  localparam logic [3:0] S_IDLE = 3, S_TAG = 4, S_CMP = 5, S_ACT = 6, S_WR = 11, S_WB = 12;
  wire [2:0] left = dut.wleft_q;
  wire [8:0] shift = {left, 6'b0};
  wire [511:0] old = (dut.lbuf_q << shift) | ({8{dut.lbuf_q[63:0]}} & ~({512{1'b1}} << shift));
  wire start = left == 0 && dut.state_q == S_IDLE && !dut.flush_q && valid_i && en_i && !flush_i;
  wire writing = left != 0 && dut.r_write_q && dut.r_line_q && !dut.flush_q && !dut.r_ahead_q &&
                 (dut.state_q inside {S_TAG, S_CMP, S_ACT, S_WR, S_WB});

  logic check_q, safe_q;
  logic [2:0] remaining_q;
  logic [511:0] expect_q, prior_q, mask_q;
  always_ff @(posedge clk_i) begin
    check_q <= rst_ni && (start || writing);
    safe_q <= dut.s_req_ready_o && !dut.m_req_valid_o && !(|dut.data_we);
    // Only the accepted lane can change after the first word. During
    // a gap even the unwritten lanes must stay quiet.
    mask_q <= start ? '1 : ({448'b0, {64{valid_i}}} << {-left, 6'b0});
    prior_q <= dut.lbuf_q;
    remaining_q <= start ? {3{line_i}} : left - 3'(valid_i);
    expect_q <= start ? {8{data_i}} : valid_i ? {data_i, old[511:64]} : old;
  end
  assign ok = !(check_q && rst_ni) ||
              (safe_q && left == remaining_q && (left == 0 || writing) &&
               (((prior_q ^ dut.lbuf_q) & ~mask_q) == 0) && old == expect_q);
endmodule
`default_nettype wire
