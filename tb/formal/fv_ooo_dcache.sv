// slop_ooo_dcache, the way of every store of the out-of-order core: a load, the
// head or the walker gets the bytes that the last store before it wrote, also while
// a line comes and an old one goes, and if stores write a line before it is there; FENCE.I leaves memory up to date; no store comes
// between the two halves of a walk that writes; an access to a device reaches the bus
// exactly once, and behind the write-back of every line that has left the cache; a walk
// that may be for a wrong guess never reaches one; and only a line that somebody is allowed
// to ask for is fetched. The events for the counters say what happened.
//
// One byte of the address space, any one, is watched, as in fv_dcache: watch_word is
// chosen freely during the first reset, LANE is its place in the 8 bytes. arch_q is
// what the program must see there, mem_q what memory holds, below_q what it has to hold while a
// store waits in fill_q for the line to come. Every load is compared with
// arch_q in the cycle in which it was in X: later stores are still in the store queue.
// An AMO of the head reads and then writes: no store of the queue comes between.
//
// The cache is small (2 sets, 2 ways of 2 words, 2 bits pick the way), and the
// addresses are 9 bits: 0x100 and up is cacheable, below are devices and page tables.
//
// Assumptions, all on inputs and built in by gating them:
//   - the memory bus answers as its protocol says (fv_mbus) and memory returns what
//     was written to it
//   - loads are aligned, and those with a page and the stores of the queue are cacheable
//   - a store of the queue stays until it is taken, and next_i names the next one. While one
//     waits, next_i is anything
//   - the head asks when the queue is empty, or has only stores of other words (early_q), and
//     wants the same until the answer. Its request goes away while the MMU has no
//     translation: in the cycle after an answer to the walker (pause_i), whatever the cache
//     does, and for any time while the cache does not work on it (gone_i). It also goes
//     away one cycle after it has come for a device while the queue still has stores.
//     Between the two halves of an AMO it stays
//   - it says a cycle ahead that it asks for a word (pre_i), and two cycles ahead where it
//     may go (then_i): any word, in any cycle. But if a store is taken in the cycle in which
//     it says another word, it does not ask for the word of that store in the next one, nor
//     for one with the same place in the RAMs
//   - the walker keeps its request, too, until the answer, until it drops it or until it
//     hears that it has to come again (walk_later_o). It writes only what it has just read,
//     with walk_lock_i. The PMP says the same as long as the request stays. A walk that
//     may be for a wrong guess may become certain at any time, but not the other way round
//   - cache_en_i does not change (a strap)
`default_nettype none
module fv_ooo_dcache import slop_ooo_pkg::*, slop_cache_pkg::*; #(
    parameter int unsigned LANE = 0
) (
    input wire        clk_i,
    input wire        rst_ni,
    input wire        load_i,
    input wire [8:0]  load_addr_i,
    input wire [2:0]  load_funct3_i,
    input wire        load_ones_i,
    input wire        page_ok_i,
    input wire        page_fetch_i,
    input wire        page_other_i,
    input wire [63:0] page_data_i,
    input wire        put_i,
    input wire [8:3]  put_word_i,
    input wire [11:3] behind_i,            // next_i while a store waits
    input wire [7:0]  put_bytes_i,
    input wire [63:0] put_data_i,
    input wire        head_i,
    input wire [8:0]  head_addr_i,
    input wire [1:0]  head_op_i,
    input wire [7:0]  head_bytes_i,
    input wire [63:0] head_data_i,
    input wire        walk_i,
    input wire [8:3]  walk_word_i,
    input wire        walk_allow_i,
    input wire        walk_ok_i,
    input wire        walk_write_i,        // it writes what it has read
    input wire [63:0] walk_data_i,
    input wire        walk_drop_i,
    input wire        walk_guess_i,        // the next one may be for a wrong guess,
    input wire        walk_sure_i,         // and this one is not any more
    input wire        pause_i,
    input wire        gone_i,
    input wire        early_i,             // the queue has older stores of other words
    input wire        amo_i,               // a load of the head is the first half of an AMO
    input wire [63:0] amo_data_i,          // and this the second one
    input wire        pre_i,
    input wire [8:3]  pre_word_i,
    input wire        then_i,
    input wire [8:3]  then_word_i,
    input wire        bus_ready_i,
    input wire        bus_go_i,
    input wire [63:0] bus_any_i,           // what memory returns elsewhere
    input wire [8:3]  watch_word_i,
    input wire        cache_en_i
);
  logic       started = 1'b0;              // the first reset is over
  logic [8:3] watch;
  logic       cache_en;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!started) begin
      watch <= watch_word_i;
      cache_en <= cache_en_i;
    end
  end

  // ---- What comes in ----
  typedef struct packed {
    logic       valid;
    logic [8:0] addr;
    logic [2:0] funct3;
    logic [7:0] sees;                      // the watched byte, when it was in X
  } load_t;
  load_t x, m1_q, m2_q;
  logic  put_ready, head_rsp, walk_grant, walk_allowed, walk_later;
  store_put_t  put_q, put_n;
  cache_ask_t  ask;
  cache_page_t page;
  cache_tell_t tell;
  logic [7:0]  arch_q, mem_q, below_q, below;
  function automatic logic [7:0] bytes_of(input load_t l);
    unique case (l.funct3[1:0])
      2'd0: return 8'h01 << l.addr[2:0];
      2'd1: return 8'h03 << l.addr[2:0];
      2'd2: return 8'h0F << l.addr[2:0];
      2'd3: return 8'hFF;
    endcase
  endfunction
  function automatic logic aligned(input load_t l);
    return (l.funct3[1:0] == 2'd0) || (!l.addr[0] && ((l.funct3[1:0] == 2'd1) ||
           (!l.addr[1] && ((l.funct3[1:0] == 2'd2) || !l.addr[2]))));
  endfunction
  always_comb begin
    x = '{valid: load_i, addr: load_addr_i, funct3: load_funct3_i, sees: arch_q};
    unique case (load_funct3_i[1:0])
      2'd0: ;
      2'd1: x.addr[0] = 1'b0;
      2'd2: x.addr[1:0] = '0;
      2'd3: x.addr[2:0] = '0;
    endcase
    ask = '{bank: 2'b00, valid: x.valid, offset: {3'd0, x.addr}, funct3: x.funct3,
            ones: load_ones_i && (x.funct3 == 3'b010)};
    page.ok = m2_q.valid && page_ok_i && cache_en && m2_q.addr[8];
    page.other = page_other_i;
    page.fetch = page.ok && !page.other && page_fetch_i;
    page.page = '0;
    page.data = page_data_i;
  end

  // The head, and the walker with the last walk that it has dropped
  typedef struct packed {
    logic        on;
    logic [8:0]  addr;
    logic [1:0]  op;
    logic [7:0]  bytes;
    logic [63:0] data;
    logic        allow;
    logic        done;                     // it has written, or a device has it
    logic        amo;                      // the first half of an AMO
    logic        second;                   // the second one
    logic        guess;                    // a walk that may be for a wrong guess
  } access_t;
  access_t head_q, walk_q, gone_q, now;    // now: whose turn it is
  logic    walk_ends, does, busy, walks;   // does: a store, or an access to a device, happens
  logic    paused_q, head_req;
  logic    early_q, tried_q;               // it has asked for a device
  assign head_req = head_q.on && !((paused_q || (gone_i && !(busy && !walks))) && (head_q.op != DOP_CLEAN) &&
                                   !head_q.second) && !(early_q && tried_q);
  always_ff @(posedge clk_i) begin
    paused_q <= rst_ni && walk_grant && pause_i;
    tried_q <= rst_ni && head_q.on && !head_rsp && !(cache_en && head_q.addr[8]) && (head_req || tried_q);
  end
  logic       took_q, said_q;              // a store was taken in the last cycle; the head said a word
  logic [4:3] took_word_q, said_word_q;    // the place in the RAMs
  always_ff @(posedge clk_i) begin
    took_q <= rst_ni && put_q.valid && put_ready;
    said_q <= rst_ni && pre_i;
    took_word_q <= put_q.addr[4:3];
    said_word_q <= pre_word_i[4:3];
  end
  always_comb
    m_said: assume (!(head_req && said_q && took_q && (took_word_q != said_word_q) &&
                      (took_word_q == head_q.addr[4:3])));
  assign busy = dut.side_q != '0;
  assign walks = busy && dut.walker_q;     // the turn of the walker
  assign walk_ends = walk_drop_i || walk_grant || walk_later;
  always_comb begin
    put_n = put_q;
    if (!put_q.valid || put_ready)
      put_n = '{valid: put_i && (!head_q.on || (early_q && (put_word_i != head_q.addr[8:3]))) && cache_en &&
                       put_word_i[8], addr: {47'd0, put_word_i},
                bytes: put_bytes_i, data: put_data_i};
  end
  // The head may come while the queue has stores: early_q, until they are all written.
  logic may_come;
  assign may_come = !put_n.valid || (early_i && (head_op_i inside {DOP_LOAD, DOP_STORE}) &&
                                     (put_n.addr[8:3] != head_addr_i[8:3]));
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      m1_q.valid <= 1'b0;
      m2_q.valid <= 1'b0;
      put_q <= '0;
      head_q <= '0;
      walk_q <= '0;
      gone_q <= '0;
      early_q <= 1'b0;
    end else begin
      if (head_q.on) early_q <= early_q && (put_n.valid || early_i) && (!head_rsp || head_q.amo);
      m1_q <= x;
      m2_q <= m1_q;
      put_q <= put_n;
      if (head_q.on) begin
        head_q.on <= !head_rsp;
        if (does && !walks) head_q.done <= 1'b1;
        if (head_rsp && head_q.amo)
          head_q <= '{on: 1'b1, addr: head_q.addr, op: DOP_STORE, bytes: head_q.bytes, data: amo_data_i,
                      allow: 1'b1, done: 1'b0, amo: 1'b0, second: 1'b1, guess: 1'b0};
      end else if (head_i && may_come) begin
        head_q <= '{on: 1'b1, addr: head_addr_i, op: (head_op_i == 2'd3) ? DOP_CLEAN : head_op_i,
                    bytes: head_bytes_i, data: head_data_i, allow: 1'b1, done: 1'b0,
                    amo: amo_i && (head_op_i == DOP_LOAD), second: 1'b0, guess: 1'b0};
        early_q <= early_i && (head_op_i inside {DOP_LOAD, DOP_STORE});
      end
      if (does && walks) begin
        walk_q.done <= !dut.dropped_q;
        if (dut.dropped_q) gone_q.done <= 1'b1;
      end
      if (walk_drop_i && !(busy && dut.dropped_q)) begin
        gone_q <= walk_q;
        gone_q.done <= walk_q.done || (does && walks);
      end
      if (walk_sure_i) walk_q.guess <= 1'b0;
      if (!walk_q.on || walk_ends) begin
        walk_q <= '{on: walk_i, addr: {walk_word_i, 3'd0}, op: DOP_LOAD, bytes: 8'hFF, data: walk_data_i,
                    allow: walk_allow_i, done: 1'b0, amo: 1'b0, second: 1'b0, guess: walk_guess_i};
        if (walk_q.on && !walk_drop_i && !walk_later && walk_q.allow && (walk_q.op == DOP_LOAD) && walk_write_i)
          walk_q <= '{on: 1'b1, addr: walk_q.addr, op: DOP_STORE, bytes: 8'hFF, data: walk_data_i,
                      allow: walk_allow_i, done: 1'b0, amo: 1'b0, second: 1'b0,
                      guess: walk_q.guess && !walk_sure_i};
      end
    end

  logic        bus_valid, bus_ready, bus_write, bus_last, bus_rsp, bus_rsp_last, bus_rsp_read;
  logic [63:0] bus_addr, bus_wdata, bus_rdata, walk_rdata, side_data, store_addr, store_data;
  logic [7:0]  bus_len, bus_be, store_bytes;
  logic [8:0]  bus_rsp_addr;
  logic        store, load, miss;
  slop_ooo_dcache #(
      .SETS(2), .WAYS(2), .PART(2), .C0_BASE(64'h100), .C0_SIZE(64'h100)
  ) dut (
      .clk_i, .rst_ni, .cache_en_i(cache_en), .ask_i(ask), .keys_i('0), .page_i(page), .tell_o(tell),
      .put_i(put_q), .next_i((put_q.valid && !put_ready) ? behind_i : {3'd0, put_n.addr[8:3]}), .put_ready_o(put_ready),
      .head_req_i(head_req), .head_early_i(head_q.on && early_q), .head_addr_i({55'd0, head_q.addr}), .head_op_i(head_q.op),
      .head_bytes_i(head_q.bytes), .head_data_i(head_q.data), .head_rsp_o(head_rsp),
      .head_pre_i(pre_i), .head_pre_addr_i({3'd0, pre_word_i}),
      .head_then_i(then_i), .head_then_addr_i({3'd0, then_word_i}),
      .walk_req_i(walk_q.on), .walk_ok_i, .walk_allow_i(walk_q.allow),
      .walk_lock_i(walk_q.on && (walk_q.op == DOP_STORE)), .walk_drop_i, .walk_addr_i({55'd0, walk_q.addr}),
      .walk_we_i(walk_q.op == DOP_STORE), .walk_data_i(walk_q.data), .walk_guess_i(walk_q.guess),
      .walk_grant_o(walk_grant), .walk_allowed_o(walk_allowed), .walk_later_o(walk_later), .walk_rdata_o(walk_rdata),
      .side_data_o(side_data), .load_o(load), .store_o(store), .store_addr_o(store_addr),
      .store_bytes_o(store_bytes), .store_data_o(store_data), .miss_o(miss),
      .bus_req_valid_o(bus_valid), .bus_req_ready_i(bus_ready), .bus_req_addr_o(bus_addr),
      .bus_req_write_o(bus_write), .bus_req_len_o(bus_len), .bus_req_wdata_o(bus_wdata),
      .bus_req_be_o(bus_be), .bus_req_last_o(bus_last), .bus_rsp_valid_i(bus_rsp),
      .bus_rsp_rdata_i(bus_rdata), .bus_rsp_last_i(bus_rsp_last));

  fv_mbus #(.AW(9)) bus (
      .clk_i, .rst_ni, .check_i(started), .ready_i(bus_ready_i), .go_i(bus_go_i),
      .req_valid_i(bus_valid), .req_write_i(bus_write), .req_addr_i(bus_addr),
      .req_len_i(bus_len), .req_wdata_i(bus_wdata), .req_be_i(bus_be), .req_last_i(bus_last),
      .req_ready_o(bus_ready), .rsp_valid_o(bus_rsp), .rsp_last_o(bus_rsp_last),
      .rsp_read_o(bus_rsp_read), .rsp_addr_o(bus_rsp_addr));

  // ---- What the byte should hold ----
  logic bus_beat, one, stores, asked_q;
  logic kept;                              // a store has written it, and its line is not there yet
  assign bus_beat = bus_valid && bus_ready;
  assign one = bus_len == '0;              // an access to a device or an uncached table
  assign does = (bus_beat && one) || (store && !put_ready);
  assign stores = store && (store_addr[63:3] == {55'd0, watch}) && store_bytes[LANE];
  always_comb begin
    bus_rdata = bus_any_i;
    if (bus_rsp_addr[8:3] == watch) bus_rdata[LANE*8+:8] = mem_q;
  end
  always_ff @(posedge clk_i) begin
    if (!rst_ni) begin
      arch_q <= mem_q;                     // a reset loses what only the cache had
      asked_q <= 1'b0;
    end else begin
      if (stores) arch_q <= store_data[LANE*8+:8];
      if (!kept) below_q <= arch_q;
      // Somebody who may have it asks for the watched line.
      asked_q <= (page.fetch && (m2_q.addr[8:4] == watch[8:4])) ||
                 (put_q.valid && (put_q.addr[8:4] == watch[8:4])) ||
                 (head_q.on && (head_q.op != DOP_CLEAN) && (head_q.addr[8:4] == watch[8:4])) ||
                 (walk_q.on && walk_q.allow && (walk_q.addr[8:4] == watch[8:4])) ||
                 (asked_q && !(bus_beat && !bus_write && !one && (bus_addr[8:4] == watch[8:4])));
    end
    if (rst_ni && bus_beat && bus_write && (bus_addr[8:3] == watch) && bus_be[LANE])
      mem_q <= bus_wdata[LANE*8+:8];
  end

  // ---- What is counted ----
  // A word that the walker gets from the cache is read in the cycle before its answer.
  logic gets, takes_line, load_q, for_walk_q, miss_q;   // miss_q: a line that is not fetched yet
  assign gets = (page.ok && !page.other && tell.hit) ||
                (head_rsp && (head_q.op == DOP_LOAD) && cache_en && head_q.addr[8]) ||
                (bus_rsp && bus_rsp_read && !(cache_en && bus_rsp_addr[8]));
  assign takes_line = (bus_beat && !bus_write && !one) || dut.enters;
  always_ff @(posedge clk_i) begin
    load_q <= rst_ni && load;
    for_walk_q <= rst_ni && load && !gets;
    miss_q <= rst_ni && (miss || miss_q) && !takes_line;
  end

  // The watched byte among those that a load gets
  logic [2:0] at;
  logic       wants;
  assign at = 3'(LANE) - m2_q.addr[2:0];
  assign wants = m2_q.valid && bytes_of(m2_q)[LANE] && (m2_q.addr[8:3] == watch);
  always_comb begin
    now = !walks ? head_q : dut.dropped_q ? gone_q : walk_q;
  end

  always_comb if (started && rst_ni) begin
    if (wants && page.ok && !page.other && tell.hit)
      a_load: assert (tell.data[8*at+:8] == m2_q.sees);
    if (m2_q.valid && page.other && bytes_of(m2_q)[LANE])
      a_other: assert (tell.data[8*at+:8] == page_data_i[LANE*8+:8]);
    // The separate reply path must agree with the actual access.
    if (!busy) a_quick_reply: assert (head_rsp == (dut.quick && dut.answer_now));
    if (head_rsp) begin
      a_head: assert (head_req);
      if ((head_q.op == DOP_LOAD) && (head_q.addr[8:3] == watch))
        a_head_load: assert (side_data[LANE*8+:8] == arch_q);
      if (head_q.op == DOP_CLEAN) a_clean: assert (mem_q == arch_q);
      else a_head_done: assert (head_q.done || does || ((head_q.op == DOP_LOAD) && cache_en && head_q.addr[8]));
    end
    if (busy && !walks) a_head_stays: assert (head_req || ((dut.side_q == 3'd1) && dut.early_q && !dut.cached_q));  // LOOK
    a_walk_allowed: assert (walk_allowed == (walk_grant && (!walk_ok_i || walk_q.allow)));
    a_walk_reply: assert (dut.walk_reply == ((dut.side_q == 3'd5) && dut.walker_q && !dut.dropped_q)); // DONE
    if (walk_grant && !walk_drop_i) begin
      a_walk: assert (walk_q.on);
      if (walk_q.allow) begin
        a_walk_done: assert (walk_q.done || ((walk_q.op == DOP_LOAD) && cache_en && walk_q.addr[8]));
        if (walk_q.op == DOP_LOAD) begin
          a_walk_tap: assert (walk_rdata == side_data);
          if (walk_q.addr[8:3] == watch)
            a_walk_load: assert (walk_rdata[LANE*8+:8] == arch_q);
        end
      end
    end
    // Only a guess has to come again, and only for a table that is not cached. (It may have
    // become certain in this very cycle.)
    if (walk_later) a_later: assert (walk_q.on && !walk_q.done && !walk_grant && walk_q.allow && !(cache_en && walk_q.addr[8]));
    if (put_ready) begin
      a_put: assert (put_q.valid && store && (store_addr[63:3] == {8'd0, put_q.addr}) &&
                     (store_bytes == put_q.bytes) && (store_data == put_q.data));
      a_between: assert (!(walk_q.on && (walk_q.op == DOP_STORE)));
      a_between_amo: assert (!(head_q.on && head_q.second));
    end else if (store) begin
      a_store: assert (now.on && !now.done && now.allow && (now.op == DOP_STORE) &&
                       (store_addr == {55'd0, now.addr}) && (store_bytes == now.bytes) &&
                       (store_data == now.data));
      if (!walks) a_between_head: assert (!(walk_q.on && (walk_q.op == DOP_STORE)));
    end
    if (bus_valid && one) begin
      a_device_once: assert (now.on && !now.done && now.allow && (now.op != DOP_CLEAN) &&
                             !(cache_en && now.addr[8]));
      a_device_early: assert (walks || (!early_q && !put_q.valid));
      a_device_guess: assert (!walks || !now.guess);
      a_device_same: assert ((bus_addr == {55'd0, now.addr}) && (bus_be == now.bytes) &&
                             (bus_write == (now.op == DOP_STORE)) && (!bus_write || (bus_wdata == now.data)));
    end
    if (bus_valid && !one) begin
      a_line: assert (cache_en && bus_addr[8] && (bus_addr[63:9] == '0) && (bus_be == 8'hFF));
      if (bus_write && (bus_addr[8:3] == watch)) a_write_back: assert (bus_wdata[LANE*8+:8] == below);
      if (!bus_write && (bus_addr[8:4] == watch[8:4])) a_asked: assert (asked_q);
    end
    if (gets) a_count: assert (load);
    else if (load) a_count_walk: assert (walks && now.allow && (now.op == DOP_LOAD) && cache_en && now.addr[8] &&
                                         !for_walk_q);
    if (walk_grant && walk_q.allow && (walk_q.op == DOP_LOAD) && cache_en && walk_q.addr[8])
      a_count_walked: assert (load_q);
    if (bus_beat && bus_write && one) a_count_store: assert (store);
    if (miss) a_count_miss: assert (!miss_q);
    if (takes_line) a_count_line: assert (miss || miss_q);
  end

  // ---- How the cache keeps it, for the induction ----
  // Not promises to the outside: they tie the arrays and the state machines to what
  // was followed above. They are proven like the rest.
  typedef enum logic [2:0] {INIT, IDLE, PICK, ASK, FILL, SWAP, POST, SCAN} line_e;      // as in the cache
  typedef enum logic [2:0] {FREE, LOOK, DATA, DEVICE, ANSWER, DONE, CLEAN} side_e;
  typedef enum logic [1:0] {NONE, READ1, READ2, SEND} old_e;
  line_e line;
  side_e side;
  old_e  old;
  assign line = line_e'(dut.line_q);
  assign side = side_e'(dut.side_q);
  assign old = old_e'(dut.old_state_q);
  logic [50:0]            tag;             // of the watched byte
  logic                   set, word;
  assign {tag, set, word} = {47'd0, watch};
  logic [1:0]             have;            // words of the line that comes that stores have written
  logic                   there;           // a store that was taken in the last cycle is one of them
  assign have = (line inside {ASK, FILL, SWAP}) && !dut.cleans_q ? dut.have_q : 2'b00;
  assign kept = have[word] && ({dut.tag_q, dut.set_q} == {tag, set});
  assign below = kept ? below_q : arch_q;
  assign there = dut.joined_q && (dut.w_at_q == {set, word}) && dut.w_bytes_q[LANE];
  logic [1:0][1:0]        valid, load_valid, head_valid, written;   // [way][set]
  logic [1:0][1:0][50:0]  tags, load_tags, head_tags;
  logic [1:0][3:0][7:0]   ram;             // [RAM][{set, word}], the watched lane
  logic [1:0][7:0]        read1, read2;    // [RAM], one and two cycles after a read
  for (genvar k = 0; k < 2; k++) begin : g_way
    for (genvar i = 0; i < 2; i++) begin : g_set
      assign {valid[k][i], tags[k][i]} = dut.g_tag[k].side_m[i];
      assign {load_valid[k][i], load_tags[k][i]} = dut.g_tag[k].load_m[i];
      assign {head_valid[k][i], head_tags[k][i]} = dut.g_tag[k].head_m[i];
      assign written[k][i] = dut.g_bits[k].written_m[i];
    end
    for (genvar i = 0; i < 4; i++) begin : g_word
      assign ram[k][i] = dut.g_ram[k].u_ram.mem_q[i][LANE*8+:8];
    end
    assign read1[k] = dut.g_ram[k].u_ram.read_q[LANE*8+:8];
    assign read2[k] = dut.ram[k][LANE*8+:8];
  end

  // The old line, from its reading until its last word is sent: the first ones of these
  // cycles it is still in the cache, too.
  logic        leaving, at_old, stays, old_set, old_way;
  logic [50:0] old_tag;
  logic [7:0]  on_its_way;
  assign stays = (line == FILL) || ((line == SWAP) && !dut.cleans_q);
  assign old_set = (old == READ1) ? dut.set_q : dut.old_set_q;
  assign old_way = (old == READ1) ? dut.way_q : dut.old_way_q;
  assign old_tag = (old == READ1) ? dut.look_tags_q[dut.way_q].tag : dut.old_tag_q;
  assign at_old = old_way ^ word;
  assign leaving = ({old_tag, old_set} == {tag, set}) &&
                   ((old inside {READ1, READ2}) || ((old == SEND) && ((line == FILL) || (dut.count_q <= word))));
  assign on_its_way = (old == READ1) ? read1[at_old] : (old == READ2) ? read2[at_old]
                                                     : dut.old_q[at_old][LANE*8+:8];

  logic [1:0]      ready;                  // the reset has been at this set
  logic [1:0]      holds, holds_new, holds_old;   // the way has the watched line; the one that comes; the one that goes
  logic [1:0][1:0] dirty;                  // with the store that is just being written
  logic [1:0][7:0] cell_now, m1_word;
  logic [1:0][1:0] at_way;                 // [way]: the RAM with the watched word of this way, one-hot
  logic            comes, at_store, at_wrote, m1_new;
  assign comes = (line inside {PICK, ASK, FILL}) || ((line == SWAP) && !dut.cleans_q);
  assign at_store = dut.w_q && (dut.w_at_q == {set, word}) && dut.w_bytes_q[LANE];
  assign at_wrote = dut.wrote_q && (dut.wrote_at_q == {set, word}) && dut.wrote_bytes_q[LANE];
  always_comb begin
    for (int i = 0; i < 2; i++) ready[i] = (line != INIT) || (1'(i) < dut.set_q);
    for (int k = 0; k < 2; k++) begin
      holds[k] = ready[set] && valid[k][set] && (tags[k][set] == tag);
      holds_new[k] = ready[dut.set_q] && valid[k][dut.set_q] && (tags[k][dut.set_q] == dut.tag_q);
      holds_old[k] = ready[old_set] && valid[k][old_set] && (tags[k][old_set] == old_tag);
      for (int i = 0; i < 2; i++)
        dirty[k][i] = written[k][i] || (dut.w_q && dut.w_way_q[k] && (dut.w_at_q[1] == 1'(i)));
      at_way[k] = 2'b01 << (1'(k) ^ word);
      cell_now[k] = (at_store && dut.w_way_q[k]) ? dut.w_data_q[LANE*8+:8] : ram[1'(k)^word][{set, word}];
      m1_word[k] = (at_wrote && dut.wrote_ram_q[1'(k)^word]) ? dut.wrote_data_q[LANE*8+:8] : read1[1'(k)^word];
    end
  end

  logic            lines, value, cleaned, m1_right, m2_right, m2_tags, looked, ahead, guessed;
  logic            m2_found, w_right, wrote_right;
  logic [1:0]      same;                   // ways with the bits that pick the way of the new line
  logic [1:0]      m2_picks;
  logic            m2_picks_new;
  logic [7:0]      m2_word, side_word;
  always_comb begin
    lines = 1'b1;
    cleaned = 1'b1;
    m1_right = 1'b1;
    looked = 1'b1;
    ahead = 1'b1;
    guessed = 1'b1;
    m2_tags = 1'b1;
    for (int i = 0; i < 2; i++) begin
      if (ready[i]) lines &= !(valid[0][i] && valid[1][i] && (tags[0][i][1:0] == tags[1][i][1:0]));
      for (int k = 0; k < 2; k++) if (ready[i]) begin
        lines &= (load_valid[k][i] == valid[k][i]) && (load_tags[k][i] == tags[k][i]);
        lines &= (head_valid[k][i] == valid[k][i]) && (head_tags[k][i] == tags[k][i]);
        lines &= !valid[k][i] || (cache_en && (tags[k][i][50:3] == 48'd1));
        lines &= !written[k][i] || valid[k][i];
        if (dut.cleans_q && (1'(i) < dut.set_q)) cleaned &= !written[k][i];
      end
    end
    value = (!leaving || (on_its_way == below)) && ((holds != '0) || leaving || (mem_q == below));
    if (kept) value &= (there ? dut.w_data_q[LANE*8+:8] : dut.fill_q[word ^ dut.way_q][LANE*8+:8]) == arch_q;
    for (int k = 0; k < 2; k++) begin
      same[k] = valid[k][dut.set_q] && (tags[k][dut.set_q][1:0] == dut.tag_q[1:0]);
      if (holds[k]) begin
        value &= (cell_now[k] == arch_q) && (dirty[k][set] || leaving || (mem_q == arch_q));
        m1_right &= m1_word[k] == m1_q.sees;
      end
      m2_tags &= dut.m2_tags_q[k] == {valid[k][m2_q.addr[4]], tags[k][m2_q.addr[4]]};
      looked &= dut.look_tags_q[k] == {valid[k][dut.look.set], tags[k][dut.look.set]};
      guessed &= dut.look_tags_q[k] == {valid[k][dut.guess_at_q[1]], tags[k][dut.guess_at_q[1]]};
      ahead &= dut.look_tags_q[k] == {valid[k][dut.ahead_at_q[1]], tags[k][dut.ahead_at_q[1]]};
    end
    // A store that is just being written, or was in the last cycle: its way.
    w_right = 1'b0;
    wrote_right = 1'b0;
    for (int k = 0; k < 2; k++) begin
      w_right |= (dut.w_way_q == (2'b01 << k)) && valid[k][dut.w_at_q[1]] &&
                 (tags[k][dut.w_at_q[1]][1:0] == dut.w_part_q);
      wrote_right |= (dut.wrote_ram_q == (2'b01 << (1'(k) ^ dut.wrote_at_q[0]))) && valid[k][dut.wrote_at_q[1]] &&
                     (tags[k][dut.wrote_at_q[1]][1:0] == dut.wrote_part_q);
    end
    // What a load in M2 finds.
    m2_found = 1'b0;
    m2_word = '0;
    for (int k = 0; k < 2; k++) m2_found |= dut.m2_tags_q[k] == {1'b1, tag};
    for (int r = 0; r < 2; r++) begin
      m2_picks[r] = dut.m2_there_q[r] && (dut.m2_part_q[r] == tag[1:0]);
      if (m2_picks[r]) m2_word |= read2[r];
    end
    m2_picks_new = dut.m2_new_q && (dut.m2_new_part_q == tag[1:0]);
    if (m2_picks_new) m2_word |= dut.m2_new_data_q[LANE*8+:8];
    m2_right = !(m2_found || (dut.m2_comes_q && (dut.tag_q == tag))) || (m2_word == m2_q.sees);
    side_word = '0;
    for (int r = 0; r < 2; r++) if (dut.side_pick_q[r]) side_word |= read2[r];
  end

  logic at_side;                           // head or walker want the watched word
  assign at_side = dut.side_addr_q[63:3] == {55'd0, watch};
  always_comb if (started && rst_ni) begin
    h_lines: assert (lines);
    h_value: assert (value);
    if (line == INIT) h_init: assert ((old == NONE) && !dut.w_q && !dut.cleans_q && (dut.count_q == '0));

    // The line that comes, and its way
    if (comes) begin
      h_new:  assert (cache_en && (dut.tag_q[50:3] == 48'd1) && (holds_new == '0));
      h_same: assert ((dut.same_q == same) && ((line == PICK) || !same[!dut.way_q]));
    end
    if (((line == FILL) || ((line == SWAP) && !dut.cleans_q)) && ({dut.tag_q, dut.set_q} == {tag, set}) &&
        ((line == SWAP) || (dut.count_q > word)) && !kept)
      h_filled: assert (dut.fill_q[word ^ dut.way_q][LANE*8+:8] == mem_q);
    if (line == SWAP) h_swap: assert (!dut.w_q && (dut.count_q == '0) && (!dut.cleans_q || (old == NONE)));
    // A line that stores have written is read before another one takes its place.
    if ((line == SWAP) && !dut.cleans_q) a_old_read: assert ((old != NONE) || !written[dut.way_q][dut.set_q]);
    if (dut.joined_q) h_joined: assert ((line == ASK) && !dut.w_q && have[dut.w_at_q[0]] && (dut.w_at_q[1] == dut.set_q) &&
                                        (dut.w_bytes_q == 8'hFF));
    h_whole: assert (dut.whole_q == ((line inside {ASK, SWAP}) && (have == 2'b11)));
    if (line == FILL) h_part: assert (have != 2'b11);
    if (line == FILL) h_fill: assert ((side != ANSWER) && (!dut.w_q || ((old == NONE) && (dut.count_q == '0))));
    h_count: assert ((dut.count_q == '0) || (line == FILL) || (old == SEND));

    // The line that goes
    // The first word is already buffered during any overlap with FILL.
    if (old == SEND) h_old_word: assert (
        dut.old_word_q == dut.old_q[((line == FILL) ? 1'b0 : dut.count_q) ^ dut.old_way_q]);
    if (old != NONE) begin
      h_old:  assert (cache_en && (old_tag[50:3] == 48'd1) && (line != INIT) && (side != ANSWER) &&
                      ((old != READ1) || stays || ((line == POST) && dut.cleans_q)));
      h_gone: assert (dut.cleans_q || (holds_old == (stays ? 2'b01 << dut.way_q : 2'b00)));
      if (stays) h_stays: assert ((old_set == dut.set_q) && (old_way == dut.way_q));
      if (old == READ1) h_leave: assert (valid[dut.way_q][dut.set_q] &&
                                         (dut.look_tags_q[dut.way_q] == {1'b1, tags[dut.way_q][dut.set_q]}));
    end
    if ((line == SWAP) && dut.cleans_q) h_cleaned: assert (written[dut.way_q][dut.set_q]);
    if (dut.cleans_q) h_cleans: assert ((side == CLEAN) && (line inside {SCAN, SWAP, POST}) && cleaned);
    if (line == SCAN) h_scan: assert (dut.cleans_q);

    // Stores on their way into the RAMs
    if (dut.w_q) h_w: assert (w_right && ready[dut.w_at_q[1]] && !(side inside {DATA, DEVICE, ANSWER, CLEAN}) &&
                              ((side != LOOK) || !walks));
    if (dut.wrote_q) h_wrote: assert (wrote_right && ready[dut.wrote_at_q[1]]);
    if (dut.put_looks || ((side == LOOK) && dut.cached_q && !dut.tags_move))
      h_looked: assert (looked);
    if (dut.apart_q) h_apart: assert (said_q && (dut.ahead_at_q == said_word_q) &&
                                      (!dut.w_q || (took_q && (dut.w_at_q == took_word_q) && (took_word_q != said_word_q))));
    if (dut.ready_q) h_ready: assert (dut.ahead_q && (dut.tags_move || busy || ahead));
    if (dut.read_q) h_read: assert (dut.m1_lost_q || !m1_q.valid);
    if (dut.ready_q && dut.read_q && !dut.stale && !dut.tags_move && (dut.ahead_at_q == {set, word}))
      h_ahead: assert ((holds == '0) || (read1[holds[1] ^ word] == arch_q));

    // Loads
    if (m1_q.valid && !dut.m1_lost_q && (m1_q.addr[8:3] == watch) && bytes_of(m1_q)[LANE] && (line != INIT) &&
        !((line == POST) && (dut.set_q == set)))
      h_m1: assert (m1_right);
    if (wants && !dut.m2_lost_q) h_m2: assert (m2_right && (side != DATA));
    if (m1_q.valid && (line inside {FILL, SWAP}) && !dut.cleans_q && ({dut.tag_q, dut.set_q} == {tag, set}) &&
        (m1_q.addr[8:3] == watch))
      h_m1_new: assert (m1_q.sees == arch_q);
    if (m2_q.valid && dut.m2_comes_q)
      h_m2_new: assert (dut.m2_new_q && (line inside {FILL, SWAP, POST}) && !dut.cleans_q && (m2_q.addr[4] == dut.set_q) &&
                        (dut.m2_new_part_q == dut.tag_q[1:0]));
    h_pipe: assert ((!m1_q.valid || ((dut.m1_offset_q == {3'd0, m1_q.addr}) && (dut.m1_funct3_q == m1_q.funct3))) &&
                    (!m2_q.valid || ((dut.m2_offset_q == {3'd0, m2_q.addr}) && (dut.m2_funct3_q == m2_q.funct3))));
    if (m2_q.valid && !(line inside {INIT, POST})) h_m2_tags: assert (m2_tags);
    h_loads: assert ((dut.m1_load_q == m1_q.valid) && (dut.m2_load_q == m2_q.valid) &&
                     (!m1_q.valid || !dut.m1_ones_q || (dut.m1_funct3_q == 3'b010)) &&
                     (!m2_q.valid || !dut.m2_ones_q || (dut.m2_funct3_q == 3'b010)));

    h_aligned: assert ((!m1_q.valid || aligned(m1_q)) && (!m2_q.valid || aligned(m2_q)));

    // Head and walker
    if (put_q.valid) h_put: assert (cache_en && (put_q.addr[55:8] == 48'd1));
    // The word of then_i
    if (dut.guess1_q) h_guess1: assert (dut.then_q && !dut.ahead_q && !dut.ready_q && guessed && (side != LOOK) &&
                                        !(line inside {INIT, SWAP, POST}));
    if (dut.guess1_q && !dut.w_q && (dut.guess_at_q == {set, word}))
      h_guess1_read: assert ((holds == '0) || (read1[holds[1] ^ word] == arch_q));
    if (dut.guess2_q) h_guess2: assert (!dut.w_q && (dut.w_way_q != 2'b11) &&
        (dut.side_pick_q == (dut.ahead_at_q[0] ? {dut.w_way_q[0], dut.w_way_q[1]} : dut.w_way_q)));
    if (dut.guess2_q && !dut.tags_move && (dut.ahead_at_q == {set, word}))
      h_guess2_read: assert ((holds == '0) || (read2[holds[1] ^ word] == arch_q));
    if (head_q.on) h_head: assert ((head_q.op != 2'd3) && head_q.allow &&
                                   (!put_q.valid || (early_q && (put_q.addr[8:3] != head_q.addr[8:3]))) &&
                                   (!head_q.amo || (head_q.op == DOP_LOAD)) &&
                                   (!head_q.second || ((head_q.op == DOP_STORE) && dut.asked_q &&
                                                       (!early_q || (cache_en && head_q.addr[8])))));
    if (early_q) h_early: assert (head_q.on && (head_q.op != DOP_CLEAN));
    if (tried_q) h_tried: assert (head_q.on && !(cache_en && head_q.addr[8]));
    if (busy && !walks && !dut.early_q) h_not_early: assert (!early_q);
    if (busy) h_only_look: assert (!dut.early_q || (side == LOOK) || dut.cached_q);
    if (busy && walks && !dut.early_q) h_sure: assert (!now.guess);
    h_walks: assert ((!walk_q.on || ((walk_q.op inside {DOP_LOAD, DOP_STORE}) && (walk_q.bytes == 8'hFF))) &&
                     (!gone_q.on || ((gone_q.op inside {DOP_LOAD, DOP_STORE}) && (gone_q.bytes == 8'hFF))));
    if (busy) begin
      h_who:  assert (now.on && now.allow && (dut.side_addr_q == {55'd0, now.addr}) && (dut.side_op_q == now.op) &&
                      (dut.side_bytes_q == now.bytes) && (dut.side_wdata_q == now.data) &&
                      (dut.cached_q == (cache_en && now.addr[8])));
      h_kind: assert ((side == DONE) || ((side == CLEAN) == (now.op == DOP_CLEAN)));
      h_done: assert ((now.op == DOP_CLEAN) || (now.done == ((side inside {ANSWER, DONE, DATA}) &&
                      !(dut.cached_q && (now.op == DOP_LOAD)))));
      h_way:  assert (!(side inside {DEVICE, ANSWER}) || !dut.cached_q);
    end
    if (busy && (!walks || dut.dropped_q)) h_lock: assert (!(walk_q.on && (walk_q.op == DOP_STORE)));
    if (paused_q) h_paused: assert (!busy);
    if (side == LOOK) h_look: assert ((!dut.wrote_q || (dut.wrote_at_q != now.addr[4:3])) &&
                                      ((now.op != DOP_LOAD) || dut.m1_lost_q || !m1_q.valid));
    if (!busy || walks) h_head_new: assert (!head_q.on || !head_q.done);
    if (!walks || dut.dropped_q) h_walk_new: assert (!walk_q.on || !walk_q.done);
    if (side == DATA) h_data: assert (dut.cached_q && (now.op == DOP_LOAD) && (dut.m2_lost_q || !m2_q.valid));
    if (side == ANSWER) h_answer: assert ((line == IDLE) && (old == NONE));
    if (at_side && (now.op == DOP_LOAD)) begin
      if ((side == LOOK) && dut.cached_q && !dut.tags_move)
        h_side1: assert ((holds == '0) || (read1[holds[1] ^ word] == arch_q));
      if (side == DATA) h_side2: assert (side_word == arch_q);
      if (side == DONE) h_side3: assert (dut.side_rdata_q[LANE*8+:8] == arch_q);
    end
    if ((side == DONE) && (now.op == DOP_CLEAN)) h_up_to_date: assert (mem_q == arch_q);
    if (((line inside {PICK, ASK}) && ({dut.tag_q, dut.set_q} == {tag, set})) ||
        ((side == LOOK) && dut.cached_q && (now.addr[8:4] == watch[8:4])))
      h_asked: assert (asked_q);

    // What was counted
    if ((side == DONE) && dut.cached_q && (now.op == DOP_LOAD)) h_counted: assert (walks && load_q);
    if (for_walk_q) h_for_walk: assert (side == DONE);
    h_miss: assert ((miss == (line == PICK)) && (miss_q == (line == ASK)));

    // Where the bus is
    // Compare the registered request directly with the original state
    // decode, also when the old line or a stalled bus blocks the device.
    a_bus_idle: assert (dut.bus_idle_q == (line == IDLE));
    a_bus_device: assert (dut.bus_device_q == ((side == DEVICE) && (line == IDLE)));
    a_bus_line: assert (dut.bus_line_q == (line inside {PICK, ASK}));
    a_bus_send: assert (dut.bus_send_q == ((old == SEND) && (line != FILL)));
    a_bus_valid: assert (bus_valid == (((old == SEND) && (line != FILL)) ||
                         ((old == NONE) && (((line inside {PICK, ASK}) && !dut.hold_q && !dut.whole_q) ||
                                            ((side == DEVICE) && (line == IDLE))))));
    a_device_goes: assert (dut.device_goes == (bus_beat && (old == NONE) && (side == DEVICE) && (line == IDLE)));
    h_owes:  assert ((bus.owes_q == ((line == FILL) || (side == ANSWER))) &&
                     (bus.burst_q == ((old == SEND) && (line != FILL) && (dut.count_q != '0))));
    if (bus.burst_q) h_burst: assert ((bus.beats_q == '0) &&
                                      (bus.next_q == {dut.old_tag_q[3:0], dut.old_set_q, 1'b1, 3'd0}));
    if (line == FILL) h_beats: assert (bus.read_q && (bus.left_q == 8'd1 - 8'(dut.count_q)) &&
                                       (bus.addr_q == {dut.tag_q[3:0], dut.set_q, dut.count_q, 3'd0}));
    if (side == ANSWER) h_device: assert ((bus.left_q == '0) && (bus.addr_q == now.addr) &&
                                          (bus.read_q == (now.op == DOP_LOAD)));
  end

  // ---- What can happen ----
  logic back_q;                            // the byte went out, and memory had another value
  always_ff @(posedge clk_i)
    back_q <= rst_ni && (back_q || (bus_beat && bus_write && !one && (bus_addr[8:3] == watch) && (mem_q != arch_q)));
  logic hits;
  assign hits = wants && page.ok && !page.other && tell.hit;
  always_comb if (started && rst_ni) begin
    c_hit_fill:   cover (hits && (line == FILL));
    c_hit_back:   cover (hits && (old == SEND));
    c_send_wait:  cover ((old == SEND) && (line == FILL) && !bus_rsp);
    c_dev_block:  cover (dut.bus_device_q && (old == SEND) && bus_beat && bus_last);
    c_dev_wait:   cover (dut.bus_device_q && (old == NONE) && !bus_ready);
    c_dev_miss:   cover ((side == LOOK) && !dut.cached_q && !dut.early_q && dut.miss);
    c_init_end:   cover ((line == INIT) && dut.last_set);
    c_clean_end:  cover (dut.clean_done);
    c_put_ask:    cover (put_ready && (line == ASK));
    c_out_early:  cover (bus_beat && bus_write && !one && (line == SWAP));
    c_put_back:   cover (put_ready && (old == SEND));
    c_from_fill:  cover (wants && page.ok && !page.other && tell.hit && (line == FILL) && (dut.tag_q == tag));
    c_join:       cover (dut.joins && (old == NONE));
    c_whole:      cover (dut.enters && kept);
    c_partly:     cover ((line == SWAP) && kept && !dut.whole_q);
    c_join_back:  cover (leaving && kept && (below != arch_q) && bus_beat);
    c_new:        cover (hits && dut.pick_new);
    c_back:       cover (hits && back_q);
    c_same:       cover ((line == PICK) && (dut.same_q != '0));
    c_full:       cover ((line == PICK) && (dut.same_q == '0) && valid[0][dut.set_q] && valid[1][dut.set_q]);
    c_same_back:  cover ((old == SEND) && (line == ASK) && ({dut.tag_q, dut.set_q} == {dut.old_tag_q, dut.old_set_q}));
    c_clean:      cover (back_q && head_rsp && (head_q.op == DOP_CLEAN));
    c_waits:      cover ((side == DEVICE) && (old == SEND));
    c_steals:     cover (dut.side_goes && ask.valid);
    c_quick_load: cover (dut.quick && (head_q.op == DOP_LOAD) && back_q);
    c_at_once:    cover (dut.quick && dut.at_once && (head_q.addr[8:3] == watch));
    c_quick_pair: cover (dut.quick && (head_q.op == DOP_STORE) && dut.w_q);
    c_stale:      cover (!busy && head_req && dut.tries && dut.look_hit && dut.stale && (head_q.op == DOP_LOAD));
    c_dropped:    cover (store && walks && dut.dropped_q);
    c_walk_write: cover (walk_grant && !walk_drop_i && (walk_q.op == DOP_STORE) && cache_en && walk_q.addr[8]);
    c_refused:    cover (walk_grant && !walk_q.allow);
    c_later:      cover (walk_later && !walk_drop_i);
    c_guess:      cover (walk_grant && walk_q.guess && walk_q.allow && (walk_q.op == DOP_LOAD));
    c_no_write:   cover (walk_grant && !walk_q.allow && (walk_q.op == DOP_STORE));
    c_paused:     cover (head_q.on && !head_req);
    c_amo:        cover (head_rsp && head_q.second && back_q);
    c_beside:     cover (put_ready && head_req);
    c_early:      cover (put_ready && head_q.on && head_q.op == DOP_LOAD);
    c_early_load: cover (put_q.valid && head_rsp && (head_q.op == DOP_LOAD) && (head_q.addr[8:3] == watch) && cache_en && head_q.addr[8]);
    c_early_waits: cover (early_q && tried_q && put_ready);
  end
endmodule
`default_nettype wire
