// slop_bus_arb: the two caches share one bus and never get in each other's
// way. A transaction, once offered, is finished before the other cache's
// starts; every answer goes to the cache that asked, and only to it.
//
// Assumptions, all on inputs:
//   - the bus answers as its protocol says (fv_mbus)
//   - a cache keeps an offered beat until it is taken, and asks for nothing
//     while its own transaction is not finished; the beats of a write burst
//     belong together, with the length on each
`default_nettype none
module fv_bus_arb (
    input wire        clk_i,
    input wire        rst_ni,
    input wire        i_valid_i,
    input wire [63:0] i_addr_i,
    input wire [7:0]  i_len_i,
    input wire [7:0]  i_be_i,
    input wire        d_valid_i,
    input wire [63:0] d_addr_i,
    input wire        d_write_i,
    input wire [7:0]  d_len_i,
    input wire [63:0] d_wdata_i,
    input wire [7:0]  d_be_i,
    input wire        d_last_i,
    input wire        bus_ready_i,
    input wire        bus_go_i
);
  logic        i_ready, i_rsp, d_ready, d_rsp;
  logic        valid, ready, write, last, inst, rsp, rsp_last, rsp_read;
  logic [63:0] addr, wdata;
  logic [7:0]  len, be, rsp_addr_unused;
  slop_bus_arb dut (
      .clk_i, .rst_ni,
      .m0_req_valid_i(i_valid_i), .m0_req_ready_o(i_ready), .m0_req_addr_i(i_addr_i),
      .m0_req_len_i(i_len_i), .m0_req_be_i(i_be_i), .m0_rsp_valid_o(i_rsp),
      .m1_req_valid_i(d_valid_i), .m1_req_ready_o(d_ready), .m1_req_addr_i(d_addr_i),
      .m1_req_write_i(d_write_i), .m1_req_len_i(d_len_i), .m1_req_wdata_i(d_wdata_i),
      .m1_req_be_i(d_be_i), .m1_req_last_i(d_last_i), .m1_rsp_valid_o(d_rsp),
      .req_valid_o(valid), .req_ready_i(ready), .req_addr_o(addr), .req_write_o(write),
      .req_len_o(len), .req_wdata_o(wdata), .req_be_o(be), .req_last_o(last), .req_inst_o(inst),
      .rsp_valid_i(rsp), .rsp_last_i(rsp_last));

  logic started = 1'b0;
  always_ff @(posedge clk_i) started <= started || !rst_ni;
  fv_mbus bus (
      .clk_i, .rst_ni, .check_i(started), .ready_i(bus_ready_i), .go_i(bus_go_i),
      .req_valid_i(valid), .req_write_i(write), .req_addr_i(addr), .req_len_i(len),
      .req_wdata_i(wdata), .req_be_i(be), .req_last_i(last), .req_ready_o(ready),
      .rsp_valid_o(rsp), .rsp_last_o(rsp_last), .rsp_read_o(rsp_read),
      .rsp_addr_o(rsp_addr_unused));

  // ---- The two caches: what each has on its way ----
  logic         i_wait_q, d_wait_q;        // offered, not taken
  logic         i_busy_q, d_busy_q;        // asked, answer not complete
  logic         d_burst_q;                 // between the beats of a write
  logic         d_line_q;                  // the last one of a line went in the last cycle: no answer
  logic [7:0]   d_left_q, d_len_q;
  logic [63:0]  d_next_q;
  logic [145:0] i_beat, i_beat_q, d_beat, d_beat_q, beat;
  assign i_beat = {1'b0, 1'b1, i_be_i, i_len_i, i_addr_i, 64'd0};
  assign d_beat = {d_write_i, d_last_i, d_be_i, d_len_i, d_addr_i, d_wdata_i};
  assign beat = {write, last, be, len, addr, wdata};
  always_ff @(posedge clk_i) begin
    i_beat_q <= i_beat;
    d_beat_q <= d_beat;
    if (!rst_ni) begin
      {i_wait_q, d_wait_q, i_busy_q, d_busy_q, d_burst_q, d_line_q} <= '0;
    end else begin
      d_line_q <= d_valid_i && d_ready && d_last_i && d_burst_q;
      i_wait_q <= i_valid_i && !i_ready;
      d_wait_q <= d_valid_i && !d_ready;
      if (i_valid_i && i_ready) i_busy_q <= 1'b1;
      else if (i_rsp && rsp_last) i_busy_q <= 1'b0;
      if (d_valid_i && d_ready) begin
        d_burst_q <= d_write_i && !d_last_i;
        d_busy_q <= !d_write_i || (d_len_i == '0);
        d_left_q <= d_burst_q ? d_left_q - 1'b1 : d_len_i - 1'b1;
        d_len_q <= d_len_i;
        d_next_q <= d_addr_i + 64'd8;
      end else if (d_rsp && rsp_last) begin
        d_busy_q <= 1'b0;
      end
    end
  end
  always_comb begin
    if (i_wait_q) m_i_stable: assume (i_valid_i && (i_beat == i_beat_q));
    if (d_wait_q) m_d_stable: assume (d_valid_i && (d_beat == d_beat_q));
    if (i_busy_q) m_i_one: assume (!i_valid_i);
    if (d_busy_q) m_d_one: assume (!d_valid_i);
    if (d_valid_i && d_burst_q)
      m_d_burst: assume (d_write_i && (d_len_i == d_len_q) && (d_addr_i == d_next_q) &&
                         (d_last_i == (d_left_q == '0)));
    if (d_valid_i && !d_burst_q)
      m_d_first: assume (d_last_i == (!d_write_i || (d_len_i == '0)));
  end

  always_comb if (started && rst_ni) begin
    a_i_taken:  assert ((i_valid_i && i_ready) == (valid && ready && inst));
    a_d_taken:  assert ((d_valid_i && d_ready) == (valid && ready && !inst));
    if (valid) a_beat: assert (beat == (inst ? i_beat : d_beat));
    a_i_answer: assert (i_rsp == (rsp && i_busy_q));
    a_d_answer: assert (d_rsp == (rsp && d_busy_q));
    a_one:      assert (!(i_busy_q && (d_busy_q || d_burst_q)));
    a_goes_on:  assert (valid == (d_burst_q ? d_valid_i : !i_busy_q && !d_busy_q && (i_valid_i || d_valid_i)));
    // Who has the bus, as the arbiter and the bus see it, for the induction.
    h_owner: assert ((dut.busy_q == (i_busy_q || d_busy_q || d_burst_q)) &&
                     (!dut.busy_q || (dut.owner_q == !i_busy_q)) && !(d_busy_q && d_burst_q));
    h_bus:   assert ((bus.owes_q == (i_busy_q || d_busy_q)) && (bus.burst_q == d_burst_q));
    if (d_burst_q) h_burst: assert ((d_len_q != '0) && (bus.left_q == d_left_q) && (8'(bus.addr_q + 8) == d_next_q[7:0]));
    if (dut.hold_q) h_hold: assert (!dut.busy_q && (dut.hold_sel_q ? d_wait_q : i_wait_q));
    if (bus.waits_q)
      h_waits: assert ((dut.hold_q || d_burst_q) && ((d_burst_q || dut.hold_sel_q)
                       ? (d_wait_q && (bus.beat_q == d_beat_q))
                       : (i_wait_q && (bus.beat_q == i_beat_q))));
    c_both:     cover (i_valid_i && d_valid_i && i_ready);
    c_behind:   cover (d_line_q && i_valid_i && i_ready);
    c_pause:    cover (d_burst_q && !d_valid_i && i_valid_i);
    c_single:   cover (d_rsp && !rsp_read && i_valid_i);
  end
endmodule
`default_nettype wire
