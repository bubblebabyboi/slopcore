// Who uses the port of the data cache in the out-of-order core (#191;
// docs/OOO_DESIGN.md, "Memory"). The cache is today's (slop_dcache): it takes
// one request at a time, answers a look-ahead hit in the same cycle, and does
// nothing else while it fetches a line. In the order of who goes first:
//
//   head     one access at a time. Its request stays until the answer
//   loads    of the load pipe, in M2. If the cache may not ask memory for the
//            line, it only looks (DOP_LOOK). They never wait: without a hit in
//            this cycle they try again when the cache has answered
//            (cache_tell_t.again)
//   stores   that have committed, from the store queue
//   walker   of the MMU, for a page of a load or store or of fetch. From the
//            last entry it reads until it has set A and D in it, it goes first
//            (walk_lock_i): no store may come in between
//
// Results of the slow units and of the head go through the shifter of the load
// pipe, too: cache_page_t.other.
`default_nettype none
module slop_ooo_dport
  import slop_ooo_pkg::*;
(
    input  wire                clk_i,
    input  wire                rst_ni,
    // Head
    input  wire                head_may_i,     // it may ask in this cycle: from registers
    input  wire                head_req_i,
    input  wire         [63:0] head_addr_i,
    input  wire          [1:0] head_op_i,
    input  wire          [7:0] head_bytes_i,
    input  wire         [63:0] head_data_i,
    output wire                head_rsp_o,
    input  wire                head_pre_i,     // what it asks for in the next cycle
    input  wire                head_pre_load_i,
    input  wire         [11:0] head_pre_addr_i,
    // Load pipe
    /* verilator lint_off UNUSEDSIGNAL */      // not every field is for this block
    input  wire cache_ask_t    ask_i,          // X
    input  wire search_t       search_i,       // M1
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire cache_page_t   page_i,         // M2
    output cache_tell_t        tell_o,
    // Store queue
    input  wire store_put_t    put_i,
    input  wire                next_valid_i,   // put_i of the next cycle is here
    input  wire         [11:3] next_i,
    output wire                put_ready_o,
    // Page walker
    input  wire                walk_req_i,
    input  wire                walk_ok_i,      // the PMP has its verdict,
    input  wire                walk_allow_i,   // and this is it
    input  wire                walk_lock_i,
    input  wire                walk_drop_i,    // nobody wants the answer any more
    input  wire         [63:0] walk_addr_i,
    input  wire                walk_we_i,
    input  wire         [63:0] walk_data_i,
    output wire                walk_grant_o,   // the answer, or the PMP says no
    // Data cache, as slop_core
    output wire                dreq_valid_o,
    input  wire                dreq_ready_i,
    output logic        [63:0] dreq_addr_o,
    output logic         [1:0] dreq_op_o,
    output logic        [63:0] dreq_wdata_o,
    output logic         [7:0] dreq_be_o,
    output wire                dreq_may_o,
    output wire                dreq_fast_o,
    output wire                dpre_valid_o,
    output wire                dpre_load_o,
    output wire         [11:0] dpre_addr_o,
    input  wire                drsp_valid_i,
    input  wire         [63:0] drsp_rdata_i
);
  import slop_cache_pkg::DOP_LOAD, slop_cache_pkg::DOP_STORE, slop_cache_pkg::DOP_LOOK;
  typedef enum logic [1:0] {HEAD, LOAD, STORE, WALK} who_e;

  // ---- One request at a time ----
  logic pend_q, drop_q;                // the cache works on one; nobody wants its answer
  who_e who_q, who;                    // whose it is, or goes now
  logic goes, walk_goes;
  logic looks;                         // a load that may not fetch its line
  assign looks = page_i.ok && !page_i.other && !page_i.fetch;
  // Stores: only when the cache has read the tags for this one. Else it would
  // need its RAMs again, and the load in M1 would lose its look-ahead. It also
  // does when the store before was written in the last cycle, for then the
  // cache has to write the data of that one now.
  logic load_pre;                      // a load is in M1
  logic ahead_q, wrote_q, put_may;
  assign load_pre = search_i.valid && !search_i.is_store;
  assign put_may = put_i.valid && ahead_q && !(load_pre && wrote_q);
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      ahead_q <= 1'b0;
      wrote_q <= 1'b0;
    end else begin
      ahead_q <= !load_pre && !head_pre_i && next_valid_i;
      wrote_q <= put_i.valid && put_ready_o;
    end
  always_comb begin
    if (walk_lock_i)       who = WALK;
    else if (head_req_i)   who = HEAD;
    else if (page_i.fetch || looks) who = LOAD;
    else if (put_i.valid)  who = STORE;
    else                   who = WALK;
    walk_goes = (who == WALK) && walk_req_i && walk_ok_i && !pend_q;
    goes = !pend_q && ((who == STORE) ? put_may : (who != WALK) || (walk_goes && walk_allow_i));
  end
  assign dreq_valid_o = goes;
  // Not for a load that only looks: the next one would lose its look-ahead, and
  // loads that try again one behind the other could go on so for ever.
  assign dreq_may_o = head_may_i || walk_lock_i ||
                      (!looks && (page_i.fetch || put_may || (!put_i.valid && walk_req_i)));
  assign dreq_fast_o = who != WALK;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      pend_q <= 1'b0;
      drop_q <= 1'b0;
    end else begin
      pend_q <= (pend_q || (goes && dreq_ready_i && (dreq_op_o != DOP_LOOK))) && !drsp_valid_i;
      // The walk may end while its request is on its way.
      drop_q <= !drsp_valid_i && ((pend_q && drop_q) || (walk_drop_i &&
                (pend_q ? who_q == WALK : (goes && dreq_ready_i && (who == WALK)))));
    end
  always_ff @(posedge clk_i) if (!pend_q) who_q <= who;

  // An answer is for the request on its way, or else for the one of this cycle.
  who_e to;
  assign to = pend_q ? who_q : who;
  assign head_rsp_o = drsp_valid_i && (to == HEAD);
  assign put_ready_o = goes && dreq_ready_i && (who == STORE);
  assign walk_grant_o = (walk_goes && !walk_allow_i) ||
                        (drsp_valid_i && pend_q && (who_q == WALK) && !drop_q);

  always_comb
    unique case (who)
      HEAD: begin
        dreq_addr_o = head_addr_i;
        dreq_op_o = head_op_i;
        dreq_be_o = head_bytes_i;
        dreq_wdata_o = head_data_i;
      end
      LOAD: begin                      // the device windows are not for the load pipe, so no bytes
        dreq_addr_o = {8'd0, page_i.page, offset_q[1], 3'b000};
        dreq_op_o = page_i.fetch ? DOP_LOAD : DOP_LOOK;
        dreq_be_o = 8'hFF;
        dreq_wdata_o = '0;
      end
      STORE: begin
        dreq_addr_o = {8'd0, put_i.addr, 3'b000};
        dreq_op_o = DOP_STORE;
        dreq_be_o = put_i.bytes;
        dreq_wdata_o = put_i.data;
      end
      default: begin
        dreq_addr_o = walk_addr_i;
        dreq_op_o = walk_we_i ? DOP_STORE : DOP_LOAD;
        dreq_be_o = 8'hFF;
        dreq_wdata_o = walk_data_i;
      end
    endcase

  // The cache reads its RAMs one cycle ahead: for the load in M1, else for the
  // head, which has no older store left, else for the next store.
  assign dpre_valid_o = load_pre || head_pre_i || next_valid_i;
  assign dpre_load_o = load_pre || (head_pre_i && head_pre_load_i);
  assign dpre_addr_o = load_pre ? search_i.offset : head_pre_i ? head_pre_addr_i : {next_i, 3'b000};

  // ---- M2: to the load pipe ----
  logic [1:0][11:3] offset_q;          // [0] in M1, [1] in M2: which bytes, and what becomes of them
  logic [1:0][2:0]  low_q, funct3_q;
  logic [1:0]       ones_q;
  logic [63:0]      word;
  always_ff @(posedge clk_i) begin
    offset_q <= {offset_q[0], ask_i.offset[11:3]};
    low_q    <= {low_q[0], ask_i.offset[2:0]};
    funct3_q <= {funct3_q[0], ask_i.funct3};
    ones_q   <= {ones_q[0], ask_i.ones};
  end
  always_comb begin
    word = (page_i.other ? page_i.data : drsp_rdata_i) >> {low_q[1], 3'b000};
    unique case (funct3_q[1])
      3'b000:  tell_o.data = {{56{word[7]}}, word[7:0]};
      3'b001:  tell_o.data = {{48{word[15]}}, word[15:0]};
      3'b010:  tell_o.data = {{32{word[31]}}, word[31:0]};
      3'b100:  tell_o.data = {56'd0, word[7:0]};
      3'b101:  tell_o.data = {48'd0, word[15:0]};
      3'b110:  tell_o.data = {32'd0, word[31:0]};
      default: tell_o.data = word;
    endcase
    if (ones_q[1]) tell_o.data[63:32] = '1;
    tell_o.hit = drsp_valid_i && !pend_q && (who == LOAD);
    // Never for longer than one cycle for one request.
    tell_o.again = drsp_valid_i && !tell_o.hit;
  end

`ifndef SYNTHESIS
  // What this block promises and what it relies on.
  logic        chk_live_q;
  logic [63:0] chk_walk_addr_q;
  logic        chk_walk_we_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) chk_live_q <= 1'b1;
    else if (chk_live_q) begin
      if (drsp_valid_i && !(pend_q || (goes && dreq_ready_i)))
        $error("slop_ooo_dport: an answer to nobody");
      if (drsp_valid_i && !pend_q && (who == WALK))
        $error("slop_ooo_dport: an answer for the walker in the cycle of its request");
      if (pend_q && (who_q == HEAD) && !head_req_i)
        $error("slop_ooo_dport: the head has given up its request");
      if (goes && (who == WALK) && dreq_ready_i) begin
        chk_walk_addr_q <= walk_addr_i;
        chk_walk_we_q   <= walk_we_i;
      end
      // An answer is for the walk that asked.
      if (pend_q && (who_q == WALK) && !drop_q &&
          !(walk_req_i && (walk_addr_i == chk_walk_addr_q) && (walk_we_i == chk_walk_we_q)))
        $error("slop_ooo_dport: the answer to another page walk");
      if (page_i.fetch && !page_i.ok) $error("slop_ooo_dport: a load without a page");
    end
`endif
endmodule
`default_nettype wire
