// Second-level cache on the memory bus ("mbus", protocol in
// rtl/core/slop_cpu.sv), between the SoC's RAM port and the AXI bridge
// (#160, docs/CORE.md "Second-level cache"). Both L1 caches sit in front
// of it. Write-back, write-allocate, physically tagged, 64-byte lines,
// up to four line reads in flight if they miss in different sets and
// replace clean or invalid lines. Answers always come in request order.
//
// s_* is the bus from the SoC, m_* the one to memory.
//
//   Line read (L1 refill)      hit: from the cache. Miss: the beats go to
//                              the L1 as they arrive, then into the cache.
//   Line write (L1 write-back) always into the cache; a miss reads
//                              nothing from memory, the line is complete.
//                              No answer.
//   Single beat (uncached)     hit: reads or writes the cached line.
//                              Miss: goes to memory, nothing is cached.
//   Outside [MEM_BASE, MEM_BASE + MEM_SIZE): goes to memory (the bridge
//                              records the error).
// A dirty victim is written back after the request has been answered.
//
// Arrays: the tags of a set are read first, then the data of the way that
// matches, one whole line wide: 8 UltraRAMs side by side, so 1 MiB is
// 8 x 4 of them. Every array output is a register, and so is every array
// input's source: a request is registered before it reaches an array.
// First data beat of an uncontended hit: 5 + DATA_LAT cycles after the request.
// Victim: the first invalid way, else pseudo-LRU (a tree of WAYS-1 bits).
//
// Reset: every tag is cleared after rst_ni, one set per cycle, before the
// first request is taken. Nothing relies on what the arrays hold: they
// have no initial value and keep their contents over a reset, and
// registers with an asynchronous reset, like the ones here, may damage a
// memory they address at that moment (#233). Dirty lines are lost, so
// rst_ni must only fall when memory does not matter. The SoC's own reset
// is another matter: no SoC register reaches an array without a register
// here in between, so it cannot damage them.
//
// flush_i, a level: once the request in progress is complete, write back
// every dirty line and empty the cache. flushed_o says the cache is empty.
// Memory is up to date once the bridge also reports idle_o. No request
// is taken until flush_i falls. en_i = 0 does the same and then joins the two buses with no
// cycle in between; it may change at any time. fence.i does not come
// here, it only writes back the L1.
//
// Counters since rst_ni: requests inside the window that found or did not
// find their line while the cache is on, and lines written back to memory.
`default_nettype none
module slop_l2cache #(
    parameter int unsigned SIZE_KIB = 1024,   // power of two
    parameter int unsigned WAYS = 8,          // power of two >= 2
    // Cycles of a data read, 2 to 4: more registers for longer chains of
    // UltraRAMs (4 in a row for 1 MiB, 32 for 8 MiB).
    parameter int unsigned DATA_LAT = (SIZE_KIB > 4096) ? 4 : (SIZE_KIB > 1024) ? 3 : 2,
    parameter logic [63:0] MEM_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] MEM_SIZE = 64'h0000_0000_0800_0000,
    parameter bit PREFETCH = 1'b0
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         en_i,
    input  wire         flush_i,
    output logic        flushed_o,
    output logic [63:0] hits_o,
    output logic [63:0] misses_o,
    output logic [63:0] wbacks_o,
    output logic [63:0] prefetched_o,  // hints accepted by memory
    output logic [63:0] used_o,        // first demand line read of such a line
    output logic [63:0] late_o,        // of those, a demand that waited for its own fill
    // From the SoC (mbus slave)
    input  wire         s_req_valid_i,
    output logic        s_req_ready_o,
    input  wire [63:0]  s_req_addr_i,
    input  wire         s_req_write_i,
    input  wire [7:0]   s_req_len_i,
    input  wire [63:0]  s_req_wdata_i,
    input  wire [7:0]   s_req_be_i,
    input  wire         s_req_last_i,
    input  wire         s_req_inst_i,
    output logic        s_rsp_valid_o,
    output logic [63:0] s_rsp_rdata_o,
    output logic        s_rsp_last_o,
    // To memory (mbus master)
    output logic        m_req_valid_o,
    input  wire         m_req_ready_i,
    output logic [63:0] m_req_addr_o,
    output logic        m_req_write_o,
    output logic [7:0]  m_req_len_o,
    output logic [63:0] m_req_wdata_o,
    output logic [7:0]  m_req_be_o,
    output logic        m_req_last_o,
    output logic        m_req_inst_o,
    input  wire         m_rsp_valid_i,
    input  wire [63:0]  m_rsp_rdata_i,
    input  wire         m_rsp_last_i
);
  localparam int unsigned OFF_W = 6;    // 64-byte lines, 8 beats
  localparam int unsigned SETS = SIZE_KIB * 1024 / 64 / WAYS;
  localparam int unsigned IDX_W = $clog2(SETS);
  localparam int unsigned WAY_W = $clog2(WAYS);
  // Address bits the window needs; the tag stores no more.
  function automatic int unsigned f_bits(input logic [63:0] v);
    f_bits = 0;
    for (int i = 0; i < 64; i++) if (v[i]) f_bits = i + 1;
  endfunction
  localparam int unsigned PA_W = f_bits(MEM_BASE + MEM_SIZE - 64'd1);
  localparam int unsigned TAG_W = PA_W - IDX_W - OFF_W;
  localparam int unsigned TAG_LAT = 2;

  if (WAYS < 2 || (1 << WAY_W) != WAYS) begin : g_bad_ways
    $error("l2cache: WAYS must be a power of two >= 2");
  end
  if (SETS < 2 || (1 << IDX_W) != SETS) begin : g_bad_size
    $error("l2cache: SIZE_KIB must be a power of two with at least two sets");
  end
  if (DATA_LAT < 2 || DATA_LAT > 4) begin : g_bad_lat
    $error("l2cache: DATA_LAT must be in [2, 4]");
  end

  typedef struct packed {
    logic             valid;
    logic             dirty;
    logic             ahead;
    logic [TAG_W-1:0] tag;
  } tag_t;

  typedef enum logic [3:0] {
    S_CLEAR,     // after reset: clear the tags of one set per cycle
    S_CLOSED,    // nothing cached, no request taken
    S_OFF,       // switched off: s_* and m_* joined
    S_IDLE,
    S_TAG,       // tags on their way
    S_CMP,       // compare them
    S_ACT,       // hit or miss known: start the data read
    S_RD,        // line on its way from the data array
    S_RSP,       // answer from the line buffer
    S_REQ,       // read request to memory
    S_FILL,      // its beats
    S_WR,        // line buffer into the data array
    S_WB,        // line buffer (or one word) to memory
    S_WBACK,     // a single write that missed: its answer
    S_FL_TAG,    // flush: tags of the next set on their way
    S_FL_WAY     // flush: next dirty way, or empty the set
  } state_e;
  state_e state_q;

  // The request. r_addr_q also holds the set being cleared or flushed,
  // and the victim's address while that is written back.
  logic [63:0]      r_addr_q;
  logic [7:0]       r_be_q;
  logic             r_write_q, r_line_q, r_inst_q, r_in_q;
  logic [2:0]       wleft_q;     // write beats still to come from the SoC
  logic [511:0]     lbuf_q;      // line buffer, lowest beat first
  logic [63:0]      upper_q;     // candidate for a single read of words 4 to 7
  logic             take_upper_q;
  logic [2:0]       cnt_q;       // beats done, or cycles waited
  logic             hit_q, vdirty_q;
  logic [WAY_W-1:0] way_q;       // the way that hit, else the victim
  logic [TAG_W-1:0] vtag_q;
  logic             wb_q;        // the line in lbuf_q goes to memory
  logic             flush_q;     // ... for a flush
  logic [WAYS-1:0]  fl_done_q;   // ways of this set already written back
  logic             empty_q;     // no line is cached
  // Switched off: requests without their answer; a beat was offered and not
  // taken, or more beats of a line are to come.
  logic [2:0]       off_open_q;
  logic             off_hold_q;

  logic [IDX_W-1:0] r_idx;
  logic [TAG_W-1:0] r_tag;
  logic             last_set, last_beat, alloc, closing;
  assign r_idx = r_addr_q[OFF_W +: IDX_W];
  assign r_tag = r_addr_q[OFF_W + IDX_W +: TAG_W];
  assign last_set = (r_idx == IDX_W'(SETS - 1));
  assign last_beat = !r_line_q || (cnt_q == 3'd7);
  assign alloc = r_in_q && r_line_q && !hit_q;
  assign closing = flush_i || !en_i;

  // Clean read misses reserve a way in S_ACT. The tag is visible to the
  // next lookup at once. Until the data arrives the set cannot be used
  // again, even for a hit. The bridge returns the lines in order, so the
  // FIFO only needs to remember where each one belongs.
  typedef struct packed {
    logic [WAY_W-1:0] way;
    logic [IDX_W-1:0] idx;
  } place_t;
  place_t [3:0]     places_q;
  logic [3:0]       valid_q;
  logic [1:0]       first_q, free_q;
  logic             same_set, same_set_q;
  logic             pending, clean_read, push, pop, act;
  logic [511:0]     fill_q;
  place_t           fill_at_q;
  logic             install_q;

  // One next-line hint, only from a demand line read. No arithmetic
  // can carry out of the current 4 KiB page. S_TAG checks the window.
  logic             wish_q, r_ahead_q, hit_ahead_q;
  logic [63:0]      wish_addr_q;
  logic             wish_inst_q, drop, used, background;
  logic [3:0]       ahead_q;
  logic             late_q, waiting_fill;
  assign used = PREFETCH && hit_q && hit_ahead_q && !r_write_q && r_line_q;
  assign background = PREFETCH && pending && ahead_q[first_q];
  // A hint may be discarded through S_ACT. After that it owns a way
  // and must hold its offer until accepted, even across a flush.
  assign drop = PREFETCH && r_ahead_q &&
                (closing || s_req_valid_i || !clean_read || !act);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wish_q <= 1'b0;
      r_ahead_q <= 1'b0;
      wish_addr_q <= '0;
      wish_inst_q <= 1'b0;
    end else begin
      if (state_q == S_IDLE) begin
        r_ahead_q <= PREFETCH && !closing && !s_req_valid_i && wish_q && !(&valid_q);
        if (!s_req_valid_i) wish_q <= 1'b0;
      end
      if (PREFETCH && state_q == S_ACT && act && !flush_q && !r_ahead_q &&
          r_in_q && r_line_q && !r_write_q && (!hit_q || used)) begin
        wish_q <= !(&r_addr_q[11:6]);
        wish_addr_q <= {r_addr_q[63:12], r_addr_q[11:6] + 6'd1, 6'd0};
        wish_inst_q <= r_inst_q;
      end
      if (closing) wish_q <= 1'b0;
    end
  end

  assign pending = |valid_q;
  assign clean_read = alloc && !r_write_q && !vdirty_q;
  assign push = (state_q == S_REQ) && clean_read && m_req_ready_i;
  assign pop = pending && m_rsp_valid_i && m_rsp_last_i;
  always_comb begin
    same_set = 1'b0;
    // Count a late hit only if this very way is still receiving data.
    // A different line filling the same set can delay an on-time hit.
    waiting_fill = install_q && fill_at_q.idx == r_idx && fill_at_q.way == way_q;
    for (int i = 0; i < 4; i++) begin
      if (valid_q[i] && (places_q[i].idx == r_idx)) begin
        same_set = 1'b1;
        if (places_q[i].way == way_q) waiting_fill = 1'b1;
      end
    end
  end

  // The compare runs alongside the tag lookup. No new slot can enter
  // while this lookup waits. A result stays busy for the extra cycle
  // in which install_q writes the last beat's line to the data array.
  always_ff @(posedge clk_i) begin
    same_set_q <= same_set;
    if (push) places_q[free_q] <= {way_q, r_idx};
    if (pending && m_rsp_valid_i) fill_q <= {m_rsp_rdata_i, fill_q[511:64]};
    if (pop) fill_at_q <= places_q[first_q];
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      valid_q <= '0;
      first_q <= '0;
      free_q <= '0;
      install_q <= 1'b0;
    end else begin
      install_q <= pop;
      if (push) begin
        valid_q[free_q] <= 1'b1;
        free_q <= free_q + 2'd1;
      end
      if (pop) begin
        valid_q[first_q] <= 1'b0;
        first_q <= first_q + 2'd1;
      end
    end
  end

  // A read hit in a different set, even a single uncached beat, may start
  // while older misses are outstanding. S_RD holds the result until its turn.
  // Writes, dirty replacements and uncached read misses use the original
  // serial path. A fill always wins the single data port.
  assign act = clean_read && !flush_q ? !same_set_q && !(&valid_q) :
               !install_q && (!pending || (hit_q && !r_write_q && !same_set_q));

  // ---- Arrays ----
  logic              tag_en, plru_en, data_en, plru_we;
  logic [WAYS-1:0]   tag_we;
  tag_t              tag_wdata;
  tag_t [WAYS-1:0]   tag_rdata;
  logic [WAYS-1:1]   plru_wdata, plru_rdata;   // node n's children: 2n, 2n+1
  logic [63:0]       data_we;
  logic [511:0]      data_rdata;
  slop_l2_ram #(.WIDTH(WAYS * $bits(tag_t)), .DEPTH(SETS), .LANES(WAYS),
                .LAT(TAG_LAT), .STYLE("block")) u_tag (
      .clk_i, .en_i(tag_en), .we_i(tag_we), .addr_i(r_idx),
      .wdata_i({WAYS{tag_wdata}}), .rdata_o(tag_rdata));
  slop_l2_ram #(.WIDTH(WAYS - 1), .DEPTH(SETS), .LANES(1),
                .LAT(TAG_LAT), .STYLE("block")) u_plru (
      .clk_i, .en_i(plru_en), .we_i(plru_we), .addr_i(r_idx),
      .wdata_i(plru_wdata), .rdata_o(plru_rdata));
  slop_l2_ram #(.WIDTH(512), .DEPTH(SETS * WAYS), .LANES(64),
                .LAT(DATA_LAT), .STYLE("ultra")) u_data (
      .clk_i, .en_i(data_en || install_q), .we_i(install_q ? '1 : data_we),
      .addr_i(install_q ? fill_at_q : {way_q, r_idx}),
      .wdata_i(install_q ? fill_q : lbuf_q), .rdata_o(data_rdata));

  // ---- Tag compare, victim, next dirty way ----
  logic [WAYS-1:0]  hit_vec, valid_vec, dirty_vec;
  logic [WAY_W-1:0] cmp_way, plru_way, fl_way;
  always_comb begin
    for (int w = 0; w < int'(WAYS); w++) begin
      valid_vec[w] = tag_rdata[w].valid;
      dirty_vec[w] = tag_rdata[w].valid && tag_rdata[w].dirty && !fl_done_q[w];
      hit_vec[w] = r_in_q && tag_rdata[w].valid && (tag_rdata[w].tag == r_tag);
    end
    // Walk down the tree: 0 = the left half was used longer ago.
    plru_way = '0;
    for (int l = int'(WAY_W) - 1; l >= 0; l--) begin
      plru_way[l] = plru_rdata[WAY_W'((1 << (int'(WAY_W) - 1 - l)) |
                                      (int'(plru_way) >> (l + 1)))];
    end
    cmp_way = plru_way;
    fl_way = '0;
    for (int w = int'(WAYS) - 1; w >= 0; w--) begin
      if (!valid_vec[w]) cmp_way = WAY_W'(w);
      if (dirty_vec[w]) fl_way = WAY_W'(w);
    end
    if (|hit_vec) begin
      cmp_way = '0;
      for (int w = 0; w < int'(WAYS); w++) if (hit_vec[w]) cmp_way |= WAY_W'(w);
    end
  end
  // After an access to way_q: its nodes point to the other half. The tree
  // needs no clear: it is only asked once every way is valid, and each
  // fill since the clear has written the nodes above its way.
  for (genvar n = 1; n < int'(WAYS); n++) begin : g_plru
    localparam int unsigned LVL = $clog2(n + 1) - 1;
    assign plru_wdata[n] =
        ((int'(way_q) >> (WAY_W - LVL)) == (n - (1 << LVL)))
        ? !way_q[WAY_W - 1 - LVL] : plru_rdata[n];
  end

  // ---- Buses ----
  logic off_go;
  // Switched off, a new request only starts if nothing wants to change
  // that, also while answers are to come: else there might always be some.
  // One already offered to memory stays offered.
  assign off_go = (state_q == S_OFF) && (off_hold_q || !(en_i || flush_i));
  always_comb begin
    if (state_q == S_OFF) begin
      s_req_ready_o = off_go && m_req_ready_i;
      s_rsp_valid_o = m_rsp_valid_i;
      s_rsp_rdata_o = m_rsp_rdata_i;
      s_rsp_last_o = m_rsp_last_i;
      m_req_valid_o = off_go && s_req_valid_i;
      m_req_addr_o = s_req_addr_i;
      m_req_write_o = s_req_write_i;
      m_req_len_o = s_req_len_i;
      m_req_wdata_o = s_req_wdata_i;
      m_req_be_o = s_req_be_i;
      m_req_last_o = s_req_last_i;
      m_req_inst_o = s_req_inst_i;
    end else begin
      s_req_ready_o = ((state_q == S_IDLE) && !closing) || (wleft_q != 3'd0);
      // From the cache, from memory, or the answer to a single write: at
      // once if the cache has it, else when memory has it.
      s_rsp_valid_o = (state_q == S_RSP) || (((state_q == S_FILL) || pending) && !background && m_rsp_valid_i) ||
                      ((state_q == S_WR) && r_write_q && !r_line_q) ||
                      ((state_q == S_WBACK) && m_rsp_valid_i);
      s_rsp_rdata_o = ((state_q == S_FILL) || pending) ? m_rsp_rdata_i :
                      take_upper_q ? upper_q : lbuf_q[63:0];
      s_rsp_last_o = (state_q == S_RSP) ? last_beat :
                     ((state_q == S_FILL) || pending) ? m_rsp_last_i : 1'b1;
      m_req_valid_o = (state_q == S_REQ) || ((state_q == S_WB) && (wleft_q == 3'd0));
      m_req_addr_o = r_addr_q;
      if (r_line_q) m_req_addr_o[5:0] = {(state_q == S_WB) ? cnt_q : 3'd0, 3'd0};
      m_req_write_o = (state_q == S_WB);
      m_req_len_o = r_line_q ? 8'd7 : 8'd0;
      m_req_wdata_o = lbuf_q[63:0];
      m_req_be_o = r_line_q ? 8'hFF : r_be_q;
      m_req_last_o = (state_q != S_WB) || last_beat;
      m_req_inst_o = r_inst_q && (state_q == S_REQ);
    end
  end
  assign flushed_o = (state_q == S_CLOSED);

  // ---- Array control ----
  always_comb begin
    tag_en = 1'b0;
    tag_we = '0;
    tag_wdata = '{valid: 1'b1, dirty: r_write_q, ahead: PREFETCH && r_ahead_q, tag: r_tag};
    plru_en = 1'b0;
    plru_we = 1'b0;
    data_en = 1'b0;
    data_we = '0;
    unique case (state_q)
      S_CLEAR: begin
        tag_en = 1'b1;
        tag_we = '1;
        tag_wdata.valid = 1'b0;
      end
      S_TAG, S_FL_TAG: begin
        tag_en = (cnt_q == 3'd0);
        plru_en = (cnt_q == 3'd0);
      end
      S_ACT: if (act && !drop) begin
        // The line to answer with, or the victim to write back. Its data
        // waits in the array's output register.
        data_en = flush_q || (hit_q ? !r_write_q : (alloc && vdirty_q));
        if (!flush_q && (hit_q || alloc)) begin
          plru_en = 1'b1;
          plru_we = 1'b1;
        end
        if (!flush_q && ((hit_q && r_write_q) || clean_read || used)) begin
          tag_en = 1'b1;
          tag_we[way_q] = 1'b1;
        end
      end
      S_WR: if (wleft_q == 3'd0) begin
        data_en = 1'b1;
        data_we = r_line_q ? '1 : 64'(r_be_q) << {r_addr_q[5:3], 3'd0};
        if (alloc) begin
          tag_en = 1'b1;
          tag_we[way_q] = 1'b1;
        end
      end
      S_FL_WAY: if (dirty_vec == '0) begin
        tag_en = 1'b1;
        tag_we = '1;
        tag_wdata.valid = 1'b0;
      end
      default: ;
    endcase
  end

  // ---- Line buffer (no reset) ----
  // A single write's word is in every beat; the beats of a line are
  // shifted in from the top. Read one word from each half of the
  // UltraRAM output in parallel. Only a single read uses the upper
  // candidate. S_RD may wait behind older fills; they still own the
  // reply until their last beat, even when the cache hit is ready.
  wire [1:0] lane = r_line_q ? 2'd0 : r_addr_q[4:3];
`ifdef SLOP_FPGA_TIMING
  // Keep the 4:1 select separate from the line shift and write inputs.
  (* keep = "true" *)
`endif
  wire [63:0] first_word = data_rdata[{1'b0, lane, 6'd0} +: 64];
  always_ff @(posedge clk_i) begin
    take_upper_q <= (state_q == S_RD) && !r_line_q && r_addr_q[5];
    if (state_q == S_RD) upper_q <= data_rdata[{1'b1, lane, 6'd0} +: 64];
  end
  always_ff @(posedge clk_i) begin
    if (wleft_q != 3'd0) begin
      if (s_req_valid_i) lbuf_q <= {s_req_wdata_i, lbuf_q[511:64]};
    end else begin
      unique case (state_q)
        S_IDLE: lbuf_q <= {8{s_req_wdata_i}};
        S_FILL: if (m_rsp_valid_i) lbuf_q <= {m_rsp_rdata_i, lbuf_q[511:64]};
        S_RD: lbuf_q <= {data_rdata[511:64], first_word};
        S_RSP: lbuf_q <= lbuf_q >> 64;
        S_WB: if (m_req_ready_i) lbuf_q <= lbuf_q >> 64;
        default: ;
      endcase
    end
  end

  // ---- Control ----
  always_ff @(posedge clk_i) begin
    if (push) ahead_q[free_q] <= r_ahead_q;
    if (state_q == S_CMP) hit_ahead_q <= tag_rdata[cmp_way].ahead;
    if (state_q == S_CMP) late_q <= 1'b0;
    else if (state_q == S_ACT && waiting_fill) late_q <= 1'b1;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= S_CLEAR;
      r_addr_q <= 64'd0;
      r_be_q <= 8'd0;
      r_write_q <= 1'b0;
      r_line_q <= 1'b0;
      r_inst_q <= 1'b0;
      r_in_q <= 1'b0;
      wleft_q <= 3'd0;
      cnt_q <= 3'd0;
      hit_q <= 1'b0;
      vdirty_q <= 1'b0;
      way_q <= '0;
      vtag_q <= '0;
      wb_q <= 1'b0;
      flush_q <= 1'b0;
      fl_done_q <= '0;
      empty_q <= 1'b1;
      off_open_q <= 3'd0;
      off_hold_q <= 1'b0;
      hits_o <= 64'd0;
      misses_o <= 64'd0;
      wbacks_o <= 64'd0;
      prefetched_o <= 64'd0;
      used_o <= 64'd0;
      late_o <= 64'd0;
    end else begin
      if (PREFETCH && push && r_ahead_q) prefetched_o <= prefetched_o + 64'd1;
      if (state_q == S_ACT && act && !drop && !flush_q && used) begin
        used_o <= used_o + 64'd1;
        if (late_q) late_o <= late_o + 64'd1;
      end
      if ((wleft_q != 3'd0) && s_req_valid_i) wleft_q <= wleft_q - 3'd1;
      cnt_q <= cnt_q + 3'd1;   // states that wait or hold override it
      unique case (state_q)
        S_CLEAR: begin
          r_addr_q[OFF_W +: IDX_W] <= r_idx + 1'b1;
          if (last_set) state_q <= S_CLOSED;
        end
        S_CLOSED: begin
          flush_q <= 1'b0;
          wb_q <= 1'b0;
          empty_q <= 1'b1;
          if (!flush_i) state_q <= en_i ? S_IDLE : S_OFF;
        end
        S_OFF: begin
          if (m_req_valid_o) off_hold_q <= !(m_req_ready_i && m_req_last_o);
          off_open_q <= off_open_q + 3'(m_req_valid_o && m_req_ready_i && !(m_req_write_o && (m_req_len_o != 8'd0)))
                                   - 3'(m_rsp_valid_i && m_rsp_last_i);
          if (!off_go && (off_open_q == 3'd0)) state_q <= S_CLOSED;
        end
        S_IDLE: begin
          cnt_q <= 3'd0;
          wb_q <= 1'b0;
          if (closing && !pending && !install_q) begin
            r_addr_q[OFF_W +: IDX_W] <= '0;
            r_line_q <= 1'b1;
            r_in_q <= 1'b0;
            flush_q <= 1'b1;
            fl_done_q <= '0;
            state_q <= empty_q ? S_CLOSED : S_FL_TAG;
          end else if (!closing) begin
            r_addr_q <= s_req_addr_i;
            r_be_q <= s_req_be_i;
            r_write_q <= s_req_write_i;
            r_line_q <= (s_req_len_i != 8'd0);
            r_inst_q <= s_req_inst_i;
            if (s_req_valid_i) begin
              if (s_req_write_i) wleft_q <= s_req_len_i[2:0];
              state_q <= S_TAG;
            end else if (PREFETCH && wish_q && !(&valid_q)) begin
              r_addr_q <= wish_addr_q;
              r_write_q <= 1'b0;
              r_line_q <= 1'b1;
              r_inst_q <= wish_inst_q;
              state_q <= S_TAG;
            end
          end
        end
        S_TAG: begin
          r_in_q <= (r_addr_q >= MEM_BASE) && (r_ahead_q ?
                    ((MEM_SIZE >= 64) && (r_addr_q - MEM_BASE <= MEM_SIZE - 64'd64)) :
                    ((r_addr_q - MEM_BASE) < MEM_SIZE));
          if (cnt_q == 3'(TAG_LAT - 1)) state_q <= S_CMP;
        end
        S_CMP: begin
          hit_q <= |hit_vec;
          way_q <= cmp_way;
          vtag_q <= tag_rdata[cmp_way].tag;
          vdirty_q <= tag_rdata[cmp_way].valid && tag_rdata[cmp_way].dirty;
          state_q <= S_ACT;
        end
        S_ACT: if (drop) begin
          state_q <= S_IDLE;
        end else if (act) begin
          cnt_q <= 3'd0;
          if (flush_q) begin
            state_q <= S_RD;
          end else begin
            if (r_in_q && hit_q) hits_o <= hits_o + 64'd1;
            if (r_in_q && !hit_q && !r_ahead_q) misses_o <= misses_o + 64'd1;
            if (clean_read) empty_q <= 1'b0;
            if (r_write_q) state_q <= (hit_q || alloc) ? S_WR : S_WB;
            else state_q <= hit_q ? S_RD : S_REQ;
          end
        end
        S_RD: if (cnt_q == 3'(DATA_LAT - 1)) begin
          if (pending && !(pop && $onehot(valid_q))) cnt_q <= cnt_q;
          else begin
            cnt_q <= 3'd0;
            if (wb_q) begin
              r_addr_q <= 64'({vtag_q, r_idx, 6'd0});
              wbacks_o <= wbacks_o + 64'd1;
            end
            state_q <= wb_q ? S_WB : S_RSP;
          end
        end
        S_RSP: if (last_beat) state_q <= S_IDLE;
        S_REQ: begin
          cnt_q <= 3'd0;
          if (m_req_ready_i) state_q <= clean_read ? S_IDLE : S_FILL;
        end
        S_FILL: if (m_rsp_valid_i && m_rsp_last_i) state_q <= alloc ? S_WR : S_IDLE;
        S_WR: begin
          // A line write can arrive in full while S_ACT waits for
          // older reads. The victim read starts only when S_ACT leaves.
          // Count from there, saturating while waiting for write beats.
          // After S_FILL the victim is always ready.
          if (!r_write_q || (cnt_q == 3'(DATA_LAT - 1))) cnt_q <= 3'(DATA_LAT - 1);
          if (wleft_q == 3'd0) begin
            if (alloc) empty_q <= 1'b0;
            wb_q <= 1'b1;
            state_q <= (alloc && vdirty_q) ? S_RD : S_IDLE;
          end
        end
        S_WB: begin
          if (!(m_req_valid_o && m_req_ready_i)) cnt_q <= cnt_q;
          else if (last_beat) state_q <= !r_line_q ? S_WBACK : flush_q ? S_FL_WAY : S_IDLE;
        end
        S_WBACK: if (m_rsp_valid_i) state_q <= S_IDLE;
        S_FL_TAG: if (cnt_q == 3'(TAG_LAT - 1)) state_q <= S_FL_WAY;
        S_FL_WAY: begin
          cnt_q <= 3'd0;
          wb_q <= 1'b1;
          way_q <= fl_way;
          vtag_q <= tag_rdata[fl_way].tag;
          if (dirty_vec != '0) begin
            fl_done_q[fl_way] <= 1'b1;
            state_q <= S_ACT;
          end else begin
            fl_done_q <= '0;
            r_addr_q[OFF_W +: IDX_W] <= r_idx + 1'b1;
            state_q <= last_set ? S_CLOSED : S_FL_TAG;
          end
        end
        default: state_q <= S_CLEAR;
      endcase
    end
  end

`ifndef SYNTHESIS
  // Low until reset, see slop_dcache.
  logic chk_live_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) chk_live_q <= 1'b0;
    else chk_live_q <= 1'b1;
  end
  a_req_shape: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (s_req_valid_i && (state_q == S_IDLE)) |->
      ((s_req_len_i == 8'd0) || ((s_req_len_i == 8'd7) && (s_req_addr_i[5:0] == 6'd0))))
    else $error("l2cache: neither a single beat nor a 64-byte line");
  a_line_be: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (s_req_valid_i && s_req_write_i && (state_q != S_OFF) && (s_req_len_i != 8'd0)) |->
      (s_req_be_i == 8'hFF))
    else $error("l2cache: partial line write");
  a_wlast: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (s_req_valid_i && (wleft_q != 3'd0)) |-> (s_req_last_i == (wleft_q == 3'd1)))
    else $error("l2cache: req_last on the wrong write beat");
  a_one_way: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (state_q == S_CMP) |-> $onehot0(hit_vec))
    else $error("l2cache: a line in two ways");
  a_m_rsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      m_rsp_valid_i |-> (pending || (state_q == S_FILL) || (state_q == S_WBACK) || (off_open_q != 3'd0)))
    else $error("l2cache: unexpected response from memory");
  a_free: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      push |-> !valid_q[free_q]) else $error("l2cache: no free fill slot");
  a_head: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      pending |-> valid_q[first_q]) else $error("l2cache: missing fill slot");
  a_port: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      !(install_q && data_en)) else $error("l2cache: two uses of the data port");
  a_drain: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (pending || install_q) |-> !(state_q inside {S_OFF, S_CLOSED, S_FL_TAG, S_FL_WAY}))
    else $error("l2cache: closing with a pending fill");
`endif
endmodule
`default_nettype wire
