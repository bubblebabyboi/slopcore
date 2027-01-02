// slop_ooo_mem, the memory queue and the load pipe of the out-of-order
// core: every load and store that goes in leaves once, unless a flush removes
// it; it starts only when its operand is there or announced, a load only after
// all older stores have been tried, and not as long as an access of the head before it
// holds it; a start whose operand has not come is no
// try, and it starts again; each try gets one answer; who has to wait tries
// again after 16 cycles at the latest, one that waits for a page also after every event that
// may help, and never without a reason; only for one that nothing older can remove the page
// tables are read, or a line; and such a one gets its question through, and then its page. A
// result that another unit has booked comes out once and under its name; one that the head did not
// have in time does not.
//
// Two loads or stores, any two, are watched: whatever is in the queue under the
// numbers (of the reorder buffer) that the solver chose during the first reset.
//
// Assumptions, all on inputs, as rename, the reorder buffer and the ALU queues
// keep them:
//   - new ones come only when there is a place, and a number is not used twice
//     at the same time; stores are numbered one after the other
//   - an operand waits for nothing if there is none, and not for a result that
//     is announced for good in this very cycle
//   - an operand comes if the queue says that nothing is open; if it says that a
//     bet is, then only if whoever makes the operand has won or has its data
//   - "nothing older can fail any more" stays true until a flush
//   - a load or store in the queue that has not found its page can still fail
//   - a page comes one cycle after the end of a question, as it was asked, and is never
//     both allowed and refused for stores. Without a walk nothing is refused
//   - older stores have been written until the end of a walk for a store
//   - the numbers say who is older, and there are not more than the reorder buffer has places
// Everything else may happen at any time: results, bookings, pauses, flushes,
// pages, hits, and what the store queue finds.
`default_nettype none
module fv_ooo_mem
  import slop_ooo_pkg::*;
#(
    parameter int PLACES = 4,
    parameter int STORES = 4,
    parameter int PAGES  = 2,
    parameter int BIG    = 2,
    parameter int EARLY  = 0
) (
    input wire                        clk_i,
    input wire                        rst_ni,
    input wire flush_t                flush_i,
    input wire                        forget_i,
    input wire  [3:0]                 mode_i,
    input wire progress_t             progress_i,
    input wire rob_t                  oldest_i,   // some place that nobody here is older than
    input wire uop_t    [1:0]         uop_i,
    input wire wait_t   [1:0][1:0]    wait_i,
    input wire places_t               places_i,
    input wire won_t                  won_i,
    input wire                        no_bets_i,
    input wire                        came_i,
    input wire                        data_came_i,
    input wire pause_t                pause_i,
    input wire hold_t                 hold_i,
    input wire                        unlock_i,
    input wire book_t   [1:0]         book_i,
    input wire                        book_bet_i,
    input wire                        book_ok_i,
    input wire  [63:0]                base_i,
    input wire found_t                found_i,
    input wire  [1:0][63:0]           book_data_i,
    input wire cache_tell_t           cache_tell_i,
    input wire page_t                 page_i,
    input wire page_end_t             page_end_i,
    input wire store_t                store_left_i,
    input wire rob_t    [1:0]         number_i,      // of the two that are watched
    input wire logic    [1:0][63:0]   address_i,     // their addresses
    input wire store_t                store_n_i      // of the next store after a flush
);
  logic       started = 1'b0;              // the first reset is over
  rob_t [1:0] number;
  logic [1:0][63:0] address;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!started) number <= number_i;
    if (!started) address <= address_i;
  end

  mem_go_t     go;
  data_go_t    data_go;
  cache_ask_t  ask;
  search_t     search;
  cache_page_t cache_page;
  leave_t      leave;
  logic        gone, m2_ok;
  wake_t       wake;
  write_t      write;
  report_t     report;
  page_ask_t   page_ask, asked_q;          // asked_q: in the last cycle
  page_ahead_t page_ahead, ahead_q;
  mem_left_t   left;
  slop_ooo_mem #(.PLACES(PLACES), .STORES(STORES), .PAGES(PAGES), .BIG(BIG), .EARLY(EARLY)) dut (
      .clk_i, .rst_ni, .flush_i, .forget_i, .mode_i, .progress_i, .uop_i, .wait_i, .places_i, .won_i, .pause_i,
      .hold_i, .unlock_i, .book_i, .book_bet_i, .book_ok_i, .no_bets_i, .go_o(go), .data_go_o(data_go), .came_i, .data_came_i, .base_i, .ask_o(ask), .search_o(search), .found_i,
      .book_data_i, .keys_o(), .cache_page_o(cache_page), .cache_tell_i, .leave_o(leave), .gone_o(gone),
      .m2_ok_o(m2_ok), .wake_o(wake), .write_o(write), .report_o(report), .page_ask_o(page_ask),
      .page_ahead_o(page_ahead), .page_end_i, .page_i, .store_left_i, .left_o(left));

  // ---- What comes in ----
  localparam int VPN_W = 27;               // of Sv39
  typedef struct packed {                  // entry_t of the small TLB, a vector in its RAM
    logic [5:0]                     who;
    logic [VPN_W-$clog2(PAGES)-1:0] tag;
    logic [43:0]                    page;
    logic                           load_ok, store_ok, store_no;
  } tlb_t;
  typedef struct packed {                  // and big_t of the table for blocks of 2 MiB
    logic [5:0]                     who;
    logic [VPN_W-9-$clog2(BIG)-1:0] tag;
    logic [43:9]                    block;
    logic                           store_ok;
  } block_t;
  tlb_t   [PAGES-1:0] tlb;
  block_t [BIG-1:0]   blocks;
  for (genvar p = 0; p < PAGES; p++) begin : g_tlb
    assign tlb[p] = dut.tlb_q[p];
  end
  for (genvar b = 0; b < BIG; b++) begin : g_big
    assign blocks[b] = dut.big_tlb_q[b];
  end
  // The small TLB, or the table for blocks of 2 MiB, allows it, in any mode.
  function automatic logic in_tlb(input logic [51:0] vpage, input logic store);
    logic yes;
    yes = 1'b0;
    for (int p = 0; p < PAGES; p++)
      yes |= dut.tlb_valid_q[p] && ({tlb[p].tag, $clog2(PAGES)'(p)} == VPN_W'(vpage)) &&
             (store ? tlb[p].store_ok : tlb[p].load_ok);
    for (int b = 0; b < BIG; b++)
      yes |= dut.big_valid_q[b] && ({blocks[b].tag, $clog2(BIG)'(b)} == vpage[VPN_W-1:9]) &&
             (!store || blocks[b].store_ok);
    return yes;
  endfunction
  localparam int CW = $clog2(PLACES + 1), SW = $clog2(STORES + 1);
  logic          flush;
  logic [1:0]    enters, is_store;
  logic [1:0][1:0] is;                     // [w][lane]: this lane brings the watched one w
  logic [CW-1:0] used_q;                   // places that are taken
  store_t        put_n_q, take_n_q;        // numbers of the next store, and of the next data
  store_t        waiting;                  // stores whose data have not been sent
  logic          data_sent;                // these have
  logic [1:0]    in_q;                     // they are in the queue
  logic          ended_q;                  // a question has ended: the page comes
  store_t        store_left_q;
  assign flush = flush_i.valid;
  assign waiting = put_n_q - take_n_q;
  assign data_sent = data_go.valid && data_came_i;
  always_comb begin
    logic order, nothing;
    for (int l = 0; l < 2; l++) begin
      enters[l] = uop_i[l].d.valid && (uop_i[l].d.unit inside {U_LOAD, U_STORE});
      is_store[l] = enters[l] && (uop_i[l].d.unit == U_STORE);
      for (int w = 0; w < 2; w++) is[w][l] = enters[l] && (uop_i[l].rob == number[w]);
    end
    m_numbers: assume (number[0] != number[1]);
    m_room:    assume (int'(used_q) + $countones(enters) <= PLACES);
    m_stores:  assume (int'(waiting) + $countones(is_store) <= STORES);
    order = (!is_store[0] || (uop_i[0].store == put_n_q)) &&
            (!is_store[1] || (uop_i[1].store == put_n_q + store_t'(is_store[0])));
    m_order:   assume (order);
    nothing = 1'b1;
    for (int l = 0; l < 2; l++)
      for (int s = 0; s < 2; s++) begin
        if (!uop_i[l].src[s].used) nothing &= wait_i[l][s] == '0;
        if (wait_i[l][s].load)
          nothing &= !(wake.sure && (wake.sure_tag == uop_i[l].src[s].from.tag) &&
                       (wake.sure_fp == ((s == 1) && uop_i[l].src[s].from.fp)));
      end
    m_wait:    assume (nothing);
    m_won:     assume ((won_i & ~places_i.gone) == '0);
    m_came:    assume ((came_i || go.bet || !go.valid) && (data_came_i || data_go.bet || !data_go.valid));
    m_end:     assume (!(page_end_i.done && page_end_i.none) && (page_ask.valid || (page_end_i == '0)) &&
                       !(page_end_i.none && page_ask.walk));
    m_page:    assume ((page_i.valid == ended_q) && !(page_i.store_ok && page_i.store_no) &&
                       (!page_i.valid || ((page_i.vpage == asked_q.vpage) &&
                                          (asked_q.walk || (page_i.load_ok && !page_i.store_no)))));
    // Before its answer a walk may write an A or D bit, but not for what the small TLB
    // allows, or what has just been found there: that has them.
    m_wrote:   assume (!page_end_i.wrote ||
                       (page_ask.valid && page_ask.walk && asked_q.valid && asked_q.walk && !ended_q &&
                        !page_end_i.done && !in_tlb(page_ask.vpage, page_ask.is_store) && !(dut.passes && dut.mine)));
    m_left:    assume (!(asked_q.valid && asked_q.walk && asked_q.is_store) || (store_left_i == store_left_q));
  end
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      used_q <= '0;
      put_n_q <= '0;
      take_n_q <= '0;
      ended_q <= 1'b0;
    end else begin
      ended_q <= page_end_i.done && !flush;
      used_q <= flush ? '0 : used_q + CW'($countones(enters)) - CW'(gone);
      put_n_q <= flush ? store_n_i : put_n_q + store_t'($countones(is_store));
      take_n_q <= flush ? store_n_i : take_n_q + store_t'(data_sent);
    end

  // ---- What is known about the two ----
  typedef struct packed {                  // an operand
    logic [1:0][ALUQ-1:0] place;           // the ALU instructions that have not started for good,
    logic [1:0][ALUQ-1:0] view;            // or not at all
    logic                 load;            // its data are not there,
    logic                 bet;             // but announced in the last cycle
    logic                 used, fp;
    logic [BANK_W-1:0]    bank;
    tag_t                 tag;
  } operand_t;
  typedef struct packed {
    logic                 is_store;
    store_t               store;
    logic [11:0]          offset;
    logic [2:0]           funct3;
    logic                 writes, fp;
    tag_t                 tag;
  } what_t;
  operand_t [1:0][1:0] op_q;
  what_t    [1:0]      what_q;
  logic                first_q;            // number 0 came before number 1, while both are here
  logic [1:0]          tried_q, x_q, m1_q, m2_q, late_q;
  logic [1:0]          won_q;              // in X: the first try, on a bet that it has won
  logic [1:0]          held_q, held_last_q, was_held_q;  // the head holds it: now, in the last cycle, once
  logic [1:0]          known_q;            // it has found its page:
  logic [1:0][43:0]    page_q;
  logic [1:0]          data_q;             // the data of a store have not been sent
  logic [1:0][4:0]     again_q;            // cycles since the last "later", up to 17
  logic [1:0]          certain_q;          // in the last cycle, as the next ones:
  logic [1:0]          there_q, could_q;   // its operand was there; it could have started
  logic [1:0]          sendable_q;         // the data was next, and the operand there
  logic [1:0][1:0]     open_q;             // an operand was only announced
  logic                slot_q, ports_q, flushed_q;
  logic                lost_q;             // what was in G had no operand
  // Something new since its last start: a page, the end of a question or its third cycle, the
  // hint of the cache, data of a store that came, one that left, the clock, or that nothing
  // older can fail any more.
  logic [1:0]          reason_q, new_certain, try_certain_q;
  logic                news, news_q, sent_q, again_last_q;
  logic [3:0]          clock_q;
  logic                page_news, page_news_q, asked_new_q;
  logic [1:0]          for_page_q, for_line_q;  // its last answer was "later": for a page, or for the line that comes;
  logic [1:0]          woken_q;               // and something came for it
  logic [1:0]          word_q;                // the hint for the line that comes, since its last start, and since
                                              // that line was asked for: only news for_line_q
  logic                word_last_q;
  assign page_news = page_i.valid || page_news_q;
  assign news = page_news || (cache_tell_i.again && !again_last_q) || data_sent || sent_q || gone ||
                unlock_i || (clock_q == '1);
  logic [REG_W:0]      m2_name_q;          // the register in M2

  logic [1:0] goes, tried, away, there, data_there, could, sure_now, sends;
  logic [1:0][1:0] late, open;             // the data of a load are not there; the operand is not
  logic [1:0][PLACES-1:0] at;              // where they are in the queue
  always_comb
    for (int w = 0; w < 2; w++) begin
      goes[w] = go.valid && (go.rob == number[w]);
      sends[w] = data_go.valid && data_q[w] && (take_n_q == what_q[w].store);
      tried[w] = tried_q[w] || (goes[w] && !go.bet);
      for (int s = 0; s < 2; s++) begin
        late[w][s] = op_q[w][s].load &&
                     !(wake.sure && ({wake.sure_fp, wake.sure_tag} == {op_q[w][s].fp, op_q[w][s].tag}));
        open[w][s] = ((op_q[w][s].place & ~won_i) != '0) || late[w][s];
      end
      away[w] = goes[w] || x_q[w] || m1_q[w] || m2_q[w] || late_q[w];
      there[w] = (op_q[w][0].view == '0) && (!late[w][0] || op_q[w][0].bet);
      data_there[w] = (op_q[w][1].view == '0) && (!late[w][1] || op_q[w][1].bet);
      for (int i = 0; i < PLACES; i++) at[w][i] = dut.u_queue.valid_q[i] && (dut.u_queue.rob_q[i] == number[w]);
      could[w] = in_q[w] && !away[w] && (tried[w] ? (again_q[w] == 5'd17) || woken_q[w] : there[w]);
      // Woken earlier: only the queue knows that.
      for (int i = 0; i < PLACES; i++)
        if (at[w][i]) could[w] = (could[w] || (in_q[w] && tried[w] && !away[w] && !dut.u_queue.rest_q[i])) &&
                                 ((dut.u_queue.stores_q[i] & ~dut.u_queue.won_q) == '0) && !held_q[w];
      sure_now[w] = certain(progress_i.any_open, progress_i.open, number[w]);
      new_certain[w] = sure_now[w] && !try_certain_q[w] && tried_q[w] && (!away[w] || late_q[w]);
    end

  // No number twice in the queue, and behind one that has not found its page nobody is certain.
  function automatic logic came_first(input int i, input int j);
    return (i < j) ? dut.u_queue.before_q[i][j] : !dut.u_queue.before_q[j][i];
  endfunction
  localparam rob_t ROB_SIZE = rob_t'(1 << ROB_W);
  function automatic rob_t age(input rob_t r);
    return r - oldest_i;
  endfunction
  rob_t asker, asker_q;                    // who asks for a page
  logic behind_q;                          // a load without data was older than that one
  logic store_goes;                        // a store asks, and none was
  rob_t oldest_last_q;
  assign store_goes = dut.ask_q.valid && dut.ask_q.is_store && !dut.ask_q.behind;
  logic none_certain, numbers;
  assign asker = dut.asks ? dut.m2_q.rob : dut.ask_q.rob;
  always_comb begin
    none_certain = 1'b1;
    numbers = !(&enters) || (age(uop_i[0].rob) < age(uop_i[1].rob));
    for (int l = 0; l < 2; l++) numbers &= !enters[l] || (age(uop_i[l].rob) < ROB_SIZE);
    for (int i = 0; i < PLACES; i++) if (dut.u_queue.valid_q[i]) begin
      for (int l = 0; l < 2; l++) numbers &= !enters[l] || (uop_i[l].rob != dut.u_queue.rob_q[i]);
      for (int j = 0; j < PLACES; j++)
        if ((i != j) && dut.u_queue.valid_q[j] && !dut.u_queue.known_q[i] && came_first(i, j))
          none_certain &= !certain(progress_i.any_open, progress_i.open, dut.u_queue.rob_q[j]);
      numbers &= age(dut.u_queue.rob_q[i]) < ROB_SIZE;
      for (int j = 0; j < PLACES; j++)
        if ((i != j) && dut.u_queue.valid_q[j] && came_first(i, j))
          numbers &= age(dut.u_queue.rob_q[i]) < age(dut.u_queue.rob_q[j]);
      for (int l = 0; l < 2; l++) numbers &= !enters[l] || (age(dut.u_queue.rob_q[i]) < age(uop_i[l].rob));
    end
    m_open:    assume (none_certain);
    m_numbers_all: assume (numbers);
  end

  for (genvar w = 0; w < 2; w++) begin : g_rules
    always_comb begin
      m_once:    assume (!(&is[w]) && !(|is[w] && in_q[w]));
      m_certain: assume (!(in_q[w] && certain_q[w]) || sure_now[w]);
      // The store queue goes on to the next store when it has written one, and that one has
      // left this queue long ago.
      m_left_stays: assume (!(in_q[w] && what_q[w].is_store && (what_q[w].store == store_left_q)) ||
                            (store_left_i == store_left_q));
      // Its operand stays, so it has one address.
      m_address: assume (!x_q[w] || (dut.sum == address[w]));
      m_operand: assume (!(goes[w] && came_i) ||
                         (((op_q[w][0].place & ~won_i) == '0) && (!op_q[w][0].load || m2_ok)));
    end
  end

  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      {in_q, x_q, m1_q, m2_q, late_q, data_q, there_q, could_q, sendable_q, certain_q} <= '0;
      {slot_q, ports_q, flushed_q, lost_q, won_q} <= '0;
      {news_q, sent_q, again_last_q, clock_q} <= '0;
      {page_news_q, asked_new_q, for_page_q, for_line_q, woken_q, word_q, word_last_q} <= '0;
    end else begin
      page_news_q <= page_end_i.none || asked_new_q || (dut.lets_go && dut.blocks_q);
      asked_new_q <= dut.asks && !page_end_i.done && !page_end_i.none;
      flushed_q <= flush;
      lost_q <= go.valid && !came_i;
      news_q <= news;
      sent_q <= data_sent && !flush;
      again_last_q <= cache_tell_i.again;
      word_last_q <= cache_tell_i.again_own && !cache_tell_i.idle;
      clock_q <= clock_q + 4'd1;
      slot_q <= !pause_i.mem && !book_i[0].valid && !book_i[1].valid && !flush;
      ports_q <= !pause_i.mem && !flush;
      if (|is[0] && !(|is[1])) first_q <= 1'b0;
      if (|is[1] && !(|is[0])) first_q <= 1'b1;
      if (|is[0] && |is[1]) first_q <= is[0][0];
      for (int w = 0; w < 2; w++) begin
        x_q[w]        <= goes[w] && came_i && !flush;
        won_q[w]      <= goes[w] && came_i && go.bet && !flush;
        open_q[w]     <= open[w];
        m1_q[w]       <= x_q[w] && !flush;
        m2_q[w]       <= m1_q[w] && !flush;
        late_q[w]     <= m2_q[w] && (leave.answer == M_LATER) && !flush;
        in_q[w]       <= (|is[w] || (in_q[w] && !(m2_q[w] && (leave.answer != M_LATER)))) && !flush;
        there_q[w]    <= there[w];
        could_q[w]    <= could[w] && !flush;
        // Behind data that have not come the next ones do not go.
        sendable_q[w] <= data_q[w] && !sends[w] && data_there[w] && !flush && (data_sent || !data_go.valid) &&
                         (what_q[w].store == take_n_q + store_t'(data_go.valid));
        certain_q[w]  <= sure_now[w] && (in_q[w] || |is[w]) && !flush;
        tried_q[w]    <= tried[w] || won_q[w];
        held_q[w]     <= held_q[w] && hold_i.valid && rob_before(hold_i.rob, number[w]);
        held_last_q[w] <= held_q[w];
        was_held_q[w] <= was_held_q[w] || held_q[w];
        if (m2_q[w] && leave.known && !known_q[w]) begin
          known_q[w] <= 1'b1;
          page_q[w]  <= leave.page;
        end
        reason_q[w]   <= goes[w] ? news_q || news : reason_q[w] || news || new_certain[w];
        if (m2_q[w]) begin
          for_page_q[w] <= !leave.known;
          for_line_q[w] <= leave.known && !found_i.overlap && cache_tell_i.comes;
          try_certain_q[w] <= certain_q[w] || dut.asks ||
                              (dut.ask_q.valid && (dut.ask_q.rob == number[w]) && !leave.known);
        end
        word_q[w]     <= (cache_tell_i.again_own || (goes[w] ? word_last_q : word_q[w])) &&
                         !(cache_tell_i.idle && away[w] && !late_q[w]);
        woken_q[w]    <= in_q[w] && tried[w] && (!away[w] || late_q[w]) &&
                         ((for_page_q[w] && page_news) || (for_line_q[w] && cache_tell_i.again_own) || (woken_q[w] && !late_q[w]));
        again_q[w]    <= m2_q[w] ? 5'd1 : (again_q[w] == 5'd17) ? 5'd17 : again_q[w] + 5'd1;
        data_q[w]     <= data_q[w] && !(sends[w] && data_came_i) && !flush;
        for (int s = 0; s < 2; s++) begin
          op_q[w][s].place <= op_q[w][s].place & ~places_i.gone;
          op_q[w][s].view <= op_q[w][s].place & ~(places_i.gone | places_i.started);
          op_q[w][s].load <= late[w][s];
          op_q[w][s].bet <= wake.bet && ({wake.bet_fp, wake.bet_tag} == {op_q[w][s].fp, op_q[w][s].tag});
        end
        for (int l = 0; l < 2; l++)
          if (is[w][l]) begin
            tried_q[w] <= 1'b0;
            known_q[w] <= 1'b0;
            // The head knows all before this group, but not lane 0.
            held_q[w]  <= (hold_i.valid && rob_before(hold_i.rob, number[w]) && (!is_store[l] || hold_i.stores)) ||
                          ((l == 1) && uop_i[0].d.valid && uop_i[0].d.bars && (!is_store[l] || uop_i[0].d.insn[6]));
            was_held_q[w] <= 1'b0;
            data_q[w]  <= is_store[l] && !flush;
            what_q[w]  <= '{is_store: is_store[l], store: uop_i[l].store, offset: uop_i[l].d.offset,
                            funct3: uop_i[l].d.op[2:0], writes: uop_i[l].d.writes,
                            fp: uop_i[l].dst.fp, tag: uop_i[l].dst.tag};
            for (int s = 0; s < 2; s++)
              op_q[w][s] <= '{place: wait_i[l][s].place, view: wait_i[l][s].place & ~places_i.started,
                              load: wait_i[l][s].load,
                              bet: wake.bet && uop_i[l].src[s].used &&
                                   (wake.bet_tag == uop_i[l].src[s].from.tag) &&
                                   (wake.bet_fp == ((s == 1) && uop_i[l].src[s].from.fp)),
                              used: uop_i[l].src[s].used, bank: uop_i[l].src[s].from.bank,
                              fp: (s == 1) && uop_i[l].src[s].used && uop_i[l].src[s].from.fp,
                              tag: uop_i[l].src[s].used ? uop_i[l].src[s].from.tag : '0};
          end
      end
    end

  // ---- What must hold ----
  logic [1:0] m2_last_q;                   // in the last cycle
  leave_t     leave_q;
  logic       was_known_q [2];
  always_ff @(posedge clk_i) begin
    asked_q <= rst_ni && !flush ? page_ask : '0;
    asker_q <= asker;
    oldest_last_q <= oldest_i;
    behind_q <= left.load && rob_before(left.load_rob, asker);
    ahead_q <= page_ahead;
    store_left_q <= store_left_i;
    leave_q <= leave;
    m2_last_q <= rst_ni ? m2_q : '0;
    m2_name_q <= {wake.m2_fp, wake.m2_tag};
    for (int w = 0; w < 2; w++) was_known_q[w] <= known_q[w];
  end

  // The answer for one that nothing can remove has come, and it has not passed M2 since.
  logic [1:0] owed_q, place_q;
  always_ff @(posedge clk_i)
    for (int w = 0; w < 2; w++) begin
      if (!rst_ni || flush || (m2_q[w] && (leave.known || (leave.answer != M_LATER)))) owed_q[w] <= 1'b0;
      else if (page_end_i.done && (asker == number[w]) && certain_q[w]) begin
        owed_q[w]  <= 1'b1;
        place_q[w] <= page_ask.vpage[0];
      end
    end

  // The walk for it wrote a PTE, which others behind it may have read before.
  logic       wrote_q;
  logic [1:0] wrote_for_q;
  always_ff @(posedge clk_i) begin
    wrote_q <= rst_ni && !flush && (wrote_q || page_end_i.wrote);
    for (int w = 0; w < 2; w++)
      wrote_for_q[w] <= rst_ni && !flush && in_q[w] && (wrote_for_q[w] || (page_end_i.wrote && (asker == number[w])));
  end

  for (genvar w = 0; w < 2; w++) begin : g_promise
    always_comb if (started && rst_ni) begin
      if (goes[w]) begin
        a_once:    assert (in_q[w] && !x_q[w] && !m1_q[w] && !m2_q[w] && !late_q[w] && !flushed_q);
        a_not_yet: assert (there_q[w] && (go.bet == open_q[w][0]));
        // Else loads could take every cycle, and the store they wait for would never get one.
        a_reason:  assert (!tried_q[w] || reason_q[w] || (for_line_q[w] && word_q[w]));
        a_stores:  assert (what_q[w].is_store || !in_q[1-w] || !what_q[1-w].is_store ||
                           tried_q[1-w] || (first_q == (w == 0)));
        a_held:    assert (!held_last_q[w]);
        a_same:    assert ((go.is_store == what_q[w].is_store) && (go.offset == what_q[w].offset) &&
                           (go.funct3 == what_q[w].funct3) && (go.base.tag == op_q[w][0].tag) &&
                           (!op_q[w][0].used || (go.base.bank == op_q[w][0].bank)) && !go.base.fp &&
                           (!what_q[w].is_store || (go.store == what_q[w].store)) &&
                           (what_q[w].writes ? (go.dst.fp == what_q[w].fp) && (go.dst.tag == what_q[w].tag)
                                             : !go.dst.fp && (go.dst.tag == '0)));
        a_known:   assert ((go.known == known_q[w]) && (!known_q[w] || (go.page == page_q[w])));
      end
      // One that can start does, or an older one. And one that has to try again
      // can after 16 cycles.
      if (could_q[w] && slot_q) begin
        a_starts:  assert (go.valid);
        a_oldest:  assert (!(goes[1-w] && in_q[1-w] && (first_q == (w == 0))));
      end
      // Each try has one answer, and that is for the right place.
      if (m2_q[w]) begin
        a_answer:  assert (leave.valid && at[w][$clog2(PLACES)'(leave.at)]);
        a_gone:    assert (gone == (leave.answer != M_LATER));
        a_line:    assert (!cache_page.fetch || (EARLY != 0) || sure_now[w]);
        a_may:     assert (!cache_page.fetch || (cache_page.ok && leave.known && !what_q[w].is_store));
        // So the head has to do it, behind a flush.
        a_wrote:   assert (!wrote_for_q[w] || (!leave.known && (leave.answer != M_DATA)));
        a_page:    assert (!leave.known || !known_q[w] || (leave.page == page_q[w]));
      end else begin
        a_other:   assert (!(leave.valid && in_q[w] && at[w][$clog2(PLACES)'(leave.at)]));
      end
      // Reports: done, shut and failed, each at most once.
      if (m2_last_q[w] && !flushed_q) begin
        a_report:  assert ((report.done == (!what_q[w].is_store && (leave_q.answer == M_DATA))) &&
                           (report.shut == (leave_q.known && !was_known_q[w])) &&
                           (report.fail == (leave_q.answer == M_REDO)) &&
                           (report.valid == (report.done || report.shut || report.fail)) &&
                           (report.at == ROB_W'(number[w])));
      end
      // The data of a store: with its operand, and as soon as it is there.
      if (sends[w]) a_data: assert (sendable_q[w] && (data_go.bet == open_q[w][1]) &&
                                    (data_go.src.tag == op_q[w][1].tag) &&
                                    (data_go.src.fp == op_q[w][1].fp) &&
                                    (!op_q[w][1].used || (data_go.src.bank == op_q[w][1].bank)));
      if (sendable_q[w] && ports_q) a_data_goes: assert (data_go.valid);
      // The head hears of every load, and of the oldest.
      if (in_q[w] && !what_q[w].is_store) begin
        a_left:    assert (left.load);
        a_left_first: assert (!(in_q[1-w] && !what_q[1-w].is_store && (first_q == (w == 0)) &&
                                (left.load_rob == number[1-w])));
      end
      // So whoever has an older load in front of him sees that some older one is left.
      if (in_q[w] && in_q[1-w] && !what_q[1-w].is_store && (first_q != (w == 0)))
        a_left_before: assert (left.load && rob_before(left.load_rob, number[w]));
      // The question for a page: from one that is here and has not found it. The page
      // tables are only for one that nothing older can remove, and for a store only when all older
      // stores are written and all older loads have their data. It hears of both one cycle later.
      if (page_ask.valid && (asker == number[w]) && !flushed_q) begin
        a_ask:     assert (in_q[w] && tried_q[w] && !known_q[w] && (page_ask.is_store == what_q[w].is_store));
        a_walk:    assert ((page_ask.walk == (certain_q[w] && !dut.asks &&
                                              (!what_q[w].is_store ||
                                               ((what_q[w].store == store_left_q) && !behind_q)))) &&
                           (!page_ask.walk || (sure_now[w] && (page_ask.walk_ahead == page_ask.ahead))));
        a_walk_first: assert (!(page_ask.walk && what_q[w].is_store) || (what_q[w].store == store_left_i));
        a_walk_order: assert (!(page_ask.walk && what_q[w].is_store && in_q[1-w] && !what_q[1-w].is_store &&
                                (first_q != (w == 0))));
      end
      // Such a one is never turned away, and its walk is not given up unless it has its page.
      if (m2_q[w] && certain_q[w] && !leave.known && (leave.answer == M_LATER))
        a_ask_now: assert (dut.asks || (dut.ask_q.valid && (dut.ask_q.rob == number[w])));
      // The first time it only looks; if that is no answer, it walks in the next cycle.
      if (asked_q.valid && (asker_q == number[w]) && !ended_q && in_q[w] && !known_q[w] && certain_q[w] &&
          (!what_q[w].is_store || ((what_q[w].store == store_left_q) && !behind_q)))
        a_ask_stays: assert (page_ask.valid && page_ask.walk && (asker == number[w]) &&
                             (page_ask.vpage == asked_q.vpage) && (page_ask.is_store == asked_q.is_store));
      // Then nobody else asks for a page with the same place, until it has passed.
      if (owed_q[w] && in_q[w] && !known_q[w] && page_ask.valid)
        a_keep: assert ((asker == number[w]) || (page_ask.vpage[0] != place_q[w]));
    end
  end
  always_comb if (started && rst_ni) begin
    // A new question comes from M2, and page_ahead was right.
    a_ahead_busy: assert (page_ahead.waits == dut.busy);
    if (dut.asks) a_ask_after: assert (leave.valid && (leave.answer == M_LATER) && !leave.known);
    if (page_ask.valid && page_ask.ahead)
      a_ahead: assert ((ahead_q.vpage == page_ask.vpage) && (ahead_q.is_store == page_ask.is_store));
    if (flushed_q) a_ask_flush: assert (!page_ask.valid);
    // Without its operand nothing asks the cache, or bets itself.
    a_lost: assert (!lost_q || (!ask.valid && !wake.bet));
    a_data_order: assert (!data_go.valid || ((data_go.store == take_n_q) && (waiting != '0)));
    // Nothing of a removed instruction comes out, and none is left in the pipe:
    // a booked result would be heard of only cycles later.
    if (flushed_q) begin
      a_flush: assert (!go.valid && !data_go.valid && !ask.valid && !search.valid && !leave.valid && !gone &&
                       !cache_page.fetch && !wake.bet && !wake.sure && !write.valid && !report.valid && !left.load);
      a_flush_pipe: assert (!dut.book_valid_q && !dut.x_valid_q && !dut.m1_valid_q && !dut.m2_valid_q);
    end
  end

  // The slots that another unit has booked: G, X, M1, M2. One cycle after M2 the result comes
  // out, once. One of which the head was not sure only if it said in M2 that it has it.
  typedef struct packed {
    logic valid, bets;
    rob_t rob;
    logic fp;
    tag_t tag;
  } slot_t;
  slot_t [3:0] booked_q;
  slot_t       out_q;
  logic        won_slot_q;
  always_ff @(posedge clk_i)
    if (!rst_ni || flush_i.valid) {booked_q, out_q, won_slot_q} <= '0;
    else begin
      booked_q <= {booked_q[2:0], book_i[0].valid
          ? slot_t'{valid: 1'b1, bets: 1'b0, rob: book_i[0].rob, fp: book_i[0].dst.fp, tag: book_i[0].dst.tag}
          : slot_t'{valid: book_i[1].valid, bets: book_bet_i, rob: book_i[1].rob, fp: book_i[1].dst.fp, tag: book_i[1].dst.tag}};
      out_q      <= booked_q[3];
      won_slot_q <= !booked_q[3].bets || book_ok_i;
    end
  always_comb if (started && rst_ni) begin
    if (out_q.valid) begin
      a_slot_lost: assert (won_slot_q || (!report.valid && !write.valid));
      a_slot_won:  assert (!won_slot_q || (report.valid && report.done && (report.at == ROB_W'(out_q.rob)) &&
                                           (write.valid == (out_q.fp || (out_q.tag != '0))) &&
                                           (!write.valid || ({write.fp, write.tag} == {out_q.fp, out_q.tag}))));
    end
    if (booked_q[1].valid) a_slot_bet: assert (!wake.bet_won == booked_q[1].bets);
    c_slot_lost: cover (out_q.valid && !won_slot_q);
  end

  // ---- How the queue keeps it, for the induction ----
  logic [3:0] in_pipe;
  always_comb begin
    in_pipe[0] = (booked_q[0].valid == (dut.book_valid_q && dut.book_q.booked)) && (!booked_q[0].valid ||
        ((booked_q[0].bets == dut.book_q.bets) && (booked_q[0].rob == dut.book_q.rob) &&
         ({booked_q[0].fp, booked_q[0].tag} == {dut.book_q.fp, dut.book_q.tag})));
    in_pipe[1] = (booked_q[1].valid == (dut.x_valid_q && dut.x_q.booked)) && (!booked_q[1].valid ||
        ((booked_q[1].bets == dut.x_q.bets) && (booked_q[1].rob == dut.x_q.rob) &&
         ({booked_q[1].fp, booked_q[1].tag} == {dut.x_q.fp, dut.x_q.tag}) &&
         (dut.x_q.writes == (dut.x_q.fp || (dut.x_q.tag != '0)))));
    in_pipe[2] = (booked_q[2].valid == (dut.m1_valid_q && dut.m1_q.booked)) && (!booked_q[2].valid ||
        ((booked_q[2].bets == dut.m1_q.bets) && (booked_q[2].rob == dut.m1_q.rob) &&
         ({booked_q[2].fp, booked_q[2].tag} == {dut.m1_q.fp, dut.m1_q.tag}) &&
         (dut.m1_q.writes == (dut.m1_q.fp || (dut.m1_q.tag != '0)))));
    in_pipe[3] = (booked_q[3].valid == (dut.m2_valid_q && dut.m2_q.booked)) && (!booked_q[3].valid ||
        ((booked_q[3].bets == dut.m2_q.bets) && (booked_q[3].rob == dut.m2_q.rob) &&
         ({booked_q[3].fp, booked_q[3].tag} == {dut.m2_q.fp, dut.m2_q.tag}) && !dut.redo_q &&
         (dut.m2_q.writes == (dut.m2_q.fp || (dut.m2_q.tag != '0)))));
  end
  logic order, stores, items, slots, ring, room, pages, clock, asks, asker_here, lefts, kept_here;
  logic [1:0] entry, data_entry;
  function automatic logic is_at(input logic [MEMQ_W-1:0] p, input int i);
    return $clog2(PLACES)'(p) == $clog2(PLACES)'(i);
  endfunction
  localparam int RW = $clog2(STORES);
  typedef struct packed {                  // item_t and data_t of the queue
    logic        is_store;
    store_t      store;
    rob_t        rob;
    reg_t        base;
    logic [11:0] offset;
    logic [2:0]  funct3;
    logic        fp;
    tag_t        tag;
  } item_t;
  typedef struct packed {
    store_t store;
    reg_t   src;
  } data_t;
  // The register of a bet: in M1 one cycle after it, then in M2.
  function automatic logic is_next(input operand_t op);
    return dut.m1_valid_q && dut.m1_q.writes && ({dut.m1_q.fp, dut.m1_q.tag} == {op.fp, op.tag});
  endfunction
  function automatic logic is_last(input operand_t op);
    return dut.m2_valid_q && dut.m2_q.writes && ({dut.m2_q.fp, dut.m2_q.tag} == {op.fp, op.tag});
  endfunction
  typedef struct packed {                  // need_t of the queue
    logic [1:0][ALUQ-1:0] alu, view;
    logic                 load, hold, m2, fp;
    tag_t                 tag;
  } need_t;
  function automatic logic data_kept(input need_t n, input operand_t op);
    return n == need_t'{alu: op.place, view: op.view, load: op.load, hold: op.load && !op.bet,
                  m2: m2_name_q == {op.fp, op.tag}, fp: op.fp, tag: op.tag};
  endfunction
  item_t [PLACES-1:0] item;
  data_t [STORES-1:0] data;                // in the order in which they are sent
  always_comb begin
    for (int i = 0; i < PLACES; i++)
      item[i] = dut.u_queue.lane_q[i] ? dut.u_queue.g_item[1].ram_q[i] : dut.u_queue.g_item[0].ram_q[i];
    for (int k = 0; k < STORES; k++) begin
      logic [RW-1:0] p;
      p = dut.u_queue.take_q + RW'(k);
      data[k] = dut.u_queue.data_lane_q[p] ? dut.u_queue.g_data[1].ram_q[p] : dut.u_queue.g_data[0].ram_q[p];
    end
  end
  always_comb begin
    order = 1'b1;
    stores = 1'b1;
    items = 1'b1;
    slots = !dut.book_valid_q || (dut.book_q.booked && !dut.u_queue.go_q);
    for (int i = 0; i < PLACES; i++) begin
      logic [4:0] here;
      logic on_g, on_x, on_m1, on_m2;
      for (int j = 0; j < PLACES; j++)
        for (int k = 0; k < PLACES; k++)
          if ((i != j) && (j != k) && (i != k) && dut.u_queue.valid_q[i] && dut.u_queue.valid_q[j] &&
              dut.u_queue.valid_q[k] && came_first(i, j) && came_first(j, k)) order &= came_first(i, k);
      on_g = dut.u_queue.go_q && (dut.u_queue.go_at_q == $clog2(PLACES)'(i));
      on_x = dut.x_valid_q && !dut.x_q.booked && is_at(dut.x_q.at, i);
      on_m1 = dut.m1_valid_q && !dut.m1_q.booked && is_at(dut.m1_q.at, i);
      on_m2 = dut.m2_valid_q && !dut.m2_q.booked && is_at(dut.m2_q.at, i);
      here = {on_g, on_x, on_m1, on_m2, dut.u_queue.late_q.valid && (dut.u_queue.late_q.at == $clog2(PLACES)'(i))};
      slots &= $onehot0(here);
      if (here != '0) slots &= dut.u_queue.valid_q[i];
      if (dut.u_queue.won_q[i]) slots &= on_x;
      if (dut.u_queue.valid_q[i]) begin
        slots &= dut.u_queue.away_q[i] == (here != '0);
        if (here != '0) slots &= !dut.u_queue.rest_q[i] &&
                                 (dut.u_queue.tried_q[i] || (on_g ? go.bet : on_x && dut.u_queue.won_q[i]));
        if (on_x) slots &= (dut.x_q.rob == dut.u_queue.rob_q[i]) && (dut.x_q.is_store == dut.u_queue.store_q[i]);
        if (on_m1) slots &= (dut.m1_q.rob == dut.u_queue.rob_q[i]) && (dut.m1_q.is_store == dut.u_queue.store_q[i]);
        if (on_m2) slots &= (dut.m2_q.rob == dut.u_queue.rob_q[i]) && (dut.m2_q.is_store == dut.u_queue.store_q[i]);
        if (on_x)  slots &= dut.x_q.known == dut.u_queue.known_q[i];
        if (on_m1) slots &= dut.m1_q.known == dut.u_queue.known_q[i];
        if (on_m2) slots &= (dut.m2_q.known == dut.u_queue.known_q[i]) && (!dut.m2_q.known || (dut.allowed_q && !dut.redo_q));
        for (int j = 0; j < PLACES; j++)
          stores &= dut.u_queue.stores_q[i][j] ==
                    ((i != j) && !dut.u_queue.store_q[i] && dut.u_queue.valid_q[j] && dut.u_queue.store_q[j] &&
                     !dut.u_queue.tried_q[j] && came_first(j, i));
        items &= (item[i].rob == dut.u_queue.rob_q[i]) && (item[i].is_store == dut.u_queue.store_q[i]);
      end
    end
  end
  store_t take_n, left_n;                  // as of now: the next one to pick, and how many there are
  assign take_n = take_n_q + store_t'(data_go.valid);
  assign left_n = put_n_q - take_n;
  always_comb begin
    ring = (int'(waiting) <= STORES) && (!data_go.valid || (waiting != '0)) &&
           (dut.u_queue.put_q == dut.u_queue.take_q + RW'(left_n)) &&
           (!data_go.valid || (dut.u_queue.data_at_q == dut.u_queue.take_q - RW'(1)));
    for (int k = 0; k < STORES; k++) begin
      ring &= dut.u_queue.data_valid_q[RW'(dut.u_queue.take_q + RW'(k))] == (k < int'(left_n));
      if (k < int'(left_n)) ring &= data[k].store == take_n + store_t'(k);
    end
    for (int w = 0; w < 2; w++) begin
      // Its place, and all that is kept there.
      entry[w] = in_q[w] ? $onehot(at[w]) : ((at[w] == '0) && !away[w]);
      for (int i = 0; i < PLACES; i++)
        if (at[w][i]) begin
          entry[w] &= (dut.u_queue.store_q[i] == what_q[w].is_store) && (dut.u_queue.tried_q[i] == tried[w]) &&
                      (dut.u_queue.won_q[i] == won_q[w]) && (dut.u_queue.held_q[i] == held_q[w]) &&
                      (dut.u_queue.away_q[i] == away[w]) && (dut.u_queue.known_q[i] == known_q[w]) &&
                      (!known_q[w] || (dut.u_queue.page_ram_q[i] == page_q[w])) &&
                      (goes[w] == (dut.u_queue.go_q && (dut.u_queue.go_at_q == $clog2(PLACES)'(i)))) &&
                      (x_q[w] == (dut.x_valid_q && !dut.x_q.booked && is_at(dut.x_q.at, i))) &&
                      (m1_q[w] == (dut.m1_valid_q && !dut.m1_q.booked && is_at(dut.m1_q.at, i))) &&
                      (m2_q[w] == (dut.m2_valid_q && !dut.m2_q.booked && is_at(dut.m2_q.at, i))) &&
                      (late_q[w] == (dut.u_queue.late_q.valid &&
                                     (dut.u_queue.late_q.at == $clog2(PLACES)'(i))));
          entry[w] &= (dut.u_queue.need_q[i].alu == op_q[w][0].place) &&
                      (dut.u_queue.need_q[i].view == op_q[w][0].view) &&
                      (dut.u_queue.need_q[i].m2 == (m2_name_q == {op_q[w][0].fp, op_q[w][0].tag})) &&
                      (dut.u_queue.need_q[i].load == op_q[w][0].load) &&
                      (dut.u_queue.need_q[i].hold == (op_q[w][0].load && !op_q[w][0].bet)) &&
                      !dut.u_queue.need_q[i].fp && (dut.u_queue.need_q[i].tag == op_q[w][0].tag) && !op_q[w][0].fp;
          entry[w] &= (item[i].is_store == what_q[w].is_store) &&
                      (!what_q[w].is_store || (item[i].store == what_q[w].store)) &&
                      (item[i].base.tag == op_q[w][0].tag) && !item[i].base.fp &&
                      (!op_q[w][0].used || (item[i].base.bank == op_q[w][0].bank)) &&
                      (item[i].offset == what_q[w].offset) && (item[i].funct3 == what_q[w].funct3) &&
                      (item[i].fp == (what_q[w].writes && what_q[w].fp)) &&
                      (item[i].tag == (what_q[w].writes ? what_q[w].tag : '0));
          entry[w] &= (op_q[w][0].view & ~op_q[w][0].place) == '0;
          // Who has bet is in M2 two cycles later, when whoever started on it is in G.
          if (op_q[w][0].bet) entry[w] &= is_next(op_q[w][0]);
          if (goes[w] && op_q[w][0].load) entry[w] &= is_last(op_q[w][0]);
          if (tried[w]) entry[w] &= !op_q[w][0].load && (op_q[w][0].place == '0);
          if (tried_q[w] && goes[w]) entry[w] &= !open_q[w][0];
          if (won_q[w]) entry[w] &= !open[w][0];
          // The timer has not come by since it began to rest.
          if (!away[w] && tried[w] && dut.u_queue.rest_q[i])
            entry[w] &= (again_q[w] >= 5'd2) && (again_q[w] <= 5'(dut.u_queue.timer_q) + 5'd1) && !woken_q[w];
          if (!away[w] && tried[w]) entry[w] &= (dut.u_queue.helps_q[0][i] == for_page_q[w]) &&
                                                (dut.u_queue.helps_q[3][i] == for_line_q[w]);
          if (late_q[w]) entry[w] &= (dut.u_queue.late_q.helps[0] == for_page_q[w]) &&
                                     (dut.u_queue.late_q.helps[3] == for_line_q[w]);
          if (dut.u_queue.rest_q[i]) entry[w] &= tried[w];
          if (held_q[w]) entry[w] &= !tried[w] && !away[w];
          // Who does not rest any more has a reason. Before the answer the queue only
          // collects what happens.
          if (tried_q[w] && !away[w])
            entry[w] &= (dut.u_queue.rest_q[i] || reason_q[w] || (for_line_q[w] && word_q[w])) &&
                        (dut.u_queue.certain_q[i] == try_certain_q[w]);
          if (late_q[w]) entry[w] &= dut.u_queue.late_q.certain == try_certain_q[w];
          for (int k = 0; k < 5; k++)
            if ((k == 0) ? goes[w] : (k == 1) ? x_q[w] : (k == 2) ? m1_q[w] : (k == 3) ? m2_q[w] : late_q[w])
              entry[w] &= ((dut.u_queue.seen_q[k][2:0] == '0) || ((k == 0) ? news_q : reason_q[w])) &&
                          (!dut.u_queue.seen_q[k][3] || ((k == 0) ? word_last_q : word_q[w]));
          if (late_q[w]) entry[w] &= again_q[w] == 5'd1;
          for (int j = 0; j < PLACES; j++)
            if ((w == 0) && at[1][j]) entry[w] &= came_first(i, j) == first_q;
        end
      if (x_q[w])  entry[w] &= (dut.x_q.known == known_q[w]) && (!known_q[w] || (dut.x_q.page == page_q[w]));
      if (m1_q[w]) entry[w] &= (dut.m1_q.known == known_q[w]) && (!known_q[w] || (dut.m1_q.page == page_q[w]));
      if (m2_q[w]) entry[w] &= (dut.m2_q.known == known_q[w]) && (!known_q[w] || (dut.m2_q.page == page_q[w])) &&
                               (!known_q[w] || (dut.allowed_q && !dut.redo_q)) && !(dut.allowed_q && dut.redo_q) &&
                               (dut.m2_certain_q == certain_q[w]);
      // Its address, and what the small TLB says about it if its walk wrote a PTE.
      if (m1_q[w]) entry[w] &= dut.addr_q == address[w];
      if (m2_q[w]) entry[w] &= dut.vpage_q == address[w][12+:VPN_W];
      if (dut.ask_q.valid && (dut.ask_q.rob == number[w])) entry[w] &= dut.ask_q.vpage == address[w][12+:VPN_W];
      if (wrote_for_q[w] && in_q[w])
        entry[w] &= wrote_q && !known_q[w] && certain_q[w] &&
                    ((asked_q.valid && asked_q.walk && (asker_q == number[w]) && !ended_q) || owed_q[w]) &&
                    !in_tlb(52'(address[w][12+:VPN_W]), what_q[w].is_store) &&
                    !(m2_q[w] && dut.allowed_q) &&
                    (!what_q[w].is_store || (what_q[w].store == store_left_q)) &&
                    (!asked_q.valid || (asker_q != number[w]) || dut.sure_q);
      if (owed_q[w]) entry[w] &= (place_q[w] == address[w][12]) &&
                                 (!asked_q.valid || (asker_q == number[w]) || (asked_q.vpage[0] != place_q[w]));
      if (what_q[w].is_store)
        entry[w] &= (!x_q[w] || (dut.x_q.store == what_q[w].store)) && (!m1_q[w] || (dut.m1_q.store == what_q[w].store)) &&
                    (!m2_q[w] || (dut.m2_q.store == what_q[w].store));
      // Its question, and the place that is kept for it.
      if (dut.ask_q.valid && (dut.ask_q.rob == number[w]))
        entry[w] &= in_q[w] && tried[w] && !known_q[w] && (dut.ask_q.is_store == what_q[w].is_store) &&
                    (!what_q[w].is_store || ((dut.ask_q.store == what_q[w].store) &&
                                             (dut.ask_q.first == (what_q[w].store == store_left_q)))) &&
                    (dut.ask_q.certain == certain_q[w]) && (dut.ask_q.behind == behind_q);
      if (asked_q.valid && !ended_q && (asker_q == number[w]) && in_q[w] && !known_q[w])
        entry[w] &= dut.ask_q.valid && (dut.ask_q.rob == number[w]) && (dut.extend(dut.ask_q.vpage) == asked_q.vpage) &&
                    (dut.ask_q.is_store == asked_q.is_store) &&
                    (!asked_q.walk || (certain_q[w] && (!what_q[w].is_store ||
                                                       ((what_q[w].store == store_left_q) && !behind_q))));
      if (owed_q[w]) entry[w] &= dut.keep_q.valid && (dut.keep_q.rob == number[w]) && (dut.keep_q.place == place_q[w]) &&
                                 in_q[w] && !known_q[w] && certain_q[w];
      // The same for the data of a store.
      data_entry[w] = 1'b1;
      if (data_q[w]) begin
        if (sends[w]) data_entry[w] &= data_kept(dut.u_queue.data_need_q[dut.u_queue.data_at_q], op_q[w][1]);
        data_entry[w] &= what_q[w].is_store && (store_t'(what_q[w].store - take_n_q) < waiting) &&
                         !(data_q[1-w] && (what_q[0].store == what_q[1].store));
        for (int k = 0; k < STORES; k++) begin
          logic [RW-1:0] p;
          p = dut.u_queue.take_q + RW'(k);
          if ((k < int'(left_n)) && (what_q[w].store == take_n + store_t'(k)))
            data_entry[w] &= data_kept(dut.u_queue.data_need_q[p], op_q[w][1]) &&
                             (data[k].src.fp == op_q[w][1].fp) && (data[k].src.tag == op_q[w][1].tag) &&
                             (!op_q[w][1].used || (data[k].src.bank == op_q[w][1].bank));
        end
      end
    end
    pages = 1'b1;
    for (int p = 0; p < PAGES; p++)
      if (dut.tlb_valid_q[p]) pages &= !(tlb[p].store_ok && tlb[p].store_no);
    room = used_q == CW'($countones(dut.u_queue.valid_q));
    clock = (dut.u_queue.timer_q == clock_q) && (dut.again_q == again_last_q) && (!dut.data_won_q || sent_q) &&
            !(dut.m2_q.booked && dut.allowed_q) && (dut.wrote_q == wrote_q) &&
            (!asked_q.valid || !asked_q.walk || dut.sure_q) && (!ended_q || asked_q.valid);
    // Whoever asks is in the queue, and so is the one for whom a place is kept.
    asks = (dut.page_event_q == page_news_q) && (dut.soon_q == asked_new_q);
    // No load in the queue is older than the one the head hears of. Once a store asks and none is
    // older than the store, none comes any more: its walk goes on until its end.
    // Its number is one cycle old, so the window of the reorder buffer is that of the last cycle.
    lefts = (!left.load || (rob_t'(left.load_rob - oldest_last_q) < ROB_SIZE)) &&
            (!store_goes || !(left.load && rob_before(left.load_rob, dut.ask_q.rob)));
    for (int i = 0; i < PLACES; i++) if (dut.u_queue.valid_q[i]) begin
      lefts &= rob_t'(dut.u_queue.rob_q[i] - oldest_last_q) < ROB_SIZE;
      if (!dut.u_queue.store_q[i])
        lefts &= left.load && !rob_before(dut.u_queue.rob_q[i], left.load_rob) &&
                 (!store_goes || !rob_before(dut.u_queue.rob_q[i], dut.ask_q.rob));
    end
    // The same for one whose walk has written a PTE, until it has its page.
    for (int w = 0; w < 2; w++) if (wrote_for_q[w] && in_q[w] && what_q[w].is_store) begin
      lefts &= !(left.load && rob_before(left.load_rob, number[w])) &&
               !(dut.ask_q.valid && (dut.ask_q.rob == number[w]) && dut.ask_q.behind);
      for (int i = 0; i < PLACES; i++)
        if (dut.u_queue.valid_q[i] && !dut.u_queue.store_q[i])
          lefts &= !rob_before(dut.u_queue.rob_q[i], number[w]);
    end
    asker_here = !dut.ask_q.valid;
    kept_here = !dut.keep_q.valid;
    for (int i = 0; i < PLACES; i++)
      if (dut.u_queue.valid_q[i] && !dut.u_queue.known_q[i]) begin
        asker_here |= dut.ask_q.rob == dut.u_queue.rob_q[i];
        kept_here |= dut.keep_q.rob == dut.u_queue.rob_q[i];
      end
    asks &= asker_here && kept_here;
    if (dut.keep_q.valid && dut.ask_q.valid)
      asks &= (dut.ask_q.rob == dut.keep_q.rob) || (dut.ask_q.vpage[0] != dut.keep_q.place);
    // Before one that was certain all have their pages.
    for (int i = 0; i < PLACES; i++)
      for (int j = 0; j < PLACES; j++)
        if ((i != j) && dut.u_queue.valid_q[i] && dut.u_queue.valid_q[j]) begin
          asks &= dut.u_queue.rob_q[i] != dut.u_queue.rob_q[j];
          if (!dut.u_queue.known_q[i] && came_first(i, j))
            asks &= !(dut.ask_q.valid && dut.ask_q.certain && (dut.ask_q.rob == dut.u_queue.rob_q[j])) &&
                    !(dut.keep_q.valid && (dut.keep_q.rob == dut.u_queue.rob_q[j])) &&
                    !(dut.m2_valid_q && !dut.m2_q.booked && is_at(dut.m2_q.at, j) && dut.m2_certain_q);
        end
  end
  always_comb if (started && rst_ni) begin
    h_sure:   assert (!wake.sure || ({wake.sure_fp, wake.sure_tag} == m2_name_q));
    h_order:  assert (order);
    h_stores: assert (stores);
    h_items:  assert (items);
    h_slots:  assert (slots);
    h_booked: assert (&in_pipe);
    h_room:   assert (room);
    h_pages:  assert (pages);
    h_clock:  assert (clock);
    h_asks:   assert (asks);
    h_ring:   assert (ring);
    h_entry:  assert (&entry);
    h_lefts:  assert (lefts);
    h_data:   assert (&data_entry);
    c_later:  cover (m2_q[0] && (leave.answer == M_DATA) && known_q[0] && !what_q[0].is_store);
    c_redo:   cover (m2_q[0] && (leave.answer == M_REDO) && in_q[1]);
    c_full:   cover ((used_q == CW'(PLACES)) && in_q[0] && in_q[1] && !first_q);
    c_store:  cover (goes[1] && !what_q[1].is_store && !in_q[0] && known_q[0]);
    c_bet:    cover (goes[0] && op_q[0][0].load && !flushed_q);
    c_lost:   cover (goes[0] && !came_i && !lost_q && in_q[1]);
    c_won:    cover (m2_q[0] && what_q[0].is_store && goes[1] && !what_q[1].is_store && !first_q);
    c_data:   cover (sends[0] && !data_came_i && data_q[1]);
    c_ask:    cover (page_ask.valid && page_ask.walk && asked_q.valid && page_end_i.done);
    c_take:   cover (dut.asks && dut.busy && (asker == number[0]) && (dut.ask_q.rob == number[1]) && in_q[1]);
    c_keep:   cover (owed_q[0] && m2_q[1] && dut.misses && dut.kept);
    c_wrote:  cover (m2_q[0] && wrote_for_q[0] && (leave.answer == M_REDO) && !what_q[0].is_store && known_q[1] && in_q[1]);
    c_held:   cover (goes[0] && was_held_q[0] && in_q[1] && held_q[1]);
    c_held_store: cover (goes[0] && was_held_q[0] && what_q[0].is_store);
  end
endmodule
`default_nettype wire
