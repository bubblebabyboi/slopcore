// slop_mbus_axi4, the bridge to DDR4: every request of the memory bus becomes
// the right AXI transaction, exactly once, and a read gets what the last write
// before it wrote, although the master is done with a written line long before memory has it.
// Answers come in the order of the requests, also with several reads open. A read gets
// nothing older than that; what is written after it was taken it may get or not.
// idle_o says exactly when nothing is open on either side. What the bridge
// reports about errors is right, also if two come in one cycle.
//
// One byte of the address space, any one, is watched: its word watch_q is chosen freely
// during reset, LANE is its place in the 8 bytes. now_q is what the last write to it wrote. Memory has it for
// certain only when the B of that write is here: a read that reaches the slave
// earlier gets any value.
//
// The window and the ID are those of the F2, the width is that of a proof
// (64, 128, 256 or 512 bits).
//
// Assumptions, all on inputs and built in by gating them:
//   - the memory bus master reads and writes lines beside other lines that it reads, and
//     asks for all else only when no answer is owed; a burst is a line of 64 bytes, and the
//     beats of a written line come in order
//   - the slave answers a write after its AW and all its W beats, a read after its
//     AR, in order, as late as it likes and with any code and ID
//   - bridge and slave are reset together
`default_nettype none
module fv_mbus_axi4 #(
    parameter int unsigned DW = 64,
    parameter int unsigned LANE = 0
) (
    input wire          clk_i,
    input wire          rst_ni,
    input wire          quiesce_i,
    input wire          clear_i,
    input wire          valid_i,
    input wire          write_i,
    input wire          line_i,
    input wire          inst_i,
    input wire [63:0]   addr_i,
    input wire [63:0]   data_i,
    input wire [7:0]    be_i,
    input wire [63:3]   watch_i,
    input wire [7:0]    old_i,         // what memory holds there after the reset
    input wire          aw_ready_i,
    input wire          w_ready_i,
    input wire          ar_ready_i,
    input wire          b_go_i,
    input wire          r_go_i,
    input wire [1:0]    bresp_i,
    input wire [1:0]    rresp_i,
    input wire [15:0]   bid_i,
    input wire [15:0]   rid_i,
    input wire [DW-1:0] rdata_i
);
  localparam int unsigned RATIO = DW / 64;
  localparam int unsigned LB = $clog2(DW / 8);
  localparam logic [63:0] BASE = 64'h8000_0000;
  localparam logic [63:0] SIZE = 64'h14_0000_0000;
  localparam logic [3:0]  WIDE_BEATS = 4'(8 / RATIO);

  // ---- The master ----
  logic        active_q, sending_q;       // a write: a line until its last beat, else until its ack; more beats of a line to come
  logic [2:0]  beat_q;                    // the next one of these
  logic [63:0] t_addr_q;                  // the last transaction: address of the first beat,
  logic        t_write_q, t_line_q, t_in_q;   // in the window
  logic [63:0] l_addr_q;                  // the last read, the same
  logic        l_line_q, l_in_q, l_inst_q;
  // Reads whose answer is not complete, oldest first: at most one whose last R beat is
  // being handed on, and four behind it.
  logic [2:0]  owed_q;
  logic [63:0] q_addr_q [5];
  logic [4:0]  q_in_q;
  logic [4:0]  q_late_q;                  // the watched byte has been written since it was taken
  logic [3:0]  answered_q;                // beats of the first one that have come
  logic        owes;
  assign owes = owed_q != '0;
  logic        valid, ready, write, line, last, fire, in;
  logic [63:0] addr;
  assign valid = valid_i && (sending_q || (!active_q && (!owes || (l_line_q && line_i))));
  assign write = sending_q || write_i;
  assign line = sending_q || line_i;
  assign last = !write || !line || (sending_q && (beat_q == 3'd7));
  assign addr = sending_q ? {t_addr_q[63:6], beat_q, 3'd0} : line_i ? {addr_i[63:6], 6'd0} : addr_i;
  assign fire = valid && ready;
  assign in = (addr >= BASE) && ((addr - BASE) < SIZE);

  logic        rsp, rsp_last, idle, err;
  logic [63:0] rsp_data, err_addr;
  logic [31:0] err_info, err_count;
  logic [15:0] awid, arid;
  logic [63:0] awaddr, araddr;
  logic [7:0]  awlen, arlen;
  logic [2:0]  awsize, arsize, awprot, arprot;
  logic [1:0]  awburst, arburst;
  logic        awlock, arlock, awvalid, wvalid, wlast, bvalid, bready, arvalid, rvalid, rlast, rready;
  logic [3:0]  awcache, arcache, awqos, arqos;
  logic [DW-1:0]   wdata, rdata;
  logic [DW/8-1:0] wstrb;
  slop_mbus_axi4 #(.AXI_DATA_W(DW), .MEM_SIZE(SIZE)) dut (
      .clk_i, .rst_ni, .quiesce_i, .idle_o(idle),
      .err_clr_i(clear_i), .err_o(err), .err_addr_o(err_addr), .err_info_o(err_info), .err_count_o(err_count),
      .req_valid_i(valid), .req_ready_o(ready), .req_addr_i(addr), .req_write_i(write),
      .req_len_i(line ? 8'd7 : 8'd0), .req_wdata_i(data_i), .req_be_i(be_i), .req_last_i(last), .req_inst_i(inst_i),
      .rsp_valid_o(rsp), .rsp_rdata_o(rsp_data), .rsp_last_o(rsp_last),
      .m_axi_awid(awid), .m_axi_awaddr(awaddr), .m_axi_awlen(awlen), .m_axi_awsize(awsize), .m_axi_awburst(awburst),
      .m_axi_awlock(awlock), .m_axi_awcache(awcache), .m_axi_awprot(awprot), .m_axi_awqos(awqos),
      .m_axi_awvalid(awvalid), .m_axi_awready(aw_ready_i),
      .m_axi_wdata(wdata), .m_axi_wstrb(wstrb), .m_axi_wlast(wlast), .m_axi_wvalid(wvalid), .m_axi_wready(w_ready_i),
      .m_axi_bid(bid_i), .m_axi_bresp(bresp_i), .m_axi_bvalid(bvalid), .m_axi_bready(bready),
      .m_axi_arid(arid), .m_axi_araddr(araddr), .m_axi_arlen(arlen), .m_axi_arsize(arsize), .m_axi_arburst(arburst),
      .m_axi_arlock(arlock), .m_axi_arcache(arcache), .m_axi_arprot(arprot), .m_axi_arqos(arqos),
      .m_axi_arvalid(arvalid), .m_axi_arready(ar_ready_i),
      .m_axi_rid(rid_i), .m_axi_rdata(rdata), .m_axi_rresp(rresp_i), .m_axi_rlast(rlast), .m_axi_rvalid(rvalid),
      .m_axi_rready(rready));

  // ---- The watched byte ----
  logic [63:3] watch_q;
  logic [2:0]  word;                            // its place in a W or R beat
  assign word = watch_q[5:3] & 3'(RATIO - 1);
  logic [7:0]  now_q;
  logic        w_be_q, w_hit_q, w_be, w_hit;    // of the write that is being taken: does it write the
  logic [7:0]  w_data_q, w_data;                // byte in this place of its line; and is that the watched one
  always_comb begin
    w_be = w_be_q && sending_q;
    w_hit = w_hit_q && sending_q;
    w_data = w_data_q;
    if ((addr[5:3] == watch_q[5:3]) && be_i[LANE]) begin
      w_be = 1'b1;
      w_data = data_i[8*LANE +: 8];
      w_hit = addr[63:3] == watch_q[63:3];
    end
  end

  // ---- Writes that are taken, without their B, oldest first ----
  logic [2:0]  opens_q;
  logic [63:0] o_addr_q [4];
  logic [3:0]  o_line_q, o_hit_q;
  logic        push, b_fire;
  logic [2:0]  before_q;                  // so many of them were taken before the last read
  assign push = fire && write && last && in;
  assign b_fire = bvalid && bready;

  // ---- The slave ----
  logic [2:0] aws_q, wlasts_q;            // without a B
  logic [2:0] wbeats_q;                   // of the write whose data come
  logic [2:0] ars_q;                      // reads without their last beat
  logic [3:0] known_q;                    // memory had the watched byte when the AR came, oldest first
  logic [3:0] rbeats_q;                   // sent, of the oldest
  // The oldest read of the window that has not all its R beats.
  logic        handed;                    // the last R beat of the first read that is owed is here
  logic [63:0] r_addr;
  assign handed = (dut.rcnt_q != '0) && dut.rlast_q;
  assign r_addr = q_addr_q[3'(handed)];
  assign bvalid = b_go_i && (aws_q != '0) && (wlasts_q != '0);
  assign rvalid = r_go_i && (ars_q != '0);
  assign rlast = !l_line_q || (rbeats_q == WIDE_BEATS - 1'b1);
  logic       r_here;                     // the watched byte is in this R beat
  if (RATIO == 8) assign r_here = r_addr[63:6] == watch_q[63:6];
  else            assign r_here = (r_addr[63:6] == watch_q[63:6]) &&
                                  ((l_line_q ? rbeats_q[2:0] : r_addr[5:3] >> (LB - 3)) ==
                                   (watch_q[5:3] >> (LB - 3)));
  always_comb begin
    rdata = rdata_i;
    for (int i = 0; i < RATIO; i++) if (r_here && known_q[0] && !q_late_q[3'(handed)] && (word == 3'(i))) rdata[64*i + 8*LANE +: 8] = now_q;
  end

  // No write of the watched byte is on its way.
  logic clean;
  always_comb begin
    clean = 1'b1;
    for (int i = 0; i < 4; i++) if ((3'(i) < opens_q) && o_hit_q[i]) clean = 1'b0;
  end

  // ---- Errors ----
  logic        e_on_q, outside_q, e_on;
  logic [63:0] e_addr_q, e_addr;
  logic [31:0] e_info_q, e_info;
  logic [32:0] e_count_q, e_count;
  logic        b_bad, r_bad;
  assign b_bad = b_fire && ((bresp_i != '0) || (bid_i != '0));
  assign r_bad = rvalid && rready && ((rresp_i != '0) || (rid_i != '0));
  always_comb begin
    e_on = e_on_q && !clear_i;
    e_addr = e_addr_q;
    e_info = clear_i ? 32'd0 : e_info_q;
    e_count = clear_i ? 33'd0 : e_count_q;
    if (b_bad) begin
      if (!e_on) e_addr = o_addr_q[0];
      if (!e_on) e_info = {3'b110, bid_i != '0, bresp_i, 2'd0, 5'd0, {3{o_line_q[0]}}, bid_i};
      e_on = 1'b1;
      e_count = e_count + 1'b1;
    end
    if (outside_q) begin
      if (!e_on) e_addr = t_addr_q;
      if (!e_on) e_info = {1'b1, t_write_q, 6'b101100, 5'd0, {3{t_line_q}}, 16'd0};
      e_on = 1'b1;
      e_count = e_count + 1'b1;
    end
    if (r_bad) begin
      if (!e_on) e_addr = r_addr;
      if (!e_on) e_info = {3'b100, rid_i != '0, rresp_i, 2'd0, 5'd0, {3{l_line_q}}, rid_i};
      e_on = 1'b1;
      e_count = e_count + 1'b1;
    end
    if (e_count[32]) e_count = 33'h0_FFFF_FFFF;
  end

  logic started = 1'b0;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!rst_ni) begin
      {active_q, sending_q, beat_q, answered_q, opens_q, aws_q, wlasts_q, wbeats_q, outside_q} <= '0;
      {owed_q, ars_q, rbeats_q} <= '0;
      {e_on_q, e_info_q, e_count_q} <= '0;
      watch_q <= watch_i;
      now_q <= old_i;
    end else begin
      if (fire) begin
        if (write) {w_be_q, w_data_q, w_hit_q} <= {w_be, w_data, w_hit};
        if (write && in && (addr[63:3] == watch_q[63:3]) && be_i[LANE]) now_q <= w_data;
        if (!sending_q) begin
          active_q <= write;
          t_addr_q <= addr;
          t_write_q <= write;
          t_line_q <= line;
          t_in_q <= in;
        end
        sending_q <= !last;
        beat_q <= sending_q ? beat_q + 1'b1 : 3'd1;
      end
      if ((rsp && !owes) || (fire && sending_q && last)) active_q <= 1'b0;
      if (rsp && owes) answered_q <= rsp_last ? '0 : answered_q + 1'b1;
      if (rsp && rsp_last && owes) begin
        for (int i = 0; i < 4; i++) q_addr_q[i] <= q_addr_q[i+1];
        q_in_q <= q_in_q >> 1;
        q_late_q <= q_late_q >> 1;
      end
      if (fire && write && in && (addr[63:3] == watch_q[63:3]) && be_i[LANE]) q_late_q <= '1;
      if (fire && !write) begin
        q_addr_q[owed_q - 3'(rsp && rsp_last && owes)] <= addr;
        q_in_q[owed_q - 3'(rsp && rsp_last && owes)] <= in;
        q_late_q[owed_q - 3'(rsp && rsp_last && owes)] <= 1'b0;
        {l_addr_q, l_line_q, l_in_q, l_inst_q} <= {addr, line, in, inst_i};
        before_q <= opens_q - 3'(b_fire);
      end else if (b_fire && (before_q != '0)) before_q <= before_q - 1'b1;
      owed_q <= owed_q + 3'(fire && !write) - 3'(rsp && rsp_last && owes);
      outside_q <= fire && !sending_q && !in;
      // Open writes.
      opens_q <= opens_q + 3'(push) - 3'(b_fire);
      if (b_fire) begin
        for (int i = 0; i < 3; i++) o_addr_q[i] <= o_addr_q[i+1];
        o_line_q <= o_line_q >> 1;
        o_hit_q <= o_hit_q >> 1;
      end
      if (push) begin
        o_addr_q[2'(opens_q - 3'(b_fire))] <= sending_q ? t_addr_q : addr;
        o_line_q[2'(opens_q - 3'(b_fire))] <= line;
        o_hit_q[2'(opens_q - 3'(b_fire))] <= w_hit;
      end
      // The slave.
      aws_q <= aws_q + 3'(awvalid && aw_ready_i) - 3'(b_fire);
      wlasts_q <= wlasts_q + 3'(wvalid && w_ready_i && wlast) - 3'(b_fire);
      if (wvalid && w_ready_i) wbeats_q <= wlast ? '0 : wbeats_q + 1'b1;
      if (rvalid && rready) begin
        rbeats_q <= rlast ? '0 : rbeats_q + 1'b1;
        if (rlast) known_q <= known_q >> 1;
      end
      if (arvalid && ar_ready_i) known_q[2'(ars_q - 3'(rvalid && rready && rlast))] <= clean;
      ars_q <= ars_q + 3'(arvalid && ar_ready_i) - 3'(rvalid && rready && rlast);
      {e_on_q, e_addr_q, e_info_q, e_count_q} <= {e_on, e_addr, e_info, e_count};
    end
  end

  // ---- What was offered to the slave and not taken ----
  logic aw_waits_q, w_waits_q, ar_waits_q;
  logic [76:0] aw, aw_q, ar, ar_q;
  logic [DW+DW/8:0] w, w_q;
  assign aw = {awaddr, awlen, awsize, awburst};
  assign ar = {araddr, arlen, arsize, arburst};
  assign w = {wdata, wstrb, wlast};
  always_ff @(posedge clk_i) begin
    aw_waits_q <= rst_ni && awvalid && !aw_ready_i;
    w_waits_q <= rst_ni && wvalid && !w_ready_i;
    ar_waits_q <= rst_ni && arvalid && !ar_ready_i;
    {aw_q, ar_q, w_q} <= {aw, ar, w};
  end

  // The write whose AW and W are on their way: the one that is being taken, else the youngest.
  logic [1:0]  young;
  logic [63:0] v_addr;
  logic        v_line, taking;
  assign young = 2'(opens_q - 1'b1);
  assign taking = active_q && t_write_q && sending_q && t_in_q;
  assign v_addr = taking ? t_addr_q : o_addr_q[young];
  assign v_line = taking || o_line_q[young];
  // Its W beat number wbeats_q has the watched place.
  logic        w_here;
  if (RATIO == 8) assign w_here = 1'b1;
  else assign w_here = (v_line ? wbeats_q : v_addr[5:3] >> (LB - 3)) == (watch_q[5:3] >> (LB - 3));

  logic [63:0] beat_addr;
  assign beat_addr = l_line_q ? {q_addr_q[0][63:6], answered_q[2:0], 3'd0} : q_addr_q[0];
  logic [3:0] beats;
  assign beats = l_line_q ? 4'd8 : 4'd1;
  // The read that was taken last, and how many of the window are owed.
  logic       outside, late;                  // that one gets zeros; q_late_q of it
  logic [2:0] windows;
  assign outside = owes && !l_in_q;
  assign late = q_late_q[3'(owed_q - 1'b1)];
  assign windows = owed_q - 3'(outside);

  logic [5:0] flushed;                        // words of the line that is being taken, in W beats so far
  assign flushed = (6'(wbeats_q) + 6'(dut.wvalid_q)) * 6'(RATIO);

  // Byte LANE of each word.
  logic [RATIO-1:0]      w_strobe, g_strobe;
  logic [RATIO-1:0][7:0] w_byte, g_byte, r_byte;
  for (genvar i = 0; i < RATIO; i++) begin : g_word
    assign w_strobe[i] = wstrb[8*i + LANE];
    // Only locked lanes belong to the partial beat. WVALID owns the whole bank.
    assign g_strobe[i] = dut.filled_q[i] && dut.gstrb_q[8*i + LANE];
    always_comb if (started && rst_ni)
      h_filled: assert (dut.filled_q[i] == (taking && (3'(i) < (beat_q & 3'(RATIO - 1)))));
    assign w_byte[i] = wdata[64*i + 8*LANE +: 8];
    assign g_byte[i] = dut.gdata_q[64*i + 8*LANE +: 8];
    assign r_byte[i] = dut.rbuf_q[64*i + 8*LANE +: 8];
    always_comb if (started && rst_ni && (4'(i) >= 4'(dut.rcnt_q))) h_behind: assert (dut.rbuf_q[64*i +: 64] == '0);
  end

  // The state of the bridge for the induction.
  localparam logic [2:0] IDLE = 3'd0, WR = 3'd1, WB = 3'd2, ORD = 3'd3, OWR = 3'd4;
  logic [2:0] at;                             // of the watched word in rbuf_q, if it is there
  logic       in_read;                        // it is in the line or the word that is read
  assign at = l_line_q ? 3'(watch_q[5:3] - answered_q[2:0]) : 3'd0;
  assign in_read = (q_addr_q[0][63:6] == watch_q[63:6]) && (l_line_q || (q_addr_q[0][5:3] == watch_q[5:3]));

  always_comb if (started && rst_ni) begin
    // The bus.
    a_answer:  assert (!rsp || (owes ? rsp_last == (answered_q == beats - 1'b1) : active_q && !sending_q && rsp_last));
    if (rsp && owes && q_in_q[0] && (beat_addr[63:3] == watch_q[63:3]) && !q_late_q[0])
      a_read:  assert (rsp_data[8*LANE +: 8] == now_q);
    if (rsp && owes && !q_in_q[0]) a_zero: assert (rsp_data == '0);
    if (active_q && !sending_q) begin
      if (!t_in_q) a_at_once: assert (rsp);
      else if (rsp) a_single: assert (opens_q == '0);
    end
    if (!active_q)
      a_ready: assert (ready == (!quiesce_i && !outside &&
                                 !(write ? (opens_q == 3'd4) || awvalid || wvalid : (dut.reads_q == 3'd4) || dut.arvalid_q)));
    a_idle:    assert (idle == (!active_q && !owes && (opens_q == '0)));
    if (idle)  a_silent: assert (!awvalid && !wvalid && !arvalid && !rsp && (ars_q == '0) && (aws_q == '0) && (wlasts_q == '0));
    // AXI.
    if (aw_waits_q) a_aw_stays: assert (awvalid && (aw == aw_q));
    if (w_waits_q)  a_w_stays:  assert (wvalid && (w == w_q));
    if (ar_waits_q) a_ar_stays: assert (arvalid && (ar == ar_q));
    if (awvalid) begin
      a_aw:    assert ((aws_q == opens_q + 3'(taking) - 1'b1) && (awburst == 2'b01) &&
                       (awaddr == ((v_addr - BASE) & ~(v_line ? 64'd63 : 64'd7))) &&
                       (awlen == (v_line ? 8'(WIDE_BEATS - 1'b1) : 8'd0)) && (awsize == (v_line ? 3'(LB) : 3'd3)));
    end
    if (wvalid) begin
      a_w:     assert (((opens_q != '0) || taking) && (wlasts_q == opens_q - 3'(!taking)) &&
                       (wlast == (4'(wbeats_q) == (v_line ? WIDE_BEATS - 1'b1 : 4'd0))));
      if (w_here) begin
        a_w_strobe: assert (w_strobe[word] == w_be_q);
        if (w_be_q) a_w_data: assert (w_byte[word] == w_data_q);
      end
    end
    if (arvalid) begin
      a_ar:    assert (owes && l_in_q && (3'(ars_q + 1'b1) == windows - 3'(handed)) && (arburst == 2'b01) &&
                       (araddr == ((l_addr_q - BASE) & ~(l_line_q ? 64'd63 : 64'd7))) && (arprot == {l_inst_q, 2'b00}) &&
                       (arlen == (l_line_q ? 8'(WIDE_BEATS - 1'b1) : 8'd0)) && (arsize == (l_line_q ? 3'(LB) : 3'd3)));
      if (!l_line_q) a_alone: assert (opens_q == '0);
    end
    a_b:       assert (bready && (opens_q <= 3'd4));
    if (rvalid && (dut.rcnt_q <= 1)) a_r: assert (rready);
    // Errors.
    a_errors:  assert ((err == e_on_q) && (err_count == e_count_q[31:0]) && (err_info == e_info_q) &&
                       (!e_on_q || (err_addr == e_addr_q)));
  end

  // ---- Facts for the induction ----
  for (genvar i = 0; i < 4; i++) begin : g_place
    logic [1:0] p;                            // of the write number i
    assign p = dut.oldest_q + 2'(i);
    always_comb if (started && rst_ni) begin
      h_open:  assert (dut.open_q[p] == (3'(i) < opens_q));
      if (3'(i) < opens_q) begin
        h_place: assert ((dut.open_line_q[p] == o_addr_q[i][17:6]) &&
                         (dut.txn_ram[{1'b0, p}] == {o_line_q[i], o_addr_q[i]}));
        h_hit:   assert (!o_hit_q[i] || (o_addr_q[i][63:6] == watch_q[63:6]));
      end
      if (dut.arvalid_q)
        h_wait: assert ((dut.wait_q[p] == ((3'(i) < before_q) &&
                                           (!l_line_q || (o_addr_q[i][17:6] == l_addr_q[17:6])))) &&
                        ((3'(i) >= opens_q) || (3'(i) < before_q) || !o_hit_q[i] || late));
    end
  end
  // The reads of the window that have not all their R beats, oldest first.
  for (genvar i = 0; i < 4; i++) begin : g_read
    logic [1:0] p;                            // of the read number i
    logic [2:0] n;                            // among those that are owed
    assign p = dut.rd_oldest_q + 2'(i);
    assign n = 3'(i) + 3'(handed);
    always_comb if (started && rst_ni && (3'(i) < dut.reads_q)) begin
      h_queue: assert (q_in_q[n] && (dut.txn_ram[{1'b1, p}] == {l_line_q, q_addr_q[n]}));
      if ((3'(i) < ars_q) && (q_addr_q[n][63:6] == watch_q[63:6]) && !q_late_q[n]) h_known: assert (known_q[i]);
    end
  end
  always_comb if (started && rst_ni) begin
    h_state: assert (!active_q ? (dut.st_q == (outside ? ORD : IDLE)) && !dut.ack_q :
                     sending_q ? (dut.st_q == (t_in_q ? WR : OWR)) && !dut.ack_q :
                     !t_in_q ? (dut.st_q == IDLE) && dut.ack_q :
                     dut.ack_q ? (dut.st_q == IDLE) && (opens_q == '0) : (dut.st_q == WB));
    h_sending: assert ((sending_q ? active_q && t_line_q && (beat_q != '0) : !active_q || !t_line_q) &&
                       (!active_q || (t_write_q && !outside && (t_line_q || !owes))) &&
                       (!active_q || !t_line_q || (t_addr_q[5:0] == '0)) &&
                       (!active_q || (t_in_q == ((t_addr_q >= BASE) && ((t_addr_q - BASE) < SIZE)))));
    h_reads:   assert (!owes || ((!l_line_q || (l_addr_q[5:0] == '0)) &&
                                 (l_in_q == ((l_addr_q >= BASE) && ((l_addr_q - BASE) < SIZE))) &&
                                 (!outside || (!t_write_q && (t_addr_q == l_addr_q) && (t_line_q == l_line_q) && !t_in_q))));
    if (dut.arvalid_q)
      h_before: assert ((l_line_q ? before_q <= opens_q : (before_q == opens_q) && !active_q) && (!taking || !w_hit_q || late));
    h_opens:   assert ((opens_q <= (taking ? 3'd3 : 3'd4)) && (dut.put_q == 2'(dut.oldest_q + opens_q[1:0])));
    if (active_q && (outside_q || taking))
      h_txn:   assert (dut.txn_ram[{1'b0, dut.put_q}] == {t_line_q, t_addr_q});
    if (outside)
      h_txn_r: assert (dut.txn_ram[{1'b1, dut.rd_put_q}] == {l_line_q, l_addr_q});
    h_outside: assert ((dut.out_q == outside_q) &&
                       (!outside_q || ((active_q || outside) && (active_q == t_write_q) && !t_in_q && (dut.out_write_q == t_write_q))));
    h_errors:  assert (!e_count_q[32]);
    // Writes on the AXI side.
    h_aw:      assert ((4'(aws_q) + 4'(dut.awvalid_q)) == (4'(opens_q) + 4'(taking)));
    h_w:       assert (((4'(wlasts_q) + 4'(dut.wvalid_q && dut.wlast_q)) == 4'(opens_q)) &&
                       (!dut.wvalid_q || (dut.wlast_q == !taking)));
    if (!taking && !dut.wvalid_q) h_wbeats: assert (wbeats_q == '0);
    if (active_q && t_write_q && !t_in_q) h_dropped: assert (!dut.awvalid_q && !dut.wvalid_q);
    if (taking) begin
      h_taken: assert (6'(beat_q) >= flushed);
      h_beats: assert ((6'(beat_q) - flushed) < 6'(RATIO));
      h_line:  assert (dut.open_line_q[dut.put_q] == t_addr_q[17:6]);
      h_hits:  assert ((w_hit_q == (w_be_q && (t_addr_q[63:6] == watch_q[63:6]))) &&
                       (!w_be_q || (beat_q > watch_q[5:3])));
    end
    // The words that are gathered for the next W beat.
    if (!taking || ((beat_q & 3'(RATIO - 1)) == '0)) h_empty: assert (!g_strobe[word]);
    else if ((watch_q[5:3] >> (LB - 3)) == (beat_q >> (LB - 3)))
      h_gather: assert ((g_strobe[word] == w_be_q) &&
                        (!w_be_q || (g_byte[word] == w_data_q)));
    // The reads.
    h_owed:    assert ((owed_q <= 3'd5) && (3'(dut.reads_q) == windows - 3'(handed)) && (windows >= 3'(handed)) &&
                       (dut.reads_q <= 3'd4) && ((4'(ars_q) + 4'(dut.arvalid_q)) == 4'(dut.reads_q)) &&
                       (dut.rd_put_q == 2'(dut.rd_oldest_q + dut.reads_q[1:0])) &&
                       (!outside || (dut.reads_q <= 3'd3)));
    if (dut.arvalid_q) h_ar: assert (l_in_q && (araddr == ((l_addr_q - BASE) & ~(l_line_q ? 64'd63 : 64'd7))));
    if (outside) h_zeros: assert (dut.ocnt_q == ((owed_q == 3'd1) ? beats - answered_q : beats));
    if (owes) begin
      h_first: assert ((answered_q < beats) && ((owed_q == 3'd1) || l_line_q) &&
                       (q_addr_q[3'(owed_q - 1'b1)] == l_addr_q) && (q_in_q[3'(owed_q - 1'b1)] == l_in_q));
      h_asked: assert ((dut.rd_line_q == l_line_q) && (dut.inst_q == l_inst_q) &&
                       (3'(dut.rd_lane_q) == (l_addr_q[5:3] & 3'(RATIO - 1))));
    end else h_none: assert ((dut.rcnt_q == '0) && (answered_q == '0));
    h_rbeats:  assert ((rbeats_q < (l_line_q ? WIDE_BEATS : 4'd1)) && ((ars_q != '0) || (rbeats_q == '0)));
    h_here:    assert ((dut.here_q == (dut.rcnt_q != '0)) && (!dut.zeros_q || (outside && (owed_q == 3'd1))));
    // The words of the R beat that is here belong to the first read.
    h_words:   assert ((4'(dut.rcnt_q) <= 4'(RATIO)) &&
                       ((handed ? 4'(answered_q + 4'(dut.rcnt_q)) == beats :
                         (windows == '0) ? dut.rcnt_q == '0 :
                         4'(answered_q + 4'(dut.rcnt_q)) == (l_line_q ? 4'(rbeats_q * 4'(RATIO)) : 4'd0))) &&
                       (!handed || ((rbeats_q == '0) && q_in_q[0])));
    if ((dut.rcnt_q != '0) && in_read && !q_late_q[0] && (4'(at) < 4'(dut.rcnt_q)) &&
        (!l_line_q || (watch_q[5:3] >= answered_q[2:0])))
      h_data:  assert (r_byte[at] == now_q);
    c_wait:    cover (dut.arvalid_q && !arvalid && l_line_q);
    c_beside:  cover (arvalid && l_line_q && (opens_q != '0));
    c_writes:  cover ((opens_q == 3'd2) && fire && write);
    c_past:    cover (push && line && owes && q_late_q[0] && !dut.arvalid_q);
    c_read:    cover (rsp && owes && q_in_q[0] && !q_late_q[0] && (beat_addr[63:3] == watch_q[63:3]) && (opens_q != '0));
    c_two:     cover (b_bad && r_bad && !e_on_q);
    c_reads:   cover ((dut.reads_q == 3'd4) && valid && !write);
    c_no_gap:  cover (rsp && rsp_last && rvalid && rready);
    c_between: cover (outside && (owed_q == 3'd3));
    c_idle:    cover (idle && w_hit_q && t_write_q);
  end
endmodule
`default_nettype wire
