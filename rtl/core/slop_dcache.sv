// L1 data cache: blocking, physically indexed/tagged,
// set-associative, write-back + write-allocate.
//
// Core side (one request in flight; see docs/CORE.md):
//   req_valid_i/req_ready_o handshake with {addr, op, wdata, be};
//   exactly one rsp_valid_o pulse per accepted request, in the
//   accept cycle for a look-ahead hit (below), else at the
//   earliest the cycle after. LOAD returns the
//   aligned 64-bit word containing addr; STORE writes the lanes
//   in be; CLEAN writes back every dirty line (FENCE.I) and
//   responds when memory is up to date. The page-table walker
//   and the core's AMO/LR/SC read and write phases are plain
//   LOAD/STORE requests, so they are coherent by construction.
//   LOOK (the out-of-order core) is a LOAD that may not change
//   anything: a look-ahead hit answers in the accept cycle, and in
//   any other case nothing happens and no response comes. It does
//   not need req_may_i.
//
// Look-ahead (#110): pre_valid_i/pre_load_i/pre_addr_i name the
// access expected in the NEXT cycle (the core: EX's address). When
// the arrays are free they are read for it, and if the next cycle's
// request is that access (same set and beat, req_fast_i high) its
// tags are compared at once: a hit responds in the accept cycle.
// The look-ahead is only a hint, with no obligation on either side:
// a wrong, dropped or repeated one costs a cycle, never a wrong
// answer. It needs the set index inside the 4 KiB page offset (the
// hint is a virtual address) and a one-cycle array read; otherwise
// (PRE = 0) every access takes the two-cycle path.
//
// Store buffer (PRE only): a store hit marks its line dirty and
// parks its lanes in one entry, which is written into the data array
// in the first cycle that port is free. Lookups merge the entry into
// the way it belongs to, so it is never visible from outside; it is
// empty before a victim is read or a line filled.
//
// Bus side (master): see slop_cpu.sv for the protocol. A
// line refill is one read burst of LINE_BYTES/8 beats; a dirty
// victim is a write burst of LINE_BYTES/8 beats; uncacheable
// (I/O) accesses are single beats carrying the exact byte
// address and byte enables, issued in program order.
//
// Write-back buffer (#275): one line on its way to memory. A miss
// asks for the new line at once; the dirty line it replaces waits in
// the buffer and is written back when the new one is there. The
// request that missed is answered without waiting for that. Rules:
//   - Whatever needs the bus or an up-to-date memory waits until
//     memory has acknowledged the write-back: a refill, a device
//     access, CLEAN. So the buffer never has to be searched: an access
//     to the old line misses, waits, and reads it back from memory.
//     A second dirty victim always finds the buffer empty.
//   - Hits do not wait. Stores, page walks, vector accesses and the two
//     phases of AMO/LR/SC are plain requests here and need no rule of
//     their own. Nor does a trap: an accepted request is always completed.
//   - The write-back starts in the cycle after the refill's last beat,
//     so nothing gets onto the bus between the two.
//   - The bus reports no errors to the cache (slop_mbus_axi4 records
//     them), so the old line is written back whatever the refill
//     brought. A reset drops the buffer like every other dirty line.
//
// Arrays (tags, data) are single-port synchronous SRAMs
// (slop_sram_sp) with a read latency of LAT = 1 + SRAM_OREG
// cycles: with SRAM_OREG the lookup and the clean tag read wait
// one cycle (S_RD, S_CLEAN_RD) and the read stream into the
// write-back buffer is two beats deep.
//
// Many ways at a high clock (#176): what every way adds must not make
// the way of a hit longer. So valid, dirty and used bits are looked up
// with da_q, a register, while the tags are compared; the ways' data
// meet in one AND-OR, gated by the compares themselves; and the store
// buffer has a tag of its own and enters there like one more way.
//
// Victim: the first way that is empty, else the first one that was not
// used since its bit was cleared, else way 0. A miss that finds all
// bits of its set at 1 clears them. That is within 1% of the misses of
// true LRU for one bit per line (docs/CORE.md "Which line has to go").
`default_nettype none
module slop_dcache import slop_cache_pkg::*; #(
    parameter int unsigned SETS = 64,
    parameter int unsigned WAYS = 8,
    parameter int unsigned LINE_BYTES = 64,
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    input  wire        cache_en_i,     // strap: 0 = every access uncached
    // Core side
    input  wire        req_valid_i,
    output logic       req_ready_o,
    input  wire [63:0] req_addr_i,
    input  wire [1:0]  req_op_i,
    input  wire [63:0] req_wdata_i,
    input  wire [7:0]  req_be_i,
    // The requester may present a request this cycle (a superset of
    // req_valid_i that does not wait for its permission checks).
    input  wire        req_may_i,
    // The request may be answered in its accept cycle.
    input  wire        req_fast_i,
    // Look-ahead: the access expected next cycle (page offset).
    input  wire        pre_valid_i,
    input  wire        pre_load_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [11:0] pre_addr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic       rsp_valid_o,
    output logic       miss_o,      // event: a lookup missed in the last cycle
    output logic [63:0] rsp_rdata_o,
    // Bus master
    output logic       bus_req_valid_o,
    input  wire        bus_req_ready_i,
    output logic [63:0] bus_req_addr_o,
    output logic       bus_req_write_o,
    output logic [7:0] bus_req_len_o,
    output logic [63:0] bus_req_wdata_o,
    output logic [7:0] bus_req_be_o,
    output logic       bus_req_last_o,
    input  wire        bus_rsp_valid_i,
    input  wire [63:0] bus_rsp_rdata_i,
    input  wire        bus_rsp_last_i
);
  localparam int unsigned BEATS = LINE_BYTES / 8;
  localparam int unsigned OFF_W = $clog2(LINE_BYTES);
  localparam int unsigned IDX_W = $clog2(SETS);
  localparam int unsigned BW = $clog2(BEATS);
  localparam int unsigned TAG_W = 56 - OFF_W - IDX_W;
  localparam int unsigned WAY_W = (WAYS > 1) ? $clog2(WAYS) : 1;
  localparam int unsigned DA_W = IDX_W + BW;
  localparam logic [7:0] LEN = 8'(BEATS - 1);

  // Look-ahead reads and the store buffer (see the header).
  localparam bit PRE = !SRAM_OREG && (OFF_W + IDX_W <= 12);

  // Geometry limits (elaboration-time).
  if (SETS < 2 || (1 << IDX_W) != SETS) begin : g_bad_sets
    $error("dcache: SETS must be a power of two >= 2");
  end
  if (BEATS < 2 || BEATS > 256 || (1 << BW) != BEATS) begin : g_bad_line
    $error("dcache: LINE_BYTES must be a power of two in [16, 2048]");
  end
  if (WAYS < 1 || WAYS > 16) begin : g_bad_ways
    $error("dcache: WAYS must be in [1, 16]");
  end

  typedef enum logic [3:0] {
    S_IDLE, S_LOOKUP, S_WB_RD, S_FILL_REQ, S_FILL,
    S_REPLAY, S_UNC_REQ, S_UNC_RSP, S_UNC_DONE, S_CLEAN, S_CLEAN_TAG,
    S_RD, S_CLEAN_RD
  } state_e;
  // States after issuing the lookup / clean tag reads (S_RD and
  // S_CLEAN_RD are the SRAM_OREG read-latency wait).
  localparam state_e S_RD_NEXT = SRAM_OREG ? S_RD : S_LOOKUP;
  localparam state_e S_CLEAN_NEXT = SRAM_OREG ? S_CLEAN_RD : S_CLEAN_TAG;
  // Read stream into the buffer: beat k is read with cnt = k and lands in
  // linebuf with cnt = k + LAT.
  localparam int unsigned LAT = SRAM_OREG ? 2 : 1;
  state_e state_q;
  // The write-back buffer: its beats are being sent, then the
  // acknowledgement is awaited.
  typedef enum logic [1:0] {B_EMPTY, B_SEND, B_ACK} buf_e;
  buf_e buf_q;

  logic [63:0] r_addr_q, r_wdata_q;
  logic [1:0]  r_op_q;
  logic [7:0]  r_be_q;
  logic [SETS-1:0] valid_q [WAYS];
  // One bit per line in small RAMs without a reset: dirty counts only with
  // valid, and used only when all ways of the set have been filled.
  logic [WAYS-1:0] dirty_q [SETS];
  logic [WAYS-1:0] used_q [SETS];
  logic [WAY_W-1:0] victim_q;
  logic [TAG_W-1:0] vtag_q;
  logic             vdirty_q;
  logic [BW:0]      cnt_q;         // beat: of the read stream, the refill, the write-back
  logic [TAG_W+IDX_W-1:0] buf_line_q;  // address of the line in the buffer
  logic [63:0]      linebuf_q [BEATS];
  logic [63:0]      unc_rdata_q;   // registered uncached read data

  // Address fields (PA bits above 55 never reach a cacheable
  // window: the core faults PAs >= 2^56 before the port).
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [IDX_W-1:0] f_idx(input logic [63:0] a);
    return a[OFF_W +: IDX_W];
  endfunction
  function automatic logic [TAG_W-1:0] f_tag(input logic [63:0] a);
    return a[OFF_W + IDX_W +: TAG_W];
  endfunction
  function automatic logic [BW-1:0] f_beat(input logic [63:0] a);
    return a[3 +: BW];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  logic [IDX_W-1:0] r_idx, line_idx;
  assign r_idx = f_idx(r_addr_q);

  logic req_cacheable;
  assign req_cacheable = pma_cacheable(req_addr_i, cache_en_i,
                                       C0_BASE, C0_SIZE, C1_BASE, C1_SIZE);

  // ---- Look-ahead and lookup selection ----
  // da_q: the set and beat that the arrays were last read for, or the set
  // that CLEAN looks at. e_*_q: they were read last cycle as a look-ahead
  // (for a store the tags only).
  logic            e_tag_q, e_data_q;
  logic [DA_W-1:0] da_q, pre_da;
  logic            e_match, slow_req, pre_take, st_now;
  assign pre_da = DA_W'(pre_addr_i[11:3]);
  assign e_match = PRE && e_tag_q && req_fast_i && (req_op_i != DOP_CLEAN) &&
                   (e_data_q || (req_op_i == DOP_STORE)) &&
                   (da_q == {f_idx(req_addr_i), f_beat(req_addr_i)});
  // Idle with a request that has to read the arrays first.
  assign slow_req = (state_q == S_IDLE) && req_may_i && !e_match;
  // Cycles whose array ports are free for a look-ahead: the ones the
  // core may move on in.
  assign pre_take = PRE && pre_valid_i && !slow_req &&
                    ((state_q == S_IDLE) || (state_q == S_LOOKUP) ||
                     (state_q == S_UNC_DONE));

  // The access whose tags are compared this cycle: the registered one
  // in S_LOOKUP, the incoming one on a look-ahead match. Its set and beat
  // are da_q in both cases.
  logic            lk_fast, lk_act;
  logic [TAG_W-1:0] lk_tag;
  logic [63:0]     lk_wdata;
  logic [1:0]      lk_op;
  logic [7:0]      lk_be;
  logic [IDX_W-1:0] lk_idx;
  assign lk_fast = (state_q == S_IDLE) && req_valid_i && e_match && req_cacheable;
  assign lk_act = (state_q == S_LOOKUP) || lk_fast;
  assign lk_tag = f_tag((PRE && (state_q != S_LOOKUP)) ? req_addr_i : r_addr_q);
  assign lk_op = (PRE && (state_q != S_LOOKUP)) ? req_op_i : r_op_q;
  assign lk_wdata = (PRE && (state_q != S_LOOKUP)) ? req_wdata_i : r_wdata_q;
  assign lk_be = (PRE && (state_q != S_LOOKUP)) ? req_be_i : r_be_q;
  assign lk_idx = da_q[BW +: IDX_W];

  // ---- Store buffer ----
  logic             sb_valid_q, sb_drain, sb_push;
  logic [WAYS-1:0]  sb_way_q;      // one bit is set
  logic [TAG_W-1:0] sb_tag_q;
  logic [DA_W-1:0]  sb_da_q;
  logic [63:0]      sb_data_q;
  logic [7:0]       sb_be_q;
  // A store is being presented and may enter the buffer at the end of
  // this cycle, so an older entry has to leave now (decided before the
  // hit is known). A store that takes the two-cycle path empties the
  // buffer here too, so S_LOOKUP never finds it full (a_sb_over).
  assign st_now = (state_q == S_IDLE) && req_may_i && (req_op_i == DOP_STORE);
  assign line_idx = (r_op_q == DOP_CLEAN) ? lk_idx : r_idx;

  // ---- Arrays ----
  logic [WAYS-1:0]      tag_en, tag_we, data_en;
  logic [7:0]           data_we [WAYS];
  logic [IDX_W-1:0]     tag_addr;
  logic [TAG_W-1:0]     tag_wdata;
  logic [DA_W-1:0]      data_addr;
  logic [63:0]          data_wdata;
  logic [TAG_W-1:0]     tag_rdata [WAYS];
  logic [63:0]          data_rdata [WAYS];
  for (genvar w = 0; w < int'(WAYS); w++) begin : g_way
    slop_sram_sp #(.WIDTH(TAG_W), .DEPTH(SETS), .LANES(1)) u_tag (
        .clk_i   (clk_i),
        .en_i    (tag_en[w]),
        .we_i    (tag_we[w]),
        .addr_i  (tag_addr),
        .wdata_i (tag_wdata),
        .rdata_o (tag_rdata[w])
    );
    slop_sram_sp #(.WIDTH(64), .DEPTH(SETS * BEATS), .LANES(8),
                   .READ_FIRST(SRAM_SWAP)) u_data (
        .clk_i   (clk_i),
        .en_i    (data_en[w]),
        .we_i    (data_we[w]),
        .addr_i  (data_addr),
        .wdata_i (data_wdata),
        .rdata_o (data_rdata[w])
    );
  end

  // ---- Lookup ----
  logic [WAYS-1:0] lk_valid, lk_dirty, lk_used, hit_vec;
  logic            hit;
  always_comb begin
    lk_dirty = dirty_q[lk_idx];
    lk_used = used_q[lk_idx];
    for (int w = 0; w < int'(WAYS); w++) begin
      lk_valid[w] = valid_q[w][lk_idx];
      hit_vec[w] = lk_valid[w] && (tag_rdata[w] == lk_tag);
    end
  end
  assign hit = |hit_vec;
  assign sb_push = PRE && lk_act && hit && (lk_op == DOP_STORE);

  // Read data: the way that hits, but for the lanes that the store buffer
  // holds of it. Lines are in the cache once, so an equal tag means that
  // the hit is in the buffer's way.
  logic [63:0] hit_rdata;
  logic [7:0]  sb_lanes;           // buffered for this set and beat
  assign sb_lanes = (sb_valid_q && (sb_da_q == da_q)) ? sb_be_q : 8'h00;
  always_comb begin
    hit_rdata = '0;
    for (int b = 0; b < 8; b++) begin
      for (int w = 0; w < int'(WAYS); w++) begin
        if (hit_vec[w] && !(sb_way_q[w] && sb_lanes[b]))
          hit_rdata[b*8 +: 8] |= data_rdata[w][b*8 +: 8];
      end
      if (sb_lanes[b] && (sb_tag_q == lk_tag)) hit_rdata[b*8 +: 8] |= sb_data_q[b*8 +: 8];
    end
  end

  // The victim of a miss, and the next line that CLEAN writes back.
  logic [WAYS-1:0]  pick;
  logic [WAY_W-1:0] victim;
  logic             all_used, sc_dirty, sc_last;
  assign all_used = &(lk_valid & lk_used);
  assign sc_dirty = |(lk_valid & lk_dirty);
  assign sc_last = (lk_idx == IDX_W'(SETS - 1));
  always_comb begin
    if (state_q == S_CLEAN) pick = lk_valid & lk_dirty;
    else pick = (&lk_valid) ? ~lk_used : ~lk_valid;
    victim = '0;
    for (int w = int'(WAYS) - 1; w >= 0; w--) if (pick[w]) victim = WAY_W'(w);
  end

  // How a dirty victim gets into the buffer. A refill cannot be held back
  // once it is asked for, so none of its beats may overwrite a word that
  // has not been read yet.
  //   SRAM_SWAP: ask at once. The write of each beat reads the word it
  //              replaces, which lands in linebuf a cycle later.
  //   else:      read the whole line first (S_WB_RD), then ask.
  logic   vdirty;
  state_e miss_next;
  assign vdirty = lk_valid[victim] && lk_dirty[victim];
  assign miss_next = (vdirty && !SRAM_SWAP) ? S_WB_RD : S_FILL_REQ;

  // Nothing is on its way to memory (the rule in the header).
  logic buf_empty, beat_last;
  assign buf_empty = (buf_q == B_EMPTY);
  assign beat_last = (cnt_q == (BW + 1)'(BEATS - 1));

  // ---- Datapath / outputs ----
  // Response (kept out of the request-side block below). It depends
  // on the incoming request only through a look-ahead match.
  // The uncached response is registered (S_UNC_DONE): no bus
  // input reaches the core combinationally.
  assign rsp_valid_o = (lk_act && hit) ||
                       (state_q == S_UNC_DONE) ||
                       ((state_q == S_CLEAN) && buf_empty && !sc_dirty && sc_last);
  assign rsp_rdata_o = (state_q == S_UNC_DONE) ? unc_rdata_q : hit_rdata;
  assign req_ready_o = (state_q == S_IDLE);  // not in the block below: look-aheads may depend on it
  always_comb begin
    tag_en = '0;
    tag_we = '0;
    data_en = '0;
    for (int w = 0; w < int'(WAYS); w++) data_we[w] = 8'h00;
    tag_addr = r_idx;
    tag_wdata = f_tag(r_addr_q);
    data_addr = {r_idx, f_beat(r_addr_q)};
    data_wdata = r_wdata_q;
    sb_drain = 1'b0;
    bus_req_valid_o = 1'b0;
    bus_req_addr_o = r_addr_q;
    bus_req_write_o = 1'b0;
    bus_req_len_o = 8'd0;
    bus_req_wdata_o = r_wdata_q;
    bus_req_be_o = r_be_q;
    bus_req_last_o = 1'b1;
    unique case (state_q)
      S_IDLE: begin
        if (!PRE || slow_req) begin
          tag_addr = f_idx(req_addr_i);
          data_addr = {f_idx(req_addr_i), f_beat(req_addr_i)};
          // FPGA_TIMING (#53): read the arrays without waiting for the
          // request and its PMA check (a read has no side effect;
          // S_LOOKUP uses the read taken on the accept edge). Not for
          // ASIC SRAM macros (read power).
          if (FPGA_TIMING ||
              (req_valid_i && req_cacheable && (req_op_i != DOP_CLEAN))) begin
            tag_en = '1;
            data_en = '1;
          end
          if (st_now) sb_drain = sb_valid_q;  // a store needs only the tags
        end else begin
          sb_drain = sb_valid_q && (st_now || !(pre_valid_i && pre_load_i));
        end
      end
      S_LOOKUP: begin
        if (!PRE && (r_op_q == DOP_STORE)) begin
          data_en = hit_vec;
          for (int w = 0; w < int'(WAYS); w++) data_we[w] = r_be_q;
        end
        sb_drain = sb_valid_q && !(pre_valid_i && pre_load_i);
      end
      S_WB_RD: begin
        data_addr = {line_idx, cnt_q[BW-1:0]};
        if (sb_valid_q) sb_drain = 1'b1;  // the victim may hold the store
        else if (buf_empty && (cnt_q < (BW + 1)'(BEATS))) data_en[victim_q] = 1'b1;
      end
      S_FILL_REQ: begin
        bus_req_valid_o = 1'b1;
        bus_req_addr_o = {r_addr_q[63:OFF_W], OFF_W'(0)};
        bus_req_len_o = LEN;
        bus_req_be_o = 8'hFF;
        sb_drain = sb_valid_q;  // the victim may hold the store
      end
      S_FILL: begin
        data_addr = {r_idx, cnt_q[BW-1:0]};
        data_wdata = bus_rsp_rdata_i;
        if (bus_rsp_valid_i) begin
          data_en[victim_q] = 1'b1;
          data_we[victim_q] = 8'hFF;
          if (beat_last) begin
            tag_en[victim_q] = 1'b1;
            tag_we[victim_q] = 1'b1;
          end
        end
      end
      S_REPLAY: begin
        tag_en = '1;
        data_en = '1;
      end
      S_UNC_REQ: begin
        bus_req_valid_o = 1'b1;
        bus_req_write_o = (r_op_q == DOP_STORE);
      end
      S_CLEAN: begin
        tag_addr = lk_idx;
        if (sc_dirty) tag_en = '1;
        sb_drain = sb_valid_q;
      end
      default: ;  // S_UNC_RSP, S_UNC_DONE, S_CLEAN_TAG, S_RD, S_CLEAN_RD
    endcase
    // The bus belongs to the write-back until it is acknowledged; the
    // requests above wait.
    if (!buf_empty) begin
      bus_req_valid_o = (buf_q == B_SEND);
      bus_req_addr_o = {8'd0, buf_line_q, cnt_q[BW-1:0], 3'b000};
      bus_req_write_o = 1'b1;
      bus_req_len_o = LEN;
      bus_req_wdata_o = linebuf_q[cnt_q[BW-1:0]];
      bus_req_be_o = 8'hFF;
      bus_req_last_o = beat_last;
    end
    // Look-ahead read, then the buffered store: at most one of them
    // uses the data port (the drain wins; the look-ahead then only
    // has its tags, which is enough for a store).
    if (pre_take) begin
      tag_addr = pre_da[BW +: IDX_W];
      tag_en = '1;
      data_addr = pre_da;
      data_en = pre_load_i ? '1 : '0;
    end
    if (PRE && sb_drain) begin
      data_addr = sb_da_q;
      data_wdata = sb_data_q;
      data_en = sb_way_q;
      for (int w = 0; w < int'(WAYS); w++) data_we[w] = sb_be_q;
    end
  end

  // Dirty: set by a store that hits; cleared for the new line of a miss
  // and for the line that CLEAN writes back.
  // Used: set by every hit, and the lookup after a refill is one.
  logic lk_miss, wrote_back;
  assign lk_miss = lk_act && !hit && (lk_op != DOP_LOOK);
  assign wrote_back = (state_q == S_CLEAN_TAG);
  always_ff @(posedge clk_i) begin
    for (int w = 0; w < int'(WAYS); w++) begin
      if (lk_act && hit_vec[w] && (lk_op == DOP_STORE)) dirty_q[lk_idx][w] <= 1'b1;
      else if ((lk_miss && (victim == WAY_W'(w))) || (wrote_back && (victim_q == WAY_W'(w))))
        dirty_q[lk_idx][w] <= 1'b0;
      if ((lk_act && hit_vec[w]) || (lk_miss && all_used)) used_q[lk_idx][w] <= hit;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= S_IDLE;
      r_addr_q <= 64'd0;
      r_wdata_q <= 64'd0;
      r_op_q <= DOP_LOAD;
      r_be_q <= 8'd0;
      for (int w = 0; w < int'(WAYS); w++) valid_q[w] <= '0;
      victim_q <= '0;
      vtag_q <= '0;
      vdirty_q <= 1'b0;
      cnt_q <= '0;
      buf_q <= B_EMPTY;
      buf_line_q <= '0;
      unc_rdata_q <= 64'd0;
      e_tag_q <= 1'b0;
      e_data_q <= 1'b0;
      da_q <= '0;
      sb_valid_q <= 1'b0;
      sb_way_q <= '0;
      sb_tag_q <= '0;
      sb_da_q <= '0;
      sb_data_q <= 64'd0;
      sb_be_q <= 8'd0;
    end else begin
      e_tag_q <= pre_take;
      e_data_q <= pre_take && pre_load_i && !sb_drain;
      if (pre_take) da_q <= pre_da;
      else if (state_q == S_IDLE) da_q <= {f_idx(req_addr_i), f_beat(req_addr_i)};
      else if (state_q == S_REPLAY) da_q <= {r_idx, f_beat(r_addr_q)};
      if (sb_push || sb_drain) sb_valid_q <= sb_push;
      // Loaded whether or not it is a store that hits, so that the
      // compares do not have to reach all of these registers.
      if (!sb_valid_q || sb_drain) begin
        sb_way_q <= hit_vec;
        sb_tag_q <= lk_tag;
        sb_da_q <= da_q;
        sb_data_q <= lk_wdata;
        sb_be_q <= lk_be;
      end
      // The same for the victim: it counts only after a miss.
      if ((state_q == S_IDLE) || (state_q == S_LOOKUP)) begin
        victim_q <= victim;
        vtag_q <= tag_rdata[victim];
        vdirty_q <= vdirty;
      end
      // Write-back. Nobody else counts beats or waits for the bus
      // meanwhile, because they all wait for buf_empty.
      if ((buf_q == B_SEND) && bus_req_ready_i) begin
        cnt_q <= beat_last ? '0 : cnt_q + 1'b1;
        if (beat_last) buf_q <= B_ACK;
      end
      if ((buf_q == B_ACK) && bus_rsp_valid_i) buf_q <= B_EMPTY;
      // Words on their way into the buffer: the ones S_WB_RD reads, or the
      // ones the refill replaces (the last one lands in S_REPLAY, when the
      // first may already go out on the bus). Before word 0 is there, this
      // writes to the places of the last words, which come later.
      if (((state_q == S_WB_RD) && buf_empty) ||
          (SRAM_SWAP && ((state_q == S_FILL) || (state_q == S_REPLAY))))
        linebuf_q[BW'(cnt_q - (BW + 1)'(LAT))] <= data_rdata[victim_q];
      unique case (state_q)
        S_IDLE: begin
          // FPGA_TIMING (#53): the request registers load in every
          // idle cycle (nothing reads them before an accept), so only
          // state_q waits for req_valid_i.
          if (FPGA_TIMING || req_valid_i) begin
            r_addr_q <= req_addr_i;
            r_op_q <= req_op_i;
            r_wdata_q <= req_wdata_i;
            r_be_q <= req_be_i;
          end
          if (req_valid_i) begin
            if (req_op_i == DOP_CLEAN) begin
              state_q <= S_CLEAN;
              da_q <= '0;
            end else if (req_op_i == DOP_LOOK) state_q <= S_IDLE;
            else if (lk_fast) state_q <= hit ? S_IDLE : miss_next;
            else if (req_cacheable) state_q <= S_RD_NEXT;
            else state_q <= S_UNC_REQ;
          end
        end
        S_LOOKUP: state_q <= hit ? S_IDLE : miss_next;
        S_WB_RD: if (!sb_valid_q && buf_empty) begin
          if (cnt_q == (BW + 1)'(BEATS + LAT - 1)) begin
            cnt_q <= '0;
            if (r_op_q == DOP_CLEAN) begin
              buf_q <= B_SEND;
              buf_line_q <= {vtag_q, line_idx};
              state_q <= S_CLEAN;
            end else begin
              state_q <= S_FILL_REQ;
            end
          end else begin
            cnt_q <= cnt_q + 1'b1;
          end
        end
        S_FILL_REQ: begin
          // The victim line is being replaced: invalid until the
          // last beat lands (its data no longer matches its tag).
          valid_q[victim_q][r_idx] <= 1'b0;
          if (bus_req_ready_i && buf_empty) state_q <= S_FILL;
        end
        S_FILL: begin
          if (bus_rsp_valid_i) begin
            if (beat_last) begin
              valid_q[victim_q][r_idx] <= 1'b1;
              if (vdirty_q) buf_q <= B_SEND;
              buf_line_q <= {vtag_q, line_idx};
              cnt_q <= '0;
              state_q <= S_REPLAY;
            end else begin
              cnt_q <= cnt_q + 1'b1;
            end
          end
        end
        S_REPLAY: state_q <= S_RD_NEXT;
        S_RD: state_q <= S_LOOKUP;
        S_UNC_REQ: if (bus_req_ready_i && buf_empty) state_q <= S_UNC_RSP;
        S_UNC_RSP: begin
          if (bus_rsp_valid_i) begin
            unc_rdata_q <= bus_rsp_rdata_i;
            state_q <= S_UNC_DONE;
          end
        end
        S_UNC_DONE: state_q <= S_IDLE;
        S_CLEAN: if (buf_empty) begin
          if (sc_dirty) begin
            victim_q <= victim;
            state_q <= S_CLEAN_NEXT;
          end else if (sc_last) begin
            state_q <= S_IDLE;
          end else begin
            da_q[BW +: IDX_W] <= lk_idx + 1'b1;
          end
        end
        S_CLEAN_RD: state_q <= S_CLEAN_TAG;
        S_CLEAN_TAG: begin
          vtag_q <= tag_rdata[victim_q];
          state_q <= S_WB_RD;
        end
        // Unreachable encodings recover to idle (excluded from
        // line coverage: no legal state reaches it).
        /* verilator coverage_off */
        default: state_q <= S_IDLE;
        /* verilator coverage_on */
      endcase
    end
  end

  // Protocol checks (simulation): a fill/ack beat's last flag
  // must match the burst length this cache asked for.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) miss_o <= 1'b0;
    else miss_o <= lk_miss;
  end

`ifndef SYNTHESIS
  // Low until reset: pre-reset state is arbitrary under
  // +verilator+rand+reset+2. A plain always, not always_ff, so the
  // initial block may also write it (IEEE 1800 9.2.2.4: an
  // always_ff variable has no other writer; a declaration
  // initialiser trips Verilator's PROCASSINIT instead).
  logic chk_live_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) chk_live_q <= 1'b0;
    else chk_live_q <= 1'b1;
  end
  a_fill_last: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (bus_rsp_valid_i && (state_q == S_FILL)) |->
      (bus_rsp_last_i == beat_last))
    else $error("dcache: fill burst last-beat mismatch");
  a_single_rsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (bus_rsp_valid_i && (state_q != S_FILL)) |->
      (bus_rsp_last_i && ((buf_q == B_ACK) || (state_q == S_UNC_RSP))))
    else $error("dcache: unexpected bus response");
  a_buf_alone: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      !buf_empty |-> !((state_q == S_FILL) || (state_q == S_UNC_RSP)))
    else $error("dcache: a write-back is not alone on the bus");
  a_req_may: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (req_valid_i && (req_op_i != DOP_LOOK)) |-> req_may_i)
    else $error("dcache: request without req_may_i");
  a_sb_over: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      sb_push |-> (!sb_valid_q || sb_drain))
    else $error("dcache: store buffer overwritten");
  a_sb_fill: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      sb_valid_q |-> !((state_q == S_FILL) || (state_q == S_REPLAY)))
    else $error("dcache: buffered store outlived the start of a miss");
  // The same event a cycle early, read hierarchically by the
  // simulation-only counters in slop_cpu (slop_perf.svh).
  /* verilator coverage_off */
  /* verilator lint_off UNUSEDSIGNAL */
  logic perf_miss;
  assign perf_miss = lk_miss;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator coverage_on */
`endif
endmodule
`default_nettype wire
