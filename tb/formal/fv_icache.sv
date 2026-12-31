// Instruction cache before fetching ahead (#178). Watch one arbitrary
// doubleword. Memory may return different data on every beat. A cached
// response must match a read of that word since the last FENCE.I, even if
// the fence interrupted a fill. A device access must be a single, exact,
// non-speculative read. Stalls and invalidations may last forever, so this
// checks safety, not eventual completion.
//
// Two sets and two ways. The high half of the 10-bit address space is RAM
// when caching is enabled. Cache enable is a fixed strap. Fetch addresses
// are 32-bit aligned. fv_mbus answers accepted reads in order with arbitrary
// stalls. Invalidation takes effect on the following cycle.
`default_nettype none
module fv_icache import slop_cache_pkg::*; #(
    parameter int unsigned LINE_BYTES = 16
) (
    input wire        clk_i,
    input wire        rst_ni,
    input wire        cache_en_i,
    input wire        inval_i,
    input wire        req_valid_i,
    input wire [9:2]  req_addr_i,
    input wire        req_spec_i,
    input wire        ready_i,
    input wire        go_i,
    input wire [63:0] data_i,
    input wire [9:3]  watch_i
);
  localparam int O = $clog2(LINE_BYTES);
  localparam int BEATS = LINE_BYTES / 8;
  logic started = 1'b0;
  logic [9:3] watch;
  logic cache_en;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!started) begin
      watch <= watch_i;
      cache_en <= cache_en_i;
    end
  end

  logic ready, valid, wide, miss;
  logic [63:0] data;
  logic req, taken, rsp, last, reading;
  logic [63:0] addr;
  logic [7:0] len, be;
  logic [9:0] returned;
  slop_icache #(.SETS(2), .WAYS(2), .LINE_BYTES(LINE_BYTES),
                .C0_BASE(64'h200), .C0_SIZE(64'h200)) dut (
      .clk_i, .rst_ni, .cache_en_i(cache_en), .inval_i,
      .req_valid_i, .req_addr_i({54'd0, req_addr_i, 2'b00}), .req_spec_i,
      .req_ready_o(ready), .rsp_valid_o(valid), .rsp_rdata_o(data),
      .rsp_wide_o(wide), .miss_o(miss),
      .bus_req_valid_o(req), .bus_req_ready_i(taken), .bus_req_addr_o(addr),
      .bus_req_len_o(len), .bus_req_be_o(be), .bus_rsp_valid_i(rsp),
      .bus_rsp_rdata_i(data_i), .bus_rsp_last_i(last));
  fv_mbus #(.AW(10)) bus (
      .clk_i, .rst_ni, .check_i(started), .ready_i, .go_i,
      .req_valid_i(req), .req_write_i(1'b0), .req_addr_i(addr), .req_len_i(len),
      .req_wdata_i('0), .req_be_i(be), .req_last_i(1'b1), .req_ready_o(taken),
      .rsp_valid_o(rsp), .rsp_last_o(last), .rsp_read_o(reading), .rsp_addr_o(returned));

  // Independent scoreboards for the core, single-beat reads, and the watched word.
  wire accept = req_valid_i && ready;
  wire ram = cache_en && req_addr_i[9];
  logic busy_q, device_q, issued_q, answered_q, fresh_q, fence_q;
  logic [9:2] fetch_q;
  logic [63:0] word_q, single_q;
  always_ff @(posedge clk_i) begin
    fence_q <= rst_ni && inval_i;
    if (!rst_ni) begin
      busy_q <= 0;
      issued_q <= 0;
      answered_q <= 0;
    end else begin
      if (accept) begin
        busy_q <= 1;
        fetch_q <= req_addr_i;
        device_q <= !ram;
      end else if (valid) busy_q <= 0;
      if (req && taken && len == 0) issued_q <= 1;
      if (rsp && issued_q) begin
        issued_q <= 0;
        answered_q <= 1;
        single_q <= data_i;
      end
      if (valid) answered_q <= 0;
    end
    if (!rst_ni || inval_i) fresh_q <= 0;
    else if (rsp && !issued_q && returned[9:3] == watch) begin
      fresh_q <= 1;
      word_q <= data_i;
    end
  end
  always_comb if (started && rst_ni) begin
    if (fence_q) a_empty: assert (dut.row_q == 0 && dut.lk_valid_q == 0);
    if (accept) begin
      a_one: assert (!busy_q || valid);
      a_spec: assert (ram || !req_spec_i);
    end
    if (req) begin
      a_owner: assert (busy_q && !issued_q && !answered_q);
      if (device_q) begin
        a_single: assert (len == 0 && addr == {54'd0, fetch_q, 2'b00} &&
                          be == (fetch_q[2] ? 8'hf0 : 8'h0f));
      end else begin
        a_line: assert (len == 8'(BEATS-1) && addr == {54'd0, fetch_q[9:O], O'(0)} &&
                        be == 8'hff && cache_en && addr[9]);
      end
    end
    if (valid) begin
      a_answer: assert (busy_q && wide == !device_q);
      if (device_q) begin
        a_exact: assert (answered_q && data == single_q);
      end else if (fetch_q[9:3] == watch) begin
        a_fresh: assert (fresh_q && data == word_q);
      end
    end
  end

  // Facts for induction. The arrays have no reset. Check data only when
  // the tag and both levels of validity say this is the watched line.
  typedef enum logic [3:0] {
    S_IDLE, S_LOOKUP, S_FILL_REQ, S_FILL, S_REPLAY, S_UNC_REQ, S_UNC_RSP,
    S_UNC_DONE, S_RD
  } state_e;
  state_e state;
  assign state = state_e'(dut.state_q);
  wire [55:0] pa = {46'd0, fetch_q, 2'b00};
  wire [55:3] watched = {46'd0, watch};
  wire [O-4:0] cnt = dut.cnt_q;
  wire [1:0] row = dut.valid_ram[pa[O]] & {2{dut.row_q[pa[O]]}};
  logic [1:0][54-O:0] tags;
  logic [1:0][63:0] words;
  for (genvar w = 0; w < 2; w++) begin : g_way
    assign tags[w] = dut.g_way[w].u_tag.mem_q[pa[O]];
    assign words[w] = dut.g_way[w].u_data.mem_q[watch[O:3]];
    wire [54-O:0] stored = dut.g_way[w].u_tag.mem_q[watch[O]];
    wire holds = dut.row_q[watch[O]] && dut.valid_ram[watch[O]][w] && stored == watched[55:O+1];
    always_comb if (started && rst_ni) begin
      if (holds) h_value: assert (fresh_q && words[w] == word_q);
      if (state inside {S_FILL_REQ, S_FILL, S_REPLAY})
        h_miss: assert (!row[w] || tags[w] != pa[55:O+1]);
      if (state == S_LOOKUP && row[w]) begin
        h_tag: assert (dut.tag_rdata[w] == tags[w]);
        if (fetch_q[9:3] == watch) h_data: assert (dut.data_rdata[w] == words[w]);
      end
    end
    if (SRAM_OREG) begin : g_oreg
      always_comb if (started && rst_ni && state == S_RD && row[w]) begin
        h_tag_pipe: assert (dut.g_way[w].u_tag.g_oreg.rv_q &&
                            dut.g_way[w].u_tag.rd_q == tags[w]);
        if (fetch_q[9:3] == watch)
          h_data_pipe: assert (dut.g_way[w].u_data.g_oreg.rv_q &&
                               dut.g_way[w].u_data.rd_q == words[w]);
      end
    end
  end
  for (genvar i = 0; i < 2; i++) begin : g_set
    always_comb if (started && rst_ni && dut.row_q[i] && &dut.valid_ram[i])
      h_unique: assert (dut.g_way[0].u_tag.mem_q[i] != dut.g_way[1].u_tag.mem_q[i]);
  end

  // Show that a fence can interrupt a fill and a second read can supply
  // a different instruction to the original fetch.
  logic retry_q;
  logic [63:0] discarded_q;
  // A completed, uninterrupted line must answer after the replay read
  // and the optional SRAM output register. A fence can force a retry.
  logic interrupted_q;
  logic [2:0] replay_q;
  always_ff @(posedge clk_i) begin
    if (!rst_ni || !(state inside {S_FILL_REQ, S_FILL})) interrupted_q <= 1'b0;
    else if (inval_i) interrupted_q <= 1'b1;
    if (!rst_ni || inval_i) replay_q <= '0;
    else replay_q <= {replay_q[1:0], state == S_FILL && rsp && last && !interrupted_q};
  end
  always_ff @(posedge clk_i) begin
    if (!rst_ni || valid) retry_q <= 0;
    else if (state == S_FILL && rsp && inval_i && returned[9:3] == fetch_q[9:3]) begin
      retry_q <= 1;
      discarded_q <= data_i;
    end
  end
  always_comb if (started && rst_ni) begin
    h_state: assert (state <= (SRAM_OREG ? S_RD : S_UNC_DONE) && busy_q == (state != S_IDLE));
    if (busy_q) begin
      h_addr: assert (dut.r_addr_q == {8'd0, pa} && dut.lk_valid_q == row);
      h_device: assert (device_q == !(cache_en && pa[9]) &&
                        device_q == (state inside {S_UNC_REQ, S_UNC_RSP, S_UNC_DONE}));
    end
    h_pending: assert (issued_q == (state == S_UNC_RSP) && answered_q == (state == S_UNC_DONE));
    if (answered_q) h_single: assert (dut.unc_rdata_q == single_q);
    h_bus: assert (!bus.burst_q && bus.owes_q == (state inside {S_UNC_RSP, S_FILL}));
    if (state == S_FILL_REQ) h_start: assert (cnt == 0);
    if (state inside {S_FILL_REQ, S_FILL, S_REPLAY})
      h_interrupted: assert (dut.fill_kill_q == interrupted_q);
    if (state == S_FILL) begin
      h_beat: assert (reading && bus.left_q == 8'(BEATS-1) - 8'(cnt) &&
                      returned == {pa[9:O], cnt, 3'b000});
      if (!dut.fill_kill_q && fetch_q[9:O] == watch[9:O] && watch[O-1:3] < cnt)
        h_filled: assert (fresh_q && words[dut.victim_q] == word_q);
    end
    if (state inside {S_FILL, S_REPLAY}) begin
      h_hidden: assert (!row[dut.victim_q]);
      h_staged_tag: assert (tags[dut.victim_q] == pa[55:O+1]);
    end
    if (state == S_REPLAY) begin
      h_publish: assert (dut.row_we && dut.row[dut.victim_q] == !dut.fill_kill_q);
      if (!dut.fill_kill_q && fetch_q[9:O] == watch[9:O])
        h_complete: assert (fresh_q && words[dut.victim_q] == word_q);
    end
    if (replay_q[0]) h_replay: assert (state == S_REPLAY && !dut.fill_kill_q);
    if (SRAM_OREG && replay_q[1])
      h_pipe: assert (state == S_RD && row[dut.victim_q] && tags[dut.victim_q] == pa[55:O+1]);
    if (replay_q[SRAM_OREG ? 2 : 1]) a_replay_latency: assert (valid && wide);
    c_replay: cover (replay_q[SRAM_OREG ? 2 : 1] && valid && wide);
    if (issued_q) h_once: assert (reading && last && returned == pa[9:0]);
    c_hit: cover (valid && accept && fetch_q[9:3] == watch && wide);
    c_device: cover (valid && !wide && cache_en && fetch_q[2]);
    c_stall: cover (bus.waits_q && taken && len != 0);
    c_kill: cover (rsp && last && state == S_FILL && dut.fill_kill_q && !inval_i);
    c_retry: cover (retry_q && valid && wide && fetch_q[9:3] == watch && discarded_q != data);
  end
endmodule
`default_nettype wire
