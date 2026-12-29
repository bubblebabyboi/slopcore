// slop_bus_arb: the two caches share one bus and never get in each other's
// way. An offer stays until it is taken; the beats of a written line come one
// behind the other, also if the cache pauses between them; every answer
// goes to the cache that asked, and only to it, whoever else is waiting for one;
// a single beat is alone; and nobody waits longer than all this asks for.
//
// Assumptions, all on inputs:
//   - the bus answers as its protocol says (fv_mbus), up to 4 reads one behind the other
//   - a cache keeps an offered beat until it is taken; it offers a single beat only
//     when it has nothing open, and nothing while that is open; the beats of a
//     written line belong together, with the length on each, and it may pause between them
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
  fv_mbus #(.OPEN(4)) bus (
      .clk_i, .rst_ni, .check_i(started), .ready_i(bus_ready_i), .go_i(bus_go_i),
      .req_valid_i(valid), .req_write_i(write), .req_addr_i(addr), .req_len_i(len),
      .req_wdata_i(wdata), .req_be_i(be), .req_last_i(last), .req_ready_o(ready),
      .rsp_valid_o(rsp), .rsp_last_o(rsp_last), .rsp_read_o(rsp_read),
      .rsp_addr_o(rsp_addr_unused));

  // ---- The two caches ----
  logic         i_wait_q, d_wait_q;        // offered, not taken
  logic         d_burst_q;                 // between the beats of a written line
  logic [7:0]   d_left_q, d_len_q;
  logic [63:0]  d_next_q;
  logic [81:0]  i_beat, i_beat_q, d_beat, d_beat_q, beat;
  logic [63:0]  d_wdata_q;
  assign i_beat = {1'b0, 1'b1, i_be_i, i_len_i, i_addr_i};
  assign d_beat = {d_write_i, d_last_i, d_be_i, d_len_i, d_addr_i};
  assign beat = {write, last, be, len, addr};
  // ---- What is open, in the order of the requests: oldest in place 0 ----
  logic [2:0]   open_q, i_open_q, d_open_q;   // all; of each cache
  logic [3:0]   mine_q;                       // of the D$
  logic         single_q;                     // it is a single beat
  logic         line_q;                       // for a cover: the last beat of a line went in the last cycle
  logic         ask, over;                    // one is taken that gets an answer; the last beat of one is here
  assign ask = valid && ready && (!write || (len == '0));
  assign over = rsp && rsp_last;
  always_ff @(posedge clk_i) begin
    i_beat_q <= i_beat;
    d_beat_q <= d_beat;
    d_wdata_q <= d_wdata_i;
    if (!rst_ni) begin
      {i_wait_q, d_wait_q, d_burst_q, line_q} <= '0;
      {open_q, i_open_q, d_open_q, mine_q, single_q} <= '0;
    end else begin
      i_wait_q <= i_valid_i && !i_ready;
      d_wait_q <= d_valid_i && !d_ready;
      if (d_valid_i && d_ready) begin
        d_burst_q <= d_write_i && !d_last_i;
        d_left_q <= d_burst_q ? d_left_q - 1'b1 : d_len_i - 1'b1;
        d_len_q <= d_len_i;
        d_next_q <= d_addr_i + 64'd8;
      end
      line_q <= valid && ready && write && last && (len != '0);
      open_q <= open_q + 3'(ask) - 3'(over);
      i_open_q <= i_open_q + 3'(i_valid_i && i_ready) - 3'(i_rsp && rsp_last);
      d_open_q <= d_open_q + 3'(d_valid_i && d_ready && (!d_write_i || (d_len_i == '0))) - 3'(d_rsp && rsp_last);
      if (over) mine_q <= mine_q >> 1;
      if (ask) mine_q[2'(open_q - 3'(over))] <= !inst;
      if (ask) single_q <= len == '0;
      else if (over) single_q <= 1'b0;
    end
  end
  always_comb begin
    if (i_wait_q) m_i_stable: assume (i_valid_i && (i_beat == i_beat_q));
    if (d_wait_q) m_d_stable: assume (d_valid_i && (d_beat == d_beat_q) && (!d_write_i || (d_wdata_i == d_wdata_q)));
    if ((i_open_q != '0) && i_valid_i) m_i_alone: assume (!single_q && (i_len_i != '0));
    if ((d_open_q != '0) && d_valid_i) m_d_alone: assume (!single_q && (d_len_i != '0));
    if (d_valid_i && d_burst_q)
      m_d_burst: assume (d_write_i && (d_len_i == d_len_q) && (d_addr_i == d_next_q) &&
                         (d_last_i == (d_left_q == '0)));
    if (d_valid_i && !d_burst_q)
      m_d_first: assume (d_last_i == (!d_write_i || (d_len_i == '0)));
  end

  // Who may offer something now: the cache that has offered it before or is inside of a
  // line, else the D$ first.
  logic held_q, held_d_q, turn;
  logic queue;                             // arbiter and bus have the same requests open
  always_ff @(posedge clk_i) {held_q, held_d_q} <= {rst_ni && valid && !ready, !inst};
  assign turn = d_burst_q || (held_q ? held_d_q : d_valid_i);
  always_comb begin
    queue = 1'b1;
    for (int k = 0; k < 4; k++)
      queue &= (dut.open_q[k] == (3'(k) < open_q)) && (bus.owes_q[k] == (3'(k) < open_q)) &&
               ((3'(k) >= open_q) || (dut.owner_q[k] == mine_q[k]));
  end
  always_comb if (started && rst_ni) begin
    a_i_taken:  assert ((i_valid_i && i_ready) == (valid && ready && inst));
    a_d_taken:  assert ((d_valid_i && d_ready) == (valid && ready && !inst));
    if (valid) a_beat: assert ((beat == (inst ? i_beat : d_beat)) && (!write || (wdata == d_wdata_i)));
    a_i_answer: assert (i_rsp == (rsp && !mine_q[0]));
    a_d_answer: assert (d_rsp == (rsp && mine_q[0]));
    a_goes_on:  assert (valid == ((turn ? d_valid_i : i_valid_i) && !single_q &&
                                  (((turn ? d_len_i : i_len_i) != '0) || (open_q == '0))));
    // What is open, as the arbiter and the bus see it, for the induction.
    h_open:  assert ((open_q <= 3'd4) && (open_q == i_open_q + d_open_q) && (i_open_q <= 3'd4) && (d_open_q <= 3'd4));
    h_queue: assert (queue);
    h_mine:  assert (d_open_q == 3'((open_q > 3'd0) && mine_q[0]) + 3'((open_q > 3'd1) && mine_q[1]) +
                                 3'((open_q > 3'd2) && mine_q[2]) + 3'((open_q > 3'd3) && mine_q[3]));
    h_alone: assert ((dut.alone_q == single_q) && ((open_q == '0) || (bus.single_q == single_q)) &&
                     (!single_q || ((open_q == 3'd1) && !d_burst_q)));
    h_burst: assert ((bus.burst_q == d_burst_q) &&
                     (!d_burst_q || ((d_len_q != '0) && (bus.beats_q == d_left_q) && (bus.next_q == d_next_q[7:0]))));
    h_hold:  assert ((dut.hold_q == (held_q || d_burst_q)) && (!dut.hold_q || (dut.hold_sel_q == (held_d_q || d_burst_q))) &&
                     (!held_q || (held_d_q ? d_wait_q : i_wait_q && !d_burst_q)));
    if (held_q) h_offer: assert (!single_q && ((open_q == '0) || ((held_d_q ? d_beat_q[71:64] : i_beat_q[71:64]) != '0)));
    if (bus.waits_q)
      h_waits: assert (held_q && (held_d_q ? (bus.beat_q == d_beat_q) && (bus.wdata_q == d_wdata_q)
                                           : (bus.beat_q == i_beat_q)));
    c_both:     cover (i_valid_i && d_valid_i && i_ready);
    c_four:     cover ((i_open_q == 3'd2) && (d_open_q == 3'd2) && (mine_q == 4'b1010));
    c_behind:   cover (line_q && i_valid_i && i_ready);
    c_beside:   cover (d_burst_q && i_rsp);
    c_pause:    cover (d_burst_q && !d_valid_i && i_valid_i);
    c_waits:    cover (d_valid_i && (d_len_i == '0) && (i_open_q == 3'd2));
    c_single:   cover (d_rsp && !rsp_read && i_valid_i);
  end
endmodule
`default_nettype wire
