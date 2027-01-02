// L2 line fills (#178). Watch the four reservations as a shifting queue,
// independently of the circular buffer in the cache. Check the destination
// and all eight words on the data RAM port, including simultaneous
// completion and acceptance of different misses.
//
// Enabled cache, aligned line reads inside RAM, no writes. Memory answers
// accepted line reads in order with eight arbitrary words, with any delay
// between them. Requests and memory may stall. Flush and reset at any time.
// Hit detection and victim selection are outside the scope of this proof.
`default_nettype none
module fv_l2cache #(
    parameter int unsigned KIB = 1,
    parameter int unsigned WAYS = 4,
    parameter int unsigned LAT = 2,
    parameter bit PREFETCH = 1'b1
) (
    input wire        clk_i,
    input wire        rst_ni,
    input wire        flush_i,
    input wire        valid_i,
    input wire        inst_i,
    input wire [26:6] addr_i,
    input wire        ready_i,
    input wire        answer_i,
    input wire [63:0] word_i
);
  localparam int unsigned IDX = $clog2(KIB * 16 / WAYS);
  localparam int unsigned AW = IDX + $clog2(WAYS);
  // Match state_e in slop_l2cache (as in fv_dcache).
  typedef enum logic [3:0] {
    S_CLEAR, S_CLOSED, S_OFF, S_IDLE, S_TAG, S_CMP, S_ACT, S_RD,
    S_RSP, S_REQ, S_FILL, S_WR, S_WB, S_WBACK, S_FL_TAG, S_FL_WAY
  } state_e;
  state_e state;
  assign state = state_e'(dut.state_q);

  logic req, write, req_last, inst, rsp, last, ready, closed;
  logic [7:0] len;
  logic [63:0] addr, data;
  logic [2:0] count_q, beat_q;
  logic push, beat, pop;
  // A memory read for a clean victim must go through the fill queue.
  assign push = req && ready_i && !write && !dut.vdirty_q;
  assign beat = answer_i && count_q != 0;
  assign pop = beat && beat_q == 7;
  slop_l2cache #(.SIZE_KIB(KIB), .WAYS(WAYS), .DATA_LAT(LAT), .PREFETCH(PREFETCH)) dut (
      .clk_i, .rst_ni, .flush_i, .en_i(1'b1), .flushed_o(closed),
      .hits_o(), .misses_o(), .wbacks_o(),
      .prefetched_o(), .used_o(), .late_o(),
      .s_req_valid_i(valid_i), .s_req_ready_o(ready), .s_req_write_i(1'b0),
      .s_req_addr_i(64'h8000_0000 | {37'b0, addr_i, 6'b0}), .s_req_len_i(8'd7),
      .s_req_be_i('1), .s_req_wdata_i('0), .s_req_last_i(1'b1), .s_req_inst_i(inst_i),
      .s_rsp_valid_o(rsp), .s_rsp_last_o(last), .s_rsp_rdata_o(data),
      .m_req_valid_o(req), .m_req_ready_i(ready_i), .m_req_write_o(write),
      .m_req_addr_o(addr), .m_req_len_o(len), .m_req_be_o(), .m_req_wdata_o(),
      .m_req_last_o(req_last), .m_req_inst_o(inst),
      .m_rsp_valid_i(beat), .m_rsp_last_i(pop), .m_rsp_rdata_i(word_i));

  logic started = 1'b0, install_q;
  logic [AW-1:0] places_q [4], target_q;
  logic [63:0] words_q [8];
  logic [3:0] ahead_q;
  logic [63:0] origin_q;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!rst_ni) begin
      count_q <= '0;
      beat_q <= '0;
      install_q <= 1'b0;
    end else begin
      count_q <= count_q + 3'(push) - 3'(pop);
      if (pop) begin
        target_q <= places_q[0];
        for (int i = 0; i < 3; i++) places_q[i] <= places_q[i+1];
        ahead_q <= ahead_q >> 1;
      end
      if (push) ahead_q[2'(count_q - 3'(pop))] <= dut.r_ahead_q;
      if (state == S_ACT && !dut.flush_q && dut.act && !dut.r_ahead_q &&
          (!dut.hit_q || dut.used)) origin_q <= dut.r_addr_q;
      if (push) places_q[2'(count_q - 3'(pop))] <= {dut.way_q, addr[6+:IDX]};
      if (beat) begin
        words_q[beat_q] <= word_i;
        beat_q <= beat_q + 1'b1;
      end
      install_q <= pop;
    end
  end

  always_comb if (started && rst_ni) begin
    h_size: assert (count_q <= 4 && (count_q != 0 || beat_q == 0));
    h_reply_queue: assert (dut.reply_pending_q == (count_q != 0));
    h_free: assert (dut.free_q == dut.first_q + count_q[1:0]);
    h_enabled: assert (state != S_OFF);
    h_no_write: assert (dut.wleft_q == 0);
    if (state inside {S_TAG, S_CMP} || (state == S_ACT && !dut.flush_q))
      h_window: assert (dut.r_addr_q[63:27] == 37'd16 && dut.r_addr_q[5:0] == 0);
    if (dut.wish_q)
      a_wish: assert (PREFETCH && !dut.flush_q && origin_q[63:27] == 37'd16 && origin_q[5:0] == 0 &&
                      dut.wish_addr_q == origin_q + 64 && origin_q[11:6] != 63);
    if (dut.r_ahead_q) begin
      h_hint: assert (PREFETCH && (state inside {S_IDLE, S_TAG, S_CMP, S_ACT, S_REQ}) &&
                      !dut.flush_q && dut.r_addr_q == origin_q + 64 && origin_q[11:6] != 63);
      if (state == S_REQ)
        a_safe: assert (dut.clean_read && addr[63:12] == origin_q[63:12] && addr == origin_q + 64);
      if (state == S_ACT && (flush_i || valid_i || dut.hit_q || dut.vdirty_q || !dut.act))
        a_drop: assert (!dut.tag_en && !dut.plru_en && !dut.data_en);
    end
    if (state inside {S_FL_TAG, S_FL_WAY}) h_flush: assert (dut.flush_q);
    if (state inside {S_TAG, S_CMP} || (state == S_ACT && !dut.flush_q))
      h_line: assert (dut.r_line_q && !dut.r_write_q);
    if (state == S_CMP || (state == S_ACT && !dut.flush_q))
      h_inside: assert (dut.r_in_q);
    if (state == S_REQ) begin
      h_request: assert (!dut.flush_q && dut.r_line_q && !dut.r_write_q && dut.r_in_q && !dut.hit_q);
      a_launch: assert (req && !write && req_last && len == 7 && inst == dut.r_inst_q &&
                        addr == {dut.r_addr_q[63:6], 6'b0});
    end
    h_push: assert (dut.push == push);
    if (count_q != 0) begin
      h_read: assert (state == S_IDLE || !dut.wb_q);
      h_state: assert (state inside {S_IDLE, S_TAG, S_CMP, S_ACT, S_REQ, S_RD});
      h_serial: assert (!dut.flush_q && (state != S_REQ || dut.clean_read));
      a_forward: assert (rsp == (beat && !ahead_q[0]) && (!rsp || (last == pop && data == word_i)));
    end
    if (state == S_REQ && dut.clean_read) h_room: assert (count_q < 4);
    if (flush_i) a_stop: assert (!ready);
    if (count_q != 0 || install_q) a_drain: assert (!closed && !dut.flush_q);
    a_install: assert (dut.install_q == install_q);
    if (install_q) begin
      h_install: assert (state inside {S_IDLE, S_TAG, S_CMP, S_ACT, S_REQ, S_RD, S_RSP});
      a_port: assert (!dut.data_en && dut.u_data.en_i && &dut.u_data.we_i);
      a_target: assert (dut.u_data.addr_i == target_q);
      if (state == S_ACT && dut.r_idx == target_q[IDX-1:0])
        a_hold_last: assert (!dut.act);
    end
    c_four: cover (count_q == 4 && flush_i);
    c_exchange: cover (push && pop);
    c_hold: cover (state == S_ACT && dut.same_set && !dut.act);
    c_hit: cover (state == S_RD && count_q != 0);
  end
  if (PREFETCH) always_comb if (started && rst_ni) begin
    c_ahead: cover (push && dut.r_ahead_q && count_q != 0);
    c_hide: cover (pop && ahead_q[0] && flush_i && !rsp);
  end

  for (genvar i = 0; i < 4; i++) begin : g_entry
    wire [1:0] at = dut.first_q + 2'(i);
    always_comb if (started && rst_ni) begin
      h_slot: assert (dut.valid_q[at] == (i < count_q));
      if (i < count_q) begin
        h_ahead: assert (dut.ahead_q[at] == ahead_q[i] && (PREFETCH || !ahead_q[i]));
        h_place: assert (dut.places_q[at] == places_q[i]);
        if (dut.r_idx == places_q[i][IDX-1:0]) begin
          h_set: assert (state != S_ACT || dut.same_set_q);
          h_reserved: assert (state != S_REQ || !dut.clean_read);
          a_hold: assert (state != S_ACT || !dut.act);
        end
      end
    end
    for (genvar j = 0; j < i; j++)
      always_comb if (started && rst_ni && i < count_q)
        a_distinct: assert (places_q[i][IDX-1:0] != places_q[j][IDX-1:0]);
  end
  for (genvar b = 0; b < 8; b++) begin : g_word
    // After n beats, word b has shifted down n-1-b places from word 7.
    for (genvar n = b + 1; n < 8; n++)
      always_comb if (started && rst_ni && beat_q == 3'(n))
        h_data: assert (dut.fill_q[64*(8+b-n)+:64] == words_q[b]);
    always_comb if (started && rst_ni && install_q)
      a_data: assert (dut.u_data.wdata_i[64*b+:64] == words_q[b]);
  end
endmodule
`default_nettype wire
