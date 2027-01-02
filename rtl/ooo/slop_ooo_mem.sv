// Loads and stores of the out-of-order core (#191; "Memory" in
// docs/OOO_DESIGN.md): the queue in which they wait, and the pipe that adds the
// address, finds the page and gets the data of a load.
//
//   Q   uop_i     go into the queue
//   S             the oldest one that can start does: it has its address
//                 operand, all older stores have been started once, and the
//                 head does not hold it (hold_i)
//   G   go_o      the registers read that operand
//   X   ask_o     operand + offset. The data cache reads its RAMs in M1
//   M1  search_o  small TLB; the store queue looks for older stores
//   M2  leave_o   what becomes of it, always after the same time:
//                 M_DATA   a load has its data, a store its page. It leaves
//                 M_REDO   it leaves, and the head has to do it
//                 M_LATER  it stays, and starts again when something happens
//                          that may help, or after 16 cycles
//   +1  write_o, report_o
//
// Results of the slow units and of the head take the slot of a load (book_t):
// nothing starts in that cycle, and four cycles later their data go through the
// same registers. The head books for an atomic before it has read (book_bet_i): that
// slot bets like a load, and book_ok_i says in M2 if it has won. A flush empties
// everything here.
//
// In X a load bets that it will have its data in M2, so that its users start two
// cycles before that is known ("The early wakeup" in docs/OOO_DESIGN.md). Addresses
// and store data start on such bets, too: came_i says in G whether they were won.
//
// Only an instruction that nothing older can remove starts a page walk. It stays in the
// window until it has the answer, so no flush meets a walk. All others may only look
// into the TLB of the MMU. There is one question at a time.
`default_nettype none

// The memory queue, and the order of the store data. Two lanes.
module slop_ooo_memq
  import slop_ooo_pkg::*;
#(
    parameter int unsigned PLACES = MEMQ,
    parameter int unsigned STORES = NUM_STORES
) (
    input  wire                             clk_i,
    input  wire                             rst_ni,
    input  wire                             flush_i,
    /* verilator lint_off UNUSEDSIGNAL */   // no PC, no constants, ...
    input  wire uop_t    [NUM_LANES-1:0]    uop_i,
    input  wire wait_t   [NUM_LANES-1:0][1:0] wait_i,
    input  wire progress_t                  progress_i,
    input  wire places_t                    places_i,
    input  wire won_t                       won_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire wake_t                      wake_i,
    input  wire                             came_i,      // in G: go_o has its operand, or else it has not started;
    input  wire                             data_came_i, // the same for data_go_o
    input  wire                             pause_i,     // the head borrows the read ports,
    input  wire                             booked_i,    // or the slot is taken
    input  wire hold_t                      hold_i,
    // What happens in this cycle: a page came; the data cache has something
    // new; the store queue has; the cache has some for loads of the line that
    // comes. In M2: which of them can help the one there, and whether it was certain.
    input  wire  [3:0]                      event_i,
    input  wire                             idle_i,      // of cache_tell_t
    input  wire  [3:0]                      helps_i,
    input  wire                             certain_i,
    input  wire leave_t                     leave_i,
    output mem_go_t                         go_o,
    output data_go_t                        data_go_o,
    output mem_left_t                       left_o
);
  localparam int unsigned AT_W   = $clog2(PLACES);
  localparam int unsigned RING_W = $clog2(STORES);
  typedef logic [PLACES-1:0]              spots_t;     // one bit for each place
  typedef logic [NUM_LANES-1:0][ALUQ-1:0] alu_spots_t;
  typedef struct packed {                  // what an operand waits for
    alu_spots_t alu;                       // an instruction in this place of an ALU queue,
    alu_spots_t view;                      // the same, if all bets are won
    logic       load;                      // the load pipe,
    logic       hold;                      // the same, but not in the cycle after its bet
    logic       m2;                        // its number was in M2 in the last cycle
    logic       fp;                        // the register
    tag_t       tag;                       // 0: nothing to read
  } need_t;

  spots_t              valid_q, store_q;
  spots_t [PLACES-1:0] before_q;           // [i][j], i < j: place i was filled before place j
  need_t  [PLACES-1:0] need_q;             // the address
  spots_t [PLACES-1:0] stores_q;           // a load: older stores that have not been started
  spots_t              held_q;             // behind hold_i
  spots_t              tried_q;            // started at least once
  spots_t              open_q;             // started in the last cycle: on a bet
  spots_t              won_q;              // started two cycles ago, on a bet, and won it
  spots_t              away_q;             // it has started, and its answer is not here
  spots_t              rest_q;             // that was M_LATER, and nothing has happened since
  spots_t [3:0]        helps_q;            // what it rests for
  spots_t              certain_q;          // the last try was a certain one
  spots_t              known_q;            // its page is in page_ram
  rob_t   [PLACES-1:0] rob_q;

  // ---- Pick: the oldest one that waits for nothing ----
  // What an operand still waits for in this cycle: the load pipe, or anything.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic late(input need_t n, input wake_t wake);
    return n.load && !(n.m2 && wake.sure);
  endfunction
  function automatic logic open(input need_t n, input wake_t wake, input won_t won);
    return ((n.alu & ~won) != '0) || late(n, wake);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  spots_t ready, start, tried;             // tried: from now on it counts as started once
  always_comb begin
    for (int i = 0; i < int'(PLACES); i++)
      ready[i] = valid_q[i] && !away_q[i] && !rest_q[i] && !(need_q[i].hold && late(need_q[i], wake_i)) &&
                 (need_q[i].view == '0) && ((stores_q[i] & ~won_q) == '0) && !held_q[i];
    for (int i = 0; i < int'(PLACES); i++) begin
      start[i] = ready[i] && !pause_i && !booked_i;
      for (int j = 0; j < int'(PLACES); j++)
        if (ready[j] && ((j < i) ? before_q[j][i] : (j > i) && !before_q[i][j])) start[i] = 1'b0;
    end
    for (int i = 0; i < int'(PLACES); i++) tried[i] = (start[i] && !open(need_q[i], wake_i, won_i)) || won_q[i];
  end

  // ---- Places for the new ones: lane 0 from below, lane 1 from above ----
  logic   [NUM_LANES-1:0] enters, is_store;
  spots_t [NUM_LANES-1:0] place;
  spots_t                 fresh;
  always_comb begin
    logic below, above;                    // a free place nearer to that end
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      enters[l] = uop_i[l].d.valid && (uop_i[l].d.unit inside {U_LOAD, U_STORE});
      is_store[l] = uop_i[l].d.unit == U_STORE;
    end
    below = 1'b0;
    above = 1'b0;
    for (int i = 0; i < int'(PLACES); i++) begin
      place[0][i] = enters[0] && !valid_q[i] && !below;
      below |= !valid_q[i];
    end
    for (int i = int'(PLACES) - 1; i >= 0; i--) begin
      place[1][i] = enters[1] && !valid_q[i] && !above;
      above |= !valid_q[i];
    end
    fresh = place[0] | place[1];
  end

  spots_t g_at;                            // it is in G

  // ---- Who rests wakes up ----
  // What happens while an instruction is on its way may come too late for it:
  // seen_q[4] has all since its start when its answer is in late_q.
  typedef struct packed {
    logic            valid;
    logic [AT_W-1:0] at;
    logic [3:0]      helps;
    logic            certain;
  } late_t;
  late_t           late_q;
  logic [4:0][3:0] seen_q;
  logic [3:0]      timer_q;
  spots_t          answer, wakes;      // answer: late_q is about it
  always_comb
    for (int i = 0; i < int'(PLACES); i++) begin
      logic [3:0] helps, seen;
      logic       tried_certain;
      answer[i] = late_q.valid && (late_q.at == AT_W'(i));
      for (int e = 0; e < 4; e++) helps[e] = answer[i] ? late_q.helps[e] : helps_q[e][i];
      seen = answer[i] ? seen_q[4] | event_i : event_i;
      tried_certain = answer[i] ? late_q.certain : certain_q[i];
      wakes[i] = (timer_q == '1) || ((helps & seen) != '0) ||
                 (certain(progress_i.any_open, progress_i.open, rob_q[i]) && !tried_certain);
    end

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      valid_q <= '0;
      late_q  <= '0;
      timer_q <= '0;
      seen_q  <= '0;
    end else begin
      for (int i = 0; i < int'(PLACES); i++)
        valid_q[i] <= !flush_i && (fresh[i] || (valid_q[i] &&
            !(leave_i.valid && (leave_i.answer != M_LATER) && (AT_W'(leave_i.at) == AT_W'(i)))));
      late_q  <= '{valid: leave_i.valid && (leave_i.answer == M_LATER) && !flush_i,
                   at: AT_W'(leave_i.at), helps: helps_i, certain: certain_i};
      timer_q <= timer_q + 4'd1;
      seen_q  <= {seen_q[3:0] | {4{event_i}}, event_i};
      if (idle_i) for (int k = 0; k < 5; k++) seen_q[k][3] <= 1'b0;
    end

  // ---- What the operands wait for ----
  // In the next cycle. wait_i does not count what is there for good by then.
  function automatic logic same(input logic fp_a, input tag_t a, input logic fp_b, input tag_t b);
    return !(|({fp_a, a} ^ {fp_b, b}));
  endfunction
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic need_t still(input alu_spots_t alu, input logic load, input logic fp, input tag_t tag,
                                  input alu_spots_t started, input wake_t wake);
    still = '{alu: alu, view: alu & ~started, load: load,
              hold: load && !(wake.bet && same(fp, tag, wake.bet_fp, wake.bet_tag)),
              m2: same(fp, tag, wake.m2_fp, wake.m2_tag), fp: fp, tag: tag};
  endfunction
  function automatic need_t next(input need_t n, input places_t places, input wake_t wake);
    return still(n.alu & ~places.gone, late(n, wake), n.fp, n.tag, places.started, wake);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  need_t  [NUM_LANES-1:0][1:0] need;
  spots_t [NUM_LANES-1:0]      need_stores;
  logic   [NUM_LANES-1:0]      held;         // hold_i knows all before this group, but not lane 0
  assign held[0] = hold_i.valid && rob_before(hold_i.rob, uop_i[0].rob) && (!is_store[0] || hold_i.stores);
  assign held[1] = (hold_i.valid && rob_before(hold_i.rob, uop_i[1].rob) && (!is_store[1] || hold_i.stores)) ||
                   (uop_i[0].d.valid && (is_store[1] ? bars_stores(uop_i[0].d) : uop_i[0].d.bars));
  always_comb begin
    // Guessing about stores without an address would bring less than 1%
    // (docs/CORE_MODEL.md), so a load waits for the first try of each. One on a lost
    // bet was none.
    need_stores[0] = is_store[0] ? '0 : valid_q & store_q & ~tried_q;
    need_stores[1] = is_store[1] ? '0 : (valid_q & store_q & ~tried_q) | (is_store[0] ? place[0] : '0);
    for (int l = 0; l < int'(NUM_LANES); l++)
      for (int s = 0; s < 2; s++) begin
        need[l][s] = still(wait_i[l][s].place, wait_i[l][s].load,
                           (s == 1) && uop_i[l].src[s].used && uop_i[l].src[s].from.fp,
                           uop_i[l].src[s].used ? uop_i[l].src[s].from.tag : '0, places_i.started, wake_i);
      end
  end

  always_ff @(posedge clk_i)
    for (int i = 0; i < int'(PLACES); i++) begin
      away_q[i]  <= !fresh[i] && (start[i] || (away_q[i] && !answer[i] && !(g_at[i] && !came_i)));
      rest_q[i]  <= !fresh[i] && (rest_q[i] || answer[i]) && !wakes[i];
      tried_q[i] <= !fresh[i] && (tried[i] || tried_q[i]);
      held_q[i]  <= place[1][i] ? held[1] : place[0][i] ? held[0]
                                : held_q[i] && hold_i.valid && rob_before(hold_i.rob, rob_q[i]);
      open_q[i]  <= open(need_q[i], wake_i, won_i);
      won_q[i]   <= g_at[i] && open_q[i] && came_i && !flush_i;
      known_q[i] <= !fresh[i] &&
                    ((leave_i.valid && leave_i.known && (AT_W'(leave_i.at) == AT_W'(i))) || known_q[i]);
      if (answer[i]) begin
        for (int e = 0; e < 4; e++) helps_q[e][i] <= late_q.helps[e];
        certain_q[i] <= late_q.certain;
      end
      need_q[i]  <= place[1][i] ? need[1][0] : place[0][i] ? need[0][0]
                                : next(need_q[i], places_i, wake_i);
      stores_q[i] <= (place[1][i] ? need_stores[1] : place[0][i] ? need_stores[0] : stores_q[i]) & ~tried;
      for (int j = i + 1; j < int'(PLACES); j++)
        if (fresh[i] || fresh[j]) before_q[i][j] <= fresh[j];  // two at once: lane 0 has place i
      if (fresh[i]) begin
        store_q[i] <= place[1][i] ? is_store[1] : is_store[0];
        rob_q[i]   <= place[1][i] ? uop_i[1].rob : uop_i[0].rob;
      end
    end

  // ---- To the registers and the pipe. What they need is in LUT RAM ----
  // Each lane has a copy, and lane_q says which one counts.
  typedef struct packed {
    logic        is_store;
    store_t      store;
    rob_t        rob;
    reg_t        base;
    logic [11:0] offset;
    logic [2:0]  funct3;
    logic        fp;                       // the destination of a load, always in BANK_L
    tag_t        tag;
  } item_t;
  logic [AT_W-1:0]        go_at_q, start_at;
  logic                   go_q;
  spots_t                 lane_q;
  item_t [NUM_LANES-1:0]  items;
  item_t                  item;
  logic [43:0]            page;
  for (genvar l = 0; l < int'(NUM_LANES); l++) begin : g_item
    (* ram_style = "distributed" *) logic [$bits(item_t)-1:0] ram_q [0:PLACES-1];
    logic [AT_W-1:0] at;
    item_t           in;
    always_comb begin
      at = '0;
      for (int i = 0; i < int'(PLACES); i++) if (place[l][i]) at |= AT_W'(i);
      in = '{is_store: is_store[l], store: uop_i[l].store, rob: uop_i[l].rob,
             base: '{fp: 1'b0, bank: uop_i[l].src[0].from.bank, tag: need[l][0].tag},
             offset: uop_i[l].d.offset, funct3: uop_i[l].d.op[2:0],
             fp: uop_i[l].d.writes && uop_i[l].dst.fp,
             tag: uop_i[l].d.writes ? uop_i[l].dst.tag : '0};
    end
    always_ff @(posedge clk_i) if (enters[l]) ram_q[at] <= in;
    assign items[l] = ram_q[go_at_q];
  end
  (* ram_style = "distributed" *) logic [43:0] page_ram_q [0:PLACES-1];
  always_ff @(posedge clk_i)
    if (leave_i.valid && leave_i.known) page_ram_q[AT_W'(leave_i.at)] <= leave_i.page;
  assign page = page_ram_q[go_at_q];
  always_comb begin
    start_at = '0;
    for (int i = 0; i < int'(PLACES); i++) begin
      if (start[i]) start_at |= AT_W'(i);
      g_at[i] = go_q && (go_at_q == AT_W'(i));
    end
    item = items[lane_q[go_at_q]];
    go_o = '{valid: go_q, rob: item.rob, at: MEMQ_W'(go_at_q), is_store: item.is_store,
             store: item.store, base: item.base, bet: open_q[go_at_q], offset: item.offset, funct3: item.funct3,
             dst: '{fp: item.fp, bank: BANK_W'(BANK_L), tag: item.tag}, known: known_q[go_at_q],
             page: page};
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) go_q <= 1'b0;
    else         go_q <= (start != '0) && !flush_i;
  always_ff @(posedge clk_i) begin
    go_at_q <= start_at;
    for (int i = 0; i < int'(PLACES); i++) if (fresh[i]) lane_q[i] <= place[1][i];
  end

  // ---- Store data, in program order: a ring ----
  typedef struct packed {
    store_t store;
    reg_t   src;
  } data_t;
  typedef logic [RING_W-1:0] ring_t;
  // The next place, if `go` is set. Not "+": Yosys would take a carry chain for it.
  function automatic ring_t behind(input ring_t p, input logic go);
    logic carry;
    carry = go;
    for (int i = 0; i < int'(RING_W); i++) begin
      behind[i] = p[i] ^ carry;
      carry &= p[i];
    end
  endfunction
  logic       [STORES-1:0]    data_valid_q, data_ready;
  need_t      [STORES-1:0]    data_need_q;
  ring_t                      put_q, take_q, data_at_q;
  ring_t      [NUM_LANES-1:0] put;
  logic       [NUM_LANES-1:0] puts;
  data_t      [NUM_LANES-1:0] datas;
  logic       [STORES-1:0]    data_lane_q;
  logic                       data_start, data_go_q, data_bet_q;
  logic                       data_lost;           // the one in G has not started, and so nor does the next one
  always_comb begin
    puts = enters & is_store;
    put[0] = put_q;
    put[1] = behind(put_q, puts[0]);
    for (int i = 0; i < int'(STORES); i++)
      data_ready[i] = data_valid_q[i] && !(data_need_q[i].hold && late(data_need_q[i], wake_i)) &&
                      (data_need_q[i].view == '0);
    data_start = data_ready[take_q] && !pause_i;
    data_lost = data_go_q && !data_came_i;
  end
  for (genvar l = 0; l < int'(NUM_LANES); l++) begin : g_data
    (* ram_style = "distributed" *) logic [$bits(data_t)-1:0] ram_q [0:STORES-1];
    data_t in;
    assign in = '{store: uop_i[l].store,
                  src: '{fp: need[l][1].fp, bank: uop_i[l].src[1].from.bank, tag: need[l][1].tag}};
    always_ff @(posedge clk_i) if (puts[l]) ram_q[put[l]] <= in;
    assign datas[l] = ram_q[data_at_q];
  end
  assign data_go_o = '{valid: data_go_q, store: datas[data_lane_q[data_at_q]].store,
                       src: datas[data_lane_q[data_at_q]].src, bet: data_bet_q};
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      data_valid_q <= '0;
      data_go_q    <= 1'b0;
      put_q        <= '0;
      take_q       <= '0;
    end else if (flush_i) begin
      data_valid_q <= '0;
      data_go_q    <= 1'b0;
      put_q        <= '0;
      take_q       <= '0;
    end else begin
      data_go_q <= data_start && !data_lost;
      take_q    <= data_lost ? data_at_q : behind(take_q, data_start);
      put_q     <= behind(put[1], puts[1]);
      if (data_lost) data_valid_q[data_at_q] <= 1'b1;
      else if (data_start) data_valid_q[take_q] <= 1'b0;
      for (int l = 0; l < int'(NUM_LANES); l++) if (puts[l]) data_valid_q[put[l]] <= 1'b1;
    end
  always_ff @(posedge clk_i) begin
    data_at_q  <= take_q;
    data_bet_q <= open(data_need_q[take_q], wake_i, won_i);
    for (int i = 0; i < int'(STORES); i++) begin
      logic by_0, by_1;
      by_0 = puts[0] && (put[0] == ring_t'(i));
      by_1 = puts[1] && (put[1] == ring_t'(i));
      data_need_q[i] <= by_1 ? need[1][1] : by_0 ? need[0][1]
                             : next(data_need_q[i], places_i, wake_i);
      if (by_0 || by_1) data_lane_q[i] <= by_1;
    end
  end

  // ---- To the head: the oldest load without data ----
  // One cycle late, but a load that enters counts at once.
  spots_t loads;
  logic   new_load;
  rob_t   old_rob, new_rob;
  always_comb begin
    loads = valid_q & ~store_q;
    old_rob = '0;
    for (int i = 0; i < int'(PLACES); i++) begin
      logic oldest;
      oldest = loads[i];
      for (int j = 0; j < int'(PLACES); j++)
        if (loads[j] && ((j < i) ? before_q[j][i] : (j > i) && !before_q[i][j])) oldest = 1'b0;
      if (oldest) old_rob |= rob_q[i];
    end
    new_load = |(enters & ~is_store);
    new_rob = (enters[0] && !is_store[0]) ? uop_i[0].rob : uop_i[1].rob;
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) left_o <= '0;
    else         left_o <= '{load: ((loads != '0) || new_load) && !flush_i,
                             load_rob: (loads != '0) ? old_rob : new_rob, store: '0};

`ifndef SYNTHESIS
  // What the queue promises (docs/VERIFICATION.md), and what it relies on.
  int unsigned chk_rest_q [PLACES];        // cycles since it began to rest
  logic        chk_flushed_q;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      chk_flushed_q <= 1'b0;
      for (int i = 0; i < int'(PLACES); i++) chk_rest_q[i] <= 0;
    end else begin
      chk_flushed_q <= flush_i;
      if (chk_flushed_q && (go_o.valid || data_go_o.valid || (valid_q != '0) || (data_valid_q != '0) ||
                            late_q.valid || left_o.load))
        $error("slop_ooo_memq: something is left after a flush");
      if (!$onehot0(start)) $error("slop_ooo_memq: two started at once");
      if (!flush_i) begin
        for (int l = 0; l < int'(NUM_LANES); l++) begin
          if (enters[l] && (place[l] == '0)) $error("slop_ooo_memq: no room for a load or store");
          if (puts[l] && data_valid_q[put[l]]) $error("slop_ooo_memq: no room for the data of a store");
        end
        if ((place[0] & place[1]) != '0) $error("slop_ooo_memq: one place for two instructions");
        if (leave_i.valid && !(valid_q[AT_W'(leave_i.at)] && away_q[AT_W'(leave_i.at)]))
          $error("slop_ooo_memq: an answer for an instruction that is not on its way");
      end
      for (int i = 0; i < int'(PLACES); i++) begin
        chk_rest_q[i] <= (valid_q[i] && rest_q[i]) ? chk_rest_q[i] + 1 : 0;
        if (chk_rest_q[i] > 16) $error("slop_ooo_memq: an instruction rests for more than 16 cycles");
      end
    end
`endif
endmodule

module slop_ooo_mem
  import slop_ooo_pkg::*;
#(
    parameter int unsigned PLACES = MEMQ,        // fewer of each in the proof
    parameter int unsigned STORES = NUM_STORES,
    parameter int unsigned PAGES  = NUM_PAGES,
    parameter int unsigned BIG    = NUM_BIG,
    parameter int unsigned EARLY  = 32'(LINES_EARLY),
    parameter bit BANK_HINT = 1'b0,
    parameter bit HAS_MMU = 1'b1
) (
    input  wire                               clk_i,
    input  wire                               rst_ni,
    /* verilator lint_off UNUSEDSIGNAL */     // not every field is for this block
    input  wire flush_t                       flush_i,
    input  wire                               forget_i,      // with flush_i: no page counts any more
    input  wire  [3:0]                        mode_i,        // what decides if a page is allowed: privilege, SUM, MXR
    input  wire progress_t                    progress_i,
    // Q
    input  wire uop_t    [NUM_LANES-1:0]      uop_i,
    input  wire wait_t   [NUM_LANES-1:0][1:0] wait_i,        // of the address, and of the data of a store
    // S
    input  wire places_t                      places_i,
    input  wire won_t                         won_i,
    input  wire pause_t                       pause_i,
    input  wire hold_t                        hold_i,
    input  wire                               unlock_i,      // a lock_t is gone
    input  wire book_t   [1:0]                book_i,        // [0] slow units; [1] head, if [0] is not valid
    input  wire                               book_bet_i,    // that of the head may come too late: book_ok_i
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire                               no_bets_i,     // in X: a load does not bet (slower_t)
    // G
    output mem_go_t                           go_o,
    output data_go_t                          data_go_o,
    input  wire                               came_i,        // came_t: go_o has its operand,
    input  wire                               data_came_i,   // and data_go_o
    // X
    input  wire  [63:0]                       base_i,        // the operand that go_o asked for
    output cache_ask_t                        ask_o,
    // M1
    output search_t                           search_o,
    output cache_keys_t                       keys_o,
    // M2
    input  wire found_t                       found_i,
    input  wire  [1:0][63:0]                  book_data_i,   // as book_i
    input  wire                               book_ok_i,     // the head has the result of which it was not sure
    output cache_page_t                       cache_page_o,
    input  wire cache_tell_t                  cache_tell_i,
    output leave_t                            leave_o,       // this and the next two: not from registers
    output logic                              gone_o,        // one place of the queue is free in the next cycle
    output logic                              m2_ok_o,       // there is data: a bet of X, two cycles ago, is won
    output wake_t                             wake_o,        // from registers
    // The cycle after
    output write_t                            write_o,
    output report_t                           report_o,
    // MMU
    output page_ask_t                         page_ask_o,    // this one not from a register, either
    output page_ahead_t                       page_ahead_o,
    input  wire page_end_t                    page_end_i,
    input  wire store_t                       store_left_i,  // mem_left_t.store
    input  wire page_t                        page_i,
    // Head
    output mem_left_t                         left_o         // the loads; store is 0
);
  localparam int unsigned IDX_W = $clog2(PAGES);
  localparam int unsigned BIG_W = $clog2(BIG);
  localparam int unsigned VPN_W = 27;            // of Sv39

  // What a slot of the pipe carries.
  typedef struct packed {
    logic              booked;                   // a result of a slow unit or of the head,
    logic              which;                    // and of which: as book_i
    logic              bets;                     // it may not be there: book_ok_i
    logic              is_store;
    logic [MEMQ_W-1:0] at;
    rob_t              rob;
    store_t            store;
    logic [2:0]        funct3;
    logic              writes;                   // a register:
    logic              fp;
    tag_t              tag;
    logic              known;                    // it had its page before,
    logic [43:0]       page;                     // and this is it. In M2 in any case
  } slot_t;
  logic  book_valid_q, x_valid_q, m1_valid_q, m2_valid_q;
  slot_t book_q, g, x_q, m1_q;
  /* verilator lint_off UNUSEDSIGNAL */
  slot_t m2_q;
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- S, G: the queue, or a result that is booked ----
  // Loads that try again in every cycle would leave no cycle for a store that has to
  // be written, not even for the one they wait for. So nobody may wake up for nothing.
  // The hint of the cache counts only when it becomes 1. The data of a store count only
  // when they came: with a lost bet on a load that waits, too, each would wake the other.
  logic       booked, gets_page, again_q, data_won_q, m2_certain_q;
  logic       misses, asks, mine;          // see "The question for a page"
  logic       page_event_q;
  logic [3:0] helps;
  assign booked = book_i[0].valid || book_i[1].valid;
  slop_ooo_memq #(.PLACES(PLACES), .STORES(STORES)) u_queue (
      .clk_i, .rst_ni, .flush_i(flush_i.valid), .uop_i, .wait_i, .progress_i, .places_i, .won_i,
      .wake_i(wake_o), .came_i, .data_came_i, .pause_i(pause_i.mem),
      .booked_i(booked), .hold_i,
      .event_i({cache_tell_i.again_own, (data_go_o.valid && !data_go_o.bet) || data_won_q || gets_page || unlock_i,
                cache_tell_i.again && !again_q, page_i.valid || page_event_q}), .idle_i(cache_tell_i.idle),
      .helps_i(helps), .certain_i(m2_certain_q || asks || (misses && mine)), .leave_i(leave_o), .go_o,
      .data_go_o, .left_o);
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {again_q, data_won_q} <= '0;
    else begin
      again_q    <= cache_tell_i.again;
      data_won_q <= data_go_o.valid && data_go_o.bet && data_came_i && !flush_i.valid;
    end
  always_ff @(posedge clk_i) begin
    book_q <= '0;
    book_q.booked <= 1'b1;
    book_q.which  <= !book_i[0].valid;
    book_q.bets   <= !book_i[0].valid && book_bet_i;
    book_q.funct3 <= 3'b011;                     // all 8 bytes, at offset 0
    {book_q.rob, book_q.fp, book_q.tag} <= book_i[0].valid
        ? {book_i[0].rob, book_i[0].dst.fp, book_i[0].dst.tag}
        : {book_i[1].rob, book_i[1].dst.fp, book_i[1].dst.tag};
  end
  always_comb begin
    g = book_valid_q ? book_q
        : '{booked: 1'b0, which: 1'b0, bets: 1'b0, is_store: go_o.is_store, at: go_o.at, rob: go_o.rob,
            store: go_o.store, funct3: go_o.funct3, writes: 1'b0, fp: go_o.dst.fp,
            tag: go_o.dst.tag, known: go_o.known, page: go_o.page};
    g.writes = g.fp || (g.tag != '0);
  end

  // ---- X: the address ----
  logic [11:0] offset_q;
  logic [63:0] sum;
  logic [7:0]  bytes;
  logic [1:0]  load_bank;
  always_comb begin
    sum = base_i + {{52{offset_q[11]}}, offset_q};
    if (x_q.booked) sum[11:0] = '0;
    unique case (x_q.funct3[1:0])
      2'd0: bytes = 8'h01;
      2'd1: bytes = 8'h03;
      2'd2: bytes = 8'h0f;
      2'd3: bytes = 8'hff;
    endcase
    bytes <<= sum[2:0];
  end
  assign ask_o = '{bank: load_bank, valid: x_valid_q && !x_q.is_store && !x_q.booked,
                   offset: sum[11:0], funct3: x_q.funct3,
                   ones: x_q.fp && (x_q.funct3 == 3'b010)};

  // ---- M1: the page ----
  typedef struct packed {
    logic [3:0]           mode;                  // who asked,
    logic                 any_sum, any_mxr;      // and what does not matter: page_t
    logic [VPN_W-1:IDX_W] tag;
    logic [43:0]          page;
    logic                 load_ok, store_ok, store_no;
  } entry_t;
  (* ram_style = "distributed" *) logic [$bits(entry_t)-1:0] tlb_q [0:PAGES-1];
  logic [PAGES-1:0] tlb_valid_q, tlb_good_q;     // good: whoever asked may use it
  // Beside it a table for blocks of 2 MiB whose pages are all good: what an answer
  // says for all 2 MiB goes into both. Each page of a kernel, whose memory is mapped in such
  // blocks, would need an entry of the small TLB, and ask for it first.
  typedef struct packed {
    logic [3:0]             mode;                // as in entry_t
    logic                   any_sum, any_mxr;
    logic [VPN_W-1:9+BIG_W] tag;
    logic [43:9]            block;
    logic                   store_ok;
  } big_t;
  (* ram_style = "distributed" *) logic [$bits(big_t)-1:0] big_tlb_q [0:BIG-1];
  logic [BIG-1:0]   big_valid_q;
  logic [BIG_W-1:0] big_at, big_to;              // where M1 looks, and where a page goes
  big_t             big;
  logic             big_ok;                      // it allows this load or store
  logic [3:0]       mode_q;
  logic [63:0]      addr_q;
  logic [43:0]      mapped_page;
  logic [7:0]       bytes_q;
  entry_t           entry;
  logic             whole, here, allowed, refused;
  assign big_at = addr_q[21+:BIG_W];
  assign big_to = page_i.vpage[9+:BIG_W];
  function automatic logic of_mode(input logic [3:0] a, input logic any_sum, input logic any_mxr, input logic [3:0] b);
    return (a[3:2] == b[3:2]) && (any_sum || (a[1] == b[1])) && (any_mxr || (a[0] == b[0]));
  endfunction
  always_comb begin
    entry = tlb_q[addr_q[12+:IDX_W]];
    big = big_tlb_q[big_at];
    big_ok = big_valid_q[big_at] && (big.tag == addr_q[21+BIG_W+:VPN_W-9-BIG_W]) &&
             of_mode(big.mode, big.any_sum, big.any_mxr, mode_q) && (big.store_ok || !m1_q.is_store);
    here = tlb_valid_q[addr_q[12+:IDX_W]] && (entry.tag == addr_q[12+IDX_W+:VPN_W-IDX_W]) &&
           of_mode(entry.mode, entry.any_sum, entry.any_mxr, mode_q);
    allowed = big_ok || (here && (m1_q.is_store ? entry.store_ok : entry.load_ok));
    refused = !big_ok && here && (m1_q.is_store ? entry.store_no : !entry.load_ok);
    mapped_page = m1_q.known ? m1_q.page : big_ok ? {big.block, addr_q[20:12]} : entry.page;
    // The data cache can compare both before it knows whether the large
    // translation matches. In bare mode even a retry uses the address.
    // PA[21] comes from the translated block even for a 2 MiB mapping.
    keys_o.direct = (HAS_MMU && m1_q.known) ? m1_q.page[9:0] :
                    {HAS_MMU ? big.block[9] : addr_q[21], addr_q[20:12]};
    keys_o.tlb = entry.page[9:0];
    keys_o.use_direct = !HAS_MMU || m1_q.known || big_ok;
    // Aligned, and an address of Sv39. In machine mode others are right, too,
    // but there is no memory: the head may find that out.
    unique case (m1_q.funct3[1:0])
      2'd0: whole = 1'b1;
      2'd1: whole = !addr_q[0];
      2'd2: whole = !(|addr_q[1:0]);
      2'd3: whole = !(|addr_q[2:0]);
    endcase
    whole &= (&addr_q[63:38]) || !(|addr_q[63:38]);
    search_o = '{valid: m1_valid_q && !m1_q.booked, is_store: m1_q.is_store, store: m1_q.store,
                 rob: m1_q.rob, offset: addr_q[11:0], bytes: bytes_q};
  end
  // The program sees an A or D bit change with the load or store, not later: the update
  // of the PTE is before the access in the order of memory (privileged architecture), and
  // for D in program order. But loads behind it may have read the PTE already. So if the
  // walk writes one, the head has to do this load or store, behind a flush, and the small
  // TLB forgets the answer with it. Until then nobody else may walk. It may ask a second
  // time, if it was in M1 when the answer came: that answer does not count either.
  logic wrote_q, sure_q, again;              // sure_q: page_i is for one that is certain
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) wrote_q <= 1'b0;
    else         wrote_q <= !flush_i.valid && (wrote_q || page_end_i.wrote);
  assign again = wrote_q && sure_q;
  // For the head it is the same if another page of its 2 MiB is asked for meanwhile. So then
  // the table for them gets nothing.
  logic big_comes;
  assign big_comes = page_i.valid && page_i.big && page_i.load_ok && !wrote_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      tlb_valid_q <= '0;
      big_valid_q <= '0;
    end else if (flush_i.valid && flush_i.steer && (!flush_i.to_head || wrote_q)) begin
      tlb_valid_q <= forget_i ? '0 : tlb_valid_q & tlb_good_q;
      if (forget_i) big_valid_q <= '0;
    end else begin
      if (page_i.valid) tlb_valid_q[page_i.vpage[IDX_W-1:0]] <= 1'b1;
      if (big_comes) big_valid_q[big_to] <= 1'b1;
    end
  always_ff @(posedge clk_i) begin
    mode_q <= mode_i;
    if (page_i.valid) begin
      tlb_good_q[page_i.vpage[IDX_W-1:0]] <= page_i.load_ok && !page_i.store_no && !again;
      tlb_q[page_i.vpage[IDX_W-1:0]] <= entry_t'{
          mode: mode_q, any_sum: page_i.any_sum, any_mxr: page_i.any_mxr,
          tag: page_i.vpage[VPN_W-1:IDX_W], page: page_i.page, load_ok: page_i.load_ok && !again,
          store_ok: page_i.store_ok && !again, store_no: page_i.store_no || again};
    end
    if (big_comes)
      big_tlb_q[big_to] <= big_t'{mode: mode_q, any_sum: page_i.any_sum, any_mxr: page_i.any_mxr,
                             tag: page_i.vpage[VPN_W-1:9+BIG_W], block: page_i.page[43:9],
                             store_ok: page_i.store_ok};
  end

  // ---- M2: the answer ----
  logic             allowed_q, redo_q;           // it has its page; the head has to do it
  logic [VPN_W-1:0] vpage_q;

  // Only a first attempt needs a hint. A rejected bank leaves the translated
  // page in the memory queue, so no prediction is needed to make progress.
  if (BANK_HINT && HAS_MMU) begin : g_bank
    (* ram_style = "distributed" *) logic [1:0] hint [0:511];
    initial for (int i = 0; i < 512; i++) hint[i] = '0;
    assign load_bank = x_q.known ? x_q.page[1:0] : hint[sum[20:12] ^ sum[29:21]];
    always_ff @(posedge clk_i)
      if (m2_valid_q && allowed_q && !m2_q.is_store)
        hint[vpage_q[8:0] ^ vpage_q[17:9]] <= m2_q.page[1:0];
  end else begin : g_direct_bank
    assign load_bank = BANK_HINT ? sum[13:12] : '0;
  end
  logic             hit, data;
  always_comb begin
    hit = found_i.overlap ? found_i.covers && (found_i.page == m2_q.page) : cache_tell_i.hit;
    data = (m2_q.booked && (!m2_q.bets || book_ok_i)) || (allowed_q && !m2_q.is_store && hit);
    gets_page = m2_valid_q && allowed_q && m2_q.is_store;
    cache_page_o = '{ok: m2_valid_q && allowed_q && !m2_q.is_store,
                     fetch: m2_valid_q && allowed_q && !m2_q.is_store && !found_i.overlap &&
                            ((EARLY != 0) || m2_certain_q),
                     page: m2_q.page, other: m2_q.booked || found_i.overlap,
                     data: m2_q.booked ? book_data_i[m2_q.which] : found_i.data};
    leave_o = '{valid: m2_valid_q && !m2_q.booked, at: m2_q.at,
                answer: redo_q ? M_REDO : (data || (allowed_q && m2_q.is_store)) ? M_DATA : M_LATER,
                known: allowed_q, page: m2_q.page};
    gone_o = leave_o.valid && (leave_o.answer != M_LATER);
    // What it waits for if it stays: {its line, which is on its way, the store queue, the cache, a page}.
    helps = !allowed_q ? 4'b0001 : found_i.overlap ? 4'b0110 : cache_tell_i.comes ? 4'b1000 : 4'b0010;
    m2_ok_o = data;
    wake_o = '{bet: x_valid_q && x_q.writes && ((x_q.booked && !x_q.bets) || !no_bets_i),
               bet_won: x_q.booked && !x_q.bets,
               bet_fp: x_q.fp, bet_tag: x_q.tag, m2_fp: m2_q.fp, m2_tag: m2_q.tag,
               sure: write_o.valid, sure_fp: write_o.fp, sure_tag: write_o.tag};
  end

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {book_valid_q, x_valid_q, m1_valid_q, m2_valid_q} <= '0;
    else if (flush_i.valid) {book_valid_q, x_valid_q, m1_valid_q, m2_valid_q} <= '0;
    else begin
      book_valid_q <= booked;
      x_valid_q    <= book_valid_q || (go_o.valid && came_i);
      m1_valid_q   <= x_valid_q;
      m2_valid_q   <= m1_valid_q;
    end
  always_ff @(posedge clk_i) begin
    x_q          <= g;
    offset_q     <= go_o.offset;
    m1_q         <= x_q;
    addr_q       <= sum;
    bytes_q      <= bytes;
    m2_q         <= m1_q;
    // Bare keeps the permission checks, but even a retry has its page in the address.
    m2_q.page    <= HAS_MMU ? mapped_page : addr_q[55:12];
    allowed_q    <= !m1_q.booked && (m1_q.known || (whole && allowed));
    redo_q       <= !m1_q.booked && !m1_q.known && (!whole || refused);
    vpage_q      <= addr_q[12+:VPN_W];
    m2_certain_q <= certain(progress_i.any_open, progress_i.open, m1_q.rob);
  end

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      write_o  <= '0;
      report_o <= '0;
    end else begin
      write_o <= '{valid: m2_valid_q && m2_q.writes && data && !flush_i.valid, fp: m2_q.fp, tag: m2_q.tag,
                   data: cache_tell_i.data};
      // From the moment it has its page, a load or store cannot fail any more.
      report_o <= '{valid: m2_valid_q && !flush_i.valid && (data || redo_q || (allowed_q && !m2_q.known)),
                    at: ROB_W'(m2_q.rob), done: data, shut: allowed_q && !m2_q.known, fail: redo_q};
    end

  // ---- The question for a page ----
  // It leaves in M2. Without an answer at once it stays in ask_q, and there is only one at
  // a time. On a wrong path it may only look into the TLB of the MMU. If that does not
  // have the page, it waits here until its instruction is certain, or until another one
  // wants to ask.
  typedef struct packed {
    logic             valid;
    logic             waits;
    logic             certain;
    logic             behind;                  // a store: some older load has no data yet,
    logic             first;                   // and all older stores are written
    rob_t             rob;
    logic             is_store;
    store_t           store;
    logic [VPN_W-1:0] vpage;
  } ask_t;
  // The page of an instruction that was certain stays in the small TLB until this one has
  // passed, or two pages with one place could push each other out for ever.
  typedef struct packed {
    logic             valid;
    rob_t             rob;
    logic [IDX_W-1:0] place;
  } keep_t;
  ask_t       ask_q;
  keep_t      keep_q;
  logic       walk, busy;                  // of ask_q: may walk; is asked in this cycle, if M2 does not ask
  logic       passes, same;                // M2: has its page or goes to the head; wants the same as ask_q
  logic       kept, lets_go;               // M2: may not use this place; is the one of keep_q
  logic       blocks_q, soon_q;            // somebody had to wait for keep_q; asked in the last cycle
  logic [1:0] came_q;                      // the answer came one cycle ago, or two: M1 did not see it
  logic       ahead_m1_q, ahead_ask_q;     // whose page_ahead_o was
  function automatic logic [51:0] extend(input logic [VPN_W-1:0] vpage);
    return {{(52-VPN_W){vpage[VPN_W-1]}}, vpage};
  endfunction
  // The page mux before the MMU must not wait for all six control bits of
  // ask_q. Compute next cycle's busy in parallel for both possible requests
  // so the choice from M2 need not go through the ordering comparisons.
  function automatic logic active_next(input rob_t rob, input logic is_store,
                                       input store_t store, input logic waits);
    logic may_walk;
    may_walk = certain(progress_i.any_open, progress_i.open, rob) &&
               (!is_store || ((store == store_left_i) && !(left_o.load && rob_before(left_o.load_rob, rob))));
    return may_walk || !(waits || page_end_i.none);
  endfunction
  logic ahead_busy_q;
  always_comb begin
    // The program sees a D bit in program order. So before a walk sets one, older stores have
    // to be written, and older loads need their data: one of them may read that PTE.
    walk = ask_q.certain && (!ask_q.is_store || (ask_q.first && !ask_q.behind));
    busy = ask_q.valid && (walk || !ask_q.waits);
    misses = m2_valid_q && !m2_q.booked && !allowed_q && !redo_q;
    passes = m2_valid_q && !m2_q.booked && (allowed_q || redo_q);
    mine = ask_q.valid && (ask_q.rob == m2_q.rob);
    same = (ask_q.vpage == vpage_q) && (ask_q.is_store == m2_q.is_store);
    lets_go = keep_q.valid && passes && (keep_q.rob == m2_q.rob);
    kept = keep_q.valid && (keep_q.place == vpage_q[IDX_W-1:0]);
    // The one that is certain goes first, or the others could take turns for ever.
    asks = misses && !mine &&
           (m2_certain_q || (!busy && !kept && !(same && (ask_q.valid || (came_q != '0)))));
    // In its first cycle it only looks, also if it is certain: whether it may walk goes a
    // long way through the MMU, so that comes from a register. Who walks is certain, so
    // nobody asks from M2 in that cycle.
    page_ask_o = asks ? '{valid: 1'b1, walk: 1'b0, is_store: m2_q.is_store, ahead: ahead_m1_q,
                          walk_ahead: 1'b0, vpage: extend(vpage_q)}
                      : '{valid: busy, walk: 1'b0, is_store: ask_q.is_store, ahead: ahead_ask_q,
                          walk_ahead: 1'b0, vpage: extend(ask_q.vpage)};
    page_ask_o.walk = ask_q.valid && walk;
    page_ask_o.walk_ahead = ahead_ask_q;
    page_ahead_o = ahead_busy_q ? '{waits: 1'b1, is_store: ask_q.is_store, vpage: extend(ask_q.vpage)}
                                : '{waits: 1'b0, is_store: m1_q.is_store, vpage: extend(addr_q[12+:VPN_W])};
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      ask_q <= '0;
      ahead_busy_q <= 1'b0;
      keep_q <= '0;
      came_q <= '0;
      {page_event_q, soon_q, blocks_q, ahead_m1_q, ahead_ask_q, sure_q} <= '0;
    end else begin
      if (asks)
        ask_q <= '{valid: 1'b1, waits: 1'b0, certain: 1'b0, behind: 1'b0, first: 1'b0, rob: m2_q.rob,
                   is_store: m2_q.is_store, store: m2_q.store, vpage: vpage_q};
      ask_q.certain <= certain(progress_i.any_open, progress_i.open, asks ? m2_q.rob : ask_q.rob);
      ask_q.behind <= left_o.load && rob_before(left_o.load_rob, asks ? m2_q.rob : ask_q.rob);
      // Whoever is the first store stays it until it has its page: so a register may say it.
      ask_q.first <= asks ? m2_q.store == store_left_i : ask_q.store == store_left_i;
      if (page_end_i.none) ask_q.waits <= 1'b1;
      ahead_busy_q <= asks ? active_next(m2_q.rob, m2_q.is_store, m2_q.store, 1'b0)
                           : ask_q.valid && active_next(ask_q.rob, ask_q.is_store, ask_q.store, ask_q.waits);
      if (flush_i.valid || page_end_i.done || (passes && mine)) begin
        ask_q.valid <= 1'b0;
        ahead_busy_q <= 1'b0;
      end
      if (page_end_i.done && (asks ? m2_certain_q : ask_q.certain && !(passes && mine)))
        keep_q <= asks ? '{valid: 1'b1, rob: m2_q.rob, place: vpage_q[IDX_W-1:0]}
                       : '{valid: 1'b1, rob: ask_q.rob, place: ask_q.vpage[IDX_W-1:0]};
      else if (lets_go) keep_q.valid <= 1'b0;
      if (flush_i.valid) keep_q.valid <= 1'b0;
      // Who waits for a page tries again when one comes (page_i), when others may ask again,
      // and three cycles after a question without an answer at once: that is just in time for
      // a page of 4 KiB from the second level of the TLB.
      page_event_q <= page_end_i.none || soon_q || (lets_go && blocks_q);
      soon_q       <= asks && !page_end_i.done && !page_end_i.none;
      blocks_q     <= (blocks_q && !lets_go) || (misses && kept);
      came_q       <= {came_q[0] && !asks, page_end_i.done};
      ahead_m1_q   <= !busy;
      ahead_ask_q  <= busy && !asks;
      sure_q       <= asks ? m2_certain_q : walk;
    end

`ifndef SYNTHESIS
  // What the load pipe promises (docs/VERIFICATION.md), and what it relies on.
  logic chk_flushed_q;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) chk_flushed_q <= 1'b0;
    else begin
      chk_flushed_q <= flush_i.valid;
      if (chk_flushed_q && (book_valid_q || x_valid_q || m1_valid_q || m2_valid_q || wake_o.bet ||
                            wake_o.sure || write_o.valid || report_o.valid || leave_o.valid ||
                            search_o.valid || ask_o.valid || cache_page_o.fetch))
        $error("slop_ooo_mem: a removed instruction goes on");
      if ((EARLY == 0) && cache_page_o.fetch &&
          !certain(progress_i.any_open, progress_i.open, m2_q.rob))
        $error("slop_ooo_mem: a line for an instruction that can be removed");
      if (page_ask_o.valid && page_ask_o.walk && flush_i.valid)
        $error("slop_ooo_mem: a flush before the answer to a question that may walk");
      if ((page_end_i.done || page_end_i.none) && !page_ask_o.valid)
        $error("slop_ooo_mem: an answer that nobody asked for");
      if (asks && m2_certain_q && ask_q.valid && ask_q.certain)
        $error("slop_ooo_mem: two instructions are the oldest one that can fail");
      if (page_ask_o.valid && (mode_i != mode_q)) $error("slop_ooo_mem: a new mode during a question");
      if (page_i.valid && page_i.store_ok && page_i.store_no)
        $error("slop_ooo_mem: a page that is allowed and refused for stores");
      if (!HAS_MMU && m1_valid_q && !m1_q.booked && (m1_q.known || (whole && allowed)) &&
          (addr_q[63:12] != {8'd0, mapped_page}))
        $error("slop_ooo_mem: a permitted Bare access changed its address");
    end
`endif
endmodule
`default_nettype wire
