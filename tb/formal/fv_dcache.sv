// slop_dcache, the way of every store: a load gets the bytes that the last
// store before it wrote, through the store buffer, the look-ahead, misses
// and the write-back buffer; FENCE.I leaves memory up to date; and an access
// to a device reaches the bus exactly once, in program order, and behind the
// write-back of every line that has left the cache before it.
//
// One byte of the address space, any one, is watched: watch_word is chosen
// freely during the first reset, LANE is its place in the 8 bytes. arch_q is
// what the program must see there, mem_q what memory holds.
//
// The caches are small (2 sets, 2 ways, 16 bytes a line), so that lines fight
// for the same places, and the addresses are 8 bits: 0x80 and up is
// cacheable, below are devices.
//
// Assumptions, all on inputs:
//   - the memory bus answers as its protocol says (fv_mbus) and memory
//     returns what was written to it
//   - req_may_i is high with every request that is no LOOK
//   - cache_en_i does not change (a strap)
`default_nettype none
module fv_dcache import slop_cache_pkg::*; #(
    parameter int unsigned LANE = 0
) (
    input wire        clk_i,
    input wire        rst_ni,
    input wire        req_valid_i,
    input wire [7:0]  req_addr_i,
    input wire [1:0]  req_op_i,
    input wire [63:0] req_wdata_i,
    input wire [7:0]  req_be_i,
    input wire        may_early_i,       // req_may_i without a request
    input wire        req_fast_i,
    input wire        pre_valid_i,
    input wire        pre_load_i,
    input wire [11:0] pre_addr_i,
    input wire        bus_ready_i,
    input wire        bus_go_i,
    input wire [63:0] bus_any_i,         // what memory returns elsewhere
    input wire [4:0]  watch_word_i,
    input wire        cache_en_i
);
  logic       started = 1'b0;            // the first reset is over
  logic [4:0] watch_word;
  logic       cache_en;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!started) begin
      watch_word <= watch_word_i;
      cache_en <= cache_en_i;
    end
  end
  logic        req_ready, rsp_valid, miss_unused;
  logic [63:0] rsp_rdata;
  logic        bus_valid, bus_ready, bus_write, bus_last, bus_rsp, bus_rsp_last, bus_rsp_read;
  logic [63:0] bus_addr, bus_wdata, bus_rdata;
  logic [7:0]  bus_len, bus_be, bus_rsp_addr;
  logic looks;                             // it is over in the cycle of its request
  assign looks = req_op_i == DOP_LOOK;
  slop_dcache #(
      .SETS(2), .WAYS(2), .LINE_BYTES(16), .C0_BASE(64'h80), .C0_SIZE(64'h80)
  ) dut (
      .clk_i, .rst_ni, .cache_en_i(cache_en),
      .req_valid_i, .req_ready_o(req_ready), .req_addr_i({56'd0, req_addr_i}), .req_op_i,
      .req_wdata_i, .req_be_i, .req_may_i((req_valid_i && !looks) || may_early_i), .req_fast_i,
      .pre_valid_i, .pre_load_i, .pre_addr_i, .rsp_valid_o(rsp_valid), .miss_o(miss_unused),
      .rsp_rdata_o(rsp_rdata),
      .bus_req_valid_o(bus_valid), .bus_req_ready_i(bus_ready), .bus_req_addr_o(bus_addr),
      .bus_req_write_o(bus_write), .bus_req_len_o(bus_len), .bus_req_wdata_o(bus_wdata),
      .bus_req_be_o(bus_be), .bus_req_last_o(bus_last), .bus_rsp_valid_i(bus_rsp),
      .bus_rsp_rdata_i(bus_rdata), .bus_rsp_last_i(bus_rsp_last));

  fv_mbus bus (
      .clk_i, .rst_ni, .check_i(started), .ready_i(bus_ready_i), .go_i(bus_go_i),
      .req_valid_i(bus_valid), .req_write_i(bus_write), .req_addr_i(bus_addr),
      .req_len_i(bus_len), .req_wdata_i(bus_wdata), .req_be_i(bus_be), .req_last_i(bus_last),
      .req_ready_o(bus_ready), .rsp_valid_o(bus_rsp), .rsp_last_o(bus_rsp_last),
      .rsp_read_o(bus_rsp_read), .rsp_addr_o(bus_rsp_addr));

  // ---- The request on its way, and what the byte should hold ----
  logic        busy_q, now_v, dev_q;       // dev_q: its device access is still to come
  logic [7:0]  addr_q, be_q, now_addr, now_be;
  logic [1:0]  op_q, now_op;
  logic [63:0] wdata_q;
  logic [7:0]  arch_q, mem_q, old_q;       // old_q: before the last store to it
  logic        accept, bus_beat, device;
  assign accept = req_valid_i && req_ready;
  assign bus_beat = bus_valid && bus_ready;
  assign device = !cache_en || !req_addr_i[7];
  assign now_v = busy_q || accept;         // a hit may answer in the same cycle
  assign now_op = busy_q ? op_q : req_op_i;
  assign now_addr = busy_q ? addr_q : req_addr_i;
  assign now_be = busy_q ? be_q : req_be_i;
  always_comb begin
    bus_rdata = bus_any_i;
    if (bus_rsp_addr[7:3] == watch_word) bus_rdata[LANE*8+:8] = mem_q;
  end
  always_ff @(posedge clk_i) begin
    if (!rst_ni) begin
      busy_q <= 1'b0;
      dev_q <= 1'b0;
      arch_q <= mem_q;                     // a reset loses what only the cache had
    end else begin
      if (accept) begin
        op_q <= req_op_i;
        addr_q <= req_addr_i;
        be_q <= req_be_i;
        wdata_q <= req_wdata_i;
        dev_q <= device && !looks && (req_op_i != DOP_CLEAN);
        if ((req_op_i == DOP_STORE) && (req_addr_i[7:3] == watch_word) && req_be_i[LANE]) begin
          arch_q <= req_wdata_i[LANE*8+:8];
          old_q <= arch_q;
        end
      end
      busy_q <= now_v && !rsp_valid && !(accept && looks);
      if (bus_beat && bus_write && (bus_addr[7:3] == watch_word) && bus_be[LANE])
        mem_q <= bus_wdata[LANE*8+:8];
      if (bus_beat && (bus_len == '0)) dev_q <= 1'b0;
    end
  end

  logic seen_wb_q;                         // for a cover: the byte went out dirty
  always_ff @(posedge clk_i)
    seen_wb_q <= rst_ni && (seen_wb_q || (bus_beat && bus_write && (bus_len != '0) &&
                                          (bus_addr[7:3] == watch_word) && (mem_q != arch_q)));

  logic       open;                        // a store to the byte is still on its way
  logic [7:0] seen;                        // what cache and memory hold now
  assign open = busy_q && (op_q == DOP_STORE) && (addr_q[7:3] == watch_word) && be_q[LANE] &&
                (dev_q || (cache_en && addr_q[7]));
  assign seen = open ? old_q : arch_q;

  always_comb if (started && rst_ni) begin
    a_one_request: assert (!(req_ready && busy_q));
    a_one_answer:  assert (!rsp_valid || now_v);
    if (rsp_valid && ((now_op == DOP_LOAD) || (now_op == DOP_LOOK)) &&
        (now_addr[7:3] == watch_word) && now_be[LANE])
      a_load: assert (rsp_rdata[LANE*8+:8] == arch_q);
    if (rsp_valid && (now_op == DOP_CLEAN)) a_clean: assert (mem_q == arch_q);
    if (rsp_valid && busy_q) a_device_done: assert (!dev_q);
    if (bus_valid && (bus_len == '0)) begin
      a_device_once: assert (dev_q);
      a_device_same: assert ((bus_addr == {56'd0, addr_q}) && (bus_be == be_q) &&
                             (bus_write == (op_q == DOP_STORE)) &&
                             (!bus_write || (bus_wdata == wdata_q)));
    end
    if (bus_valid && (bus_len != '0))
      a_line: assert (cache_en && bus_addr[7] && (bus_write || !dev_q));
    if (bus_valid && (bus_len != '0) && bus_write && (bus_addr[7:3] == watch_word))
      a_write_back: assert (bus_wdata[LANE*8+:8] == seen);
  end

  // ---- How the cache keeps it, for the induction ----
  // Not promises to the outside: they tie the arrays and the state machine to
  // what was followed above. They are proven like the rest.
  localparam int unsigned BEATS = 2;
  typedef enum logic [3:0] {               // as in slop_dcache
    S_IDLE, S_LOOKUP, S_WB_RD, S_FILL_REQ, S_FILL,
    S_REPLAY, S_UNC_REQ, S_UNC_RSP, S_UNC_DONE, S_CLEAN, S_CLEAN_TAG,
    S_RD, S_CLEAN_RD
  } state_e;
  state_e state;
  assign state = state_e'(dut.state_q);
  logic       empty, sending, acking;      // the write-back buffer
  logic [1:0] cnt;                         // beats: read into the buffer, refilled or sent
  assign empty = dut.buf_q == 2'd0;
  assign sending = dut.buf_q == 2'd1;
  assign acking = dut.buf_q == 2'd2;
  assign cnt = dut.cnt_q;
  logic             set, beat, line_set;   // of the watched byte; of the line at work
  logic [50:0]      tag;
  logic [1:0][1:0]  valid, dirty;          // [way][set]
  logic [1:0][1:0][50:0] tags;             // [way][set]
  logic [1:0][3:0][7:0]  cells;            // [way][{set, beat}], the watched lane
  logic [1:0][50:0] tag_read;
  logic [1:0][7:0]  cell_read;
  assign {tag, set, beat} = {48'd0, watch_word};
  for (genvar w = 0; w < 2; w++) begin : g_way
    assign valid[w] = dut.valid_q[w];
    assign tag_read[w] = dut.tag_rdata[w];
    assign cell_read[w] = dut.data_rdata[w][LANE*8+:8];
    for (genvar i = 0; i < 2; i++) begin : g_set
      assign dirty[w][i] = dut.dirty_q[i][w] && dut.valid_q[w][i];
      assign tags[w][i] = dut.g_way[w].u_tag.g_behav.mem_q[i];
    end
    for (genvar i = 0; i < 4; i++) begin : g_beat
      assign cells[w][i] = dut.g_way[w].u_data.g_behav.mem_q[i][LANE*8+:8];
    end
  end

  logic       cleans, victim;
  logic       in_wb, in_unc, in_fill;
  logic [1:0] holds, holds_req;            // the way has the watched line, the requested line
  logic [1:0][7:0] cell_now;               // with the store buffer
  assign cleans = op_q == DOP_CLEAN;
  assign victim = dut.victim_q;
  assign line_set = cleans ? dut.da_q[1] : addr_q[4];
  assign in_wb = state == S_WB_RD;
  assign in_unc = state inside {S_UNC_REQ, S_UNC_RSP, S_UNC_DONE};
  assign in_fill = state inside {S_FILL_REQ, S_FILL};
  always_comb
    for (int w = 0; w < 2; w++) begin
      holds[w] = valid[w][set] && (tags[w][set] == tag);
      holds_req[w] = valid[w][addr_q[4]] && (tags[w][addr_q[4]] == {48'd0, addr_q[7:5]});
      cell_now[w] = (dut.sb_valid_q && dut.sb_way_q[w] && (dut.sb_da_q == {set, beat}) &&
                     dut.sb_be_q[LANE]) ? dut.sb_data_q[LANE*8+:8] : cells[w][{set, beat}];
    end

  // The byte after its line had to make room: leaving, while the new line comes
  // in, then buffered, until its beat is sent. going: S_WB_RD reads its line,
  // which does not count as dirty any more.
  logic       leaving, buffered;
  logic [1:0] going;
  logic [7:0] on_its_way;
  assign leaving = in_fill && dut.vdirty_q && ({dut.vtag_q, addr_q[4]} == {tag, set});
  assign buffered = sending && (dut.buf_line_q == {tag, set}) && (cnt <= 2'(beat));
  for (genvar w = 0; w < 2; w++) assign going[w] = in_wb && (victim == 1'(w)) && (line_set == set);
  always_comb begin
    on_its_way = dut.linebuf_q[beat][LANE*8+:8];
    if (SRAM_SWAP) begin
      if (leaving && ((state == S_FILL_REQ) || (cnt <= 2'(beat)))) on_its_way = cell_now[victim];
      else if ((leaving && (cnt == 2'(beat) + 2'd1)) || ((state == S_REPLAY) && beat))
        on_its_way = cell_read[victim];    // it was replaced just now
    end
  end

  logic lines, value, reads, ahead, cleaned, copied, apart;
  always_comb begin
    lines = 1'b1;
    if (leaving || buffered) value = on_its_way == seen;
    else value = (holds != '0) || (mem_q == seen);
    reads = 1'b1;
    ahead = 1'b1;
    cleaned = 1'b1;
    copied = 1'b1;
    for (int i = 0; i < 2; i++) lines &= !(valid[0][i] && valid[1][i] && (tags[0][i] == tags[1][i]));
    for (int w = 0; w < 2; w++) begin
      for (int i = 0; i < 2; i++) begin
        if (valid[w][i]) lines &= cache_en && (tags[w][i][50:2] == 49'd1);
        if (cleans && (1'(i) < dut.da_q[1])) cleaned &= !dirty[w][i];
      end
      if (holds[w]) value &= (cell_now[w] == seen) && (dirty[w][set] || going[w] || leaving || buffered ||
                                                   (mem_q == seen));
      reads &= tag_read[w] == tags[w][addr_q[4]];
      if (op_q == DOP_LOAD) reads &= cell_read[w] == cells[w][addr_q[4:3]];
      if (dut.e_tag_q) ahead &= tag_read[w] == tags[w][dut.da_q[1]];
      if (dut.e_data_q) ahead &= cell_read[w] == cells[w][dut.da_q];
    end
    // A line that S_WB_RD reads into the buffer.
    for (int b = 0; b < int'(BEATS); b++)
      if (empty && (int'(cnt) > b + 1))
        copied &= dut.linebuf_q[b][LANE*8+:8] == cells[victim][{line_set, 1'(b)}];
    if (empty && (cnt != '0))
      copied &= !dut.sb_valid_q &&
                (cell_read[victim] == cells[victim][{line_set, 1'(cnt - 1'b1)}]);
    // A line that has left the cache is not in it, and is not the new one.
    apart = !(in_fill && dut.vdirty_q) ||
            ((dut.vtag_q != {48'd0, addr_q[7:5]}) &&
             (empty || (dut.buf_line_q != {dut.vtag_q, addr_q[4]})));
    for (int w = 0; w < 2; w++) begin
      if (in_fill && dut.vdirty_q && (1'(w) != victim))
        apart &= !(valid[w][addr_q[4]] && (tags[w][addr_q[4]] == dut.vtag_q));
      if (!empty && !(busy_q && cleans))
        apart &= !(valid[w][dut.buf_line_q[0]] && (tags[w][dut.buf_line_q[0]] == dut.buf_line_q[51:1]));
    end
  end

  always_comb if (started && rst_ni) begin
    h_busy:  assert ((busy_q == (state != S_IDLE)) &&
                     !(state inside {S_RD, S_CLEAN_RD}) &&
                     (state <= S_CLEAN_RD));
    if (busy_q) h_request: assert ((dut.r_addr_q == {56'd0, addr_q}) && (dut.r_op_q == op_q) &&
                                   (dut.r_wdata_q == wdata_q) && (dut.r_be_q == be_q) &&
                                   (op_q != 2'd3));
    if (open) h_open: assert (arch_q == wdata_q[LANE*8+:8]);
    h_lines: assert (lines);
    h_value: assert (value);
    h_apart: assert (apart);
    if (bus_valid && (bus_len == '0))
      a_device_behind: assert ((holds != '0) || (mem_q == seen));
    h_ahead: assert (ahead);
    if (dut.sb_valid_q)
      h_buffer: assert ((dut.sb_way_q inside {2'b01, 2'b10}) &&
                        valid[dut.sb_way_q[1]][dut.sb_da_q[1]] &&
                        (dut.sb_tag_q == tags[dut.sb_way_q[1]][dut.sb_da_q[1]]) &&
                        (dirty[dut.sb_way_q[1]][dut.sb_da_q[1]] ||
                         ((state inside {S_FILL_REQ, S_WB_RD}) && dut.vdirty_q &&
                          (victim == dut.sb_way_q[1]) && (addr_q[4] == dut.sb_da_q[1]))) &&
                        !((state == S_LOOKUP) && (op_q == DOP_STORE)) &&
                        !(state inside {S_FILL, S_REPLAY}));
    if (busy_q) begin
      h_kind:   assert ((in_unc == ((!cache_en || !addr_q[7]) && !cleans)) &&
                        (dev_q == (state == S_UNC_REQ)) &&
                        (in_unc || in_wb || (cleans == (state inside {S_CLEAN, S_CLEAN_TAG}))));
      if (cleans) h_cleaned: assert (cleaned);
      if (cleans && (state != S_CLEAN)) h_clean_now: assert (!dut.sb_valid_q);
      if (state == S_CLEAN_TAG)
        h_clean_tag: assert (dirty[victim][line_set] && (tag_read[victim] == tags[victim][line_set]));
      if (state == S_LOOKUP) h_reads: assert (reads && (dut.da_q == addr_q[4:3]));
      if (!cleans && (in_wb || in_fill)) h_missed: assert (holds_req == '0);
      if (in_fill && dut.vdirty_q)
        h_victim: assert (cache_en && (dut.vtag_q[50:2] == 49'd1));
      if ((state == S_FILL_REQ) && valid[victim][addr_q[4]])
        h_leaves: assert (!dirty[victim][addr_q[4]] && (dut.vtag_q == tags[victim][addr_q[4]]));
    end
    if (in_wb)
      h_going: assert (valid[victim][line_set] && !dirty[victim][line_set] && (dut.vtag_q == tags[victim][line_set]) &&
                       copied && (cleans || (dut.vdirty_q && !SRAM_SWAP)));
    if (state == S_FILL) begin
      h_empty: assert (!valid[victim][addr_q[4]]);
      if ((addr_q[7:4] == watch_word[4:1]) && (cnt > 2'(beat)))
        h_filled: assert (cells[victim][{set, beat}] == mem_q);
    end
    if (sending) h_buffered: assert (cache_en && (dut.buf_line_q[51:3] == 49'd1));

    // Where the bus is.
    h_owes:  assert ((bus.owes_q == (acking || (state inside {S_FILL, S_UNC_RSP}))) &&
                     (bus.burst_q == (sending && (cnt != '0))));
    h_alone: assert ((empty || sending || acking) &&
                     (empty || !(state inside {S_FILL, S_UNC_RSP})));
    h_count: assert ((cnt == '0) || (sending && (cnt < 2'(BEATS)) && (state != S_REPLAY)) ||
                     ((state == S_FILL) && (cnt < 2'(BEATS))) ||
                     (empty && (state == S_WB_RD) && (cnt <= 2'(BEATS))));
    if (bus.burst_q) h_burst: assert ((bus.left_q == '0) &&
                                      (bus.addr_q == {dut.buf_line_q[3:0], 1'b0, 3'd0}));
    if (state == S_FILL)
      h_fill: assert (bus.read_q && (bus.left_q == 8'd1 - 8'(cnt)) &&
                      (bus.addr_q == {addr_q[7:4], cnt[0], 3'd0}));
    if (acking || (state == S_UNC_RSP)) h_single: assert (bus.left_q == '0);
    if (state == S_UNC_RSP)
      h_device: assert ((bus.read_q == (op_q == DOP_LOAD)) && (bus.addr_q == addr_q));
    if ((state == S_UNC_DONE) && (op_q == DOP_LOAD) && (addr_q[7:3] == watch_word))
      h_loaded: assert (dut.unc_rdata_q[LANE*8+:8] == mem_q);

    c_buffer: cover (rsp_valid && accept && (req_op_i == DOP_LOAD) && dut.sb_valid_q &&
                     (req_addr_i[7:3] == watch_word) && (dut.sb_da_q == watch_word[1:0]) &&
                     dut.sb_be_q[LANE]);
    c_back:   cover (seen_wb_q && rsp_valid && (now_op == DOP_LOAD) && (now_addr[7:3] == watch_word));
    c_clean:  cover (seen_wb_q && rsp_valid && (now_op == DOP_CLEAN));
    c_device: cover (rsp_valid && (now_op == DOP_STORE) && !now_addr[7] && cache_en);
    // While a line is in the write-back buffer: the program wants it again, a
    // second dirty line has to go, a device access, FENCE.I, a hit.
    c_old_line:   cover (accept && !empty && (dut.buf_line_q == {tag, set}) &&
                         (req_addr_i[7:4] == watch_word[4:1]) && (req_op_i != DOP_CLEAN));
    c_second:     cover ((state == S_FILL_REQ) && dut.vdirty_q && sending);
    c_device_waits: cover ((state == S_UNC_REQ) && sending);
    c_clean_waits:  cover (accept && (req_op_i == DOP_CLEAN) && sending);
    c_hit_behind:   cover (accept && rsp_valid && sending);
    c_look:         cover (accept && looks && rsp_valid);
    c_look_miss:    cover (accept && looks && !rsp_valid && req_fast_i && cache_en);
  end
endmodule
`default_nettype wire
