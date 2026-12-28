// slop_ooo_sq: a load gets each byte from the youngest older store that writes
// it, else from the cache, or it is told to wait; and it waits only if the
// store that decides cannot help yet. Every store is reported once, when it has
// its page and its data, and reaches the cache once, after it retired, in
// program order. A flush removes exactly those that have not retired. A load of
// 8 bytes that an atomic before it has locked waits, whatever the stores say. An atomic
// hears whether an older store of its 8 bytes is left that has shown its address.
//
// The reference is a ring of its own. Its places get everything about a store
// when it is renamed: page, offset, bytes, data. The queue hears of them later,
// piece by piece. left_q is the oldest store that is not in the cache, the
// first finals_q from there on have retired, the first tolds_q are reported,
// count_q are renamed.
// Of the memory one byte is watched, any one, chosen freely during the first
// reset: mem_q is what the cache has there. Whatever is shown for a load of
// this byte holds for every byte of every load.
//
// Assumptions, all on inputs and built in by gating them. In the cycle of a
// flush search, answer and data say anything at all.
//   - two stores at most are renamed per cycle, into free places, and nothing
//     comes for them before the next cycle
//   - a store searches until it has its page, not again before its answer; its
//     data are read once. Only an aligned one gets a page
//   - a load searches when all older stores have, and before anything younger
//     than it has retired. It read the RAM of the cache one cycle before, just
//     before a write in that cycle
//   - only reported stores retire
`default_nettype none
module fv_ooo_sq
  import slop_ooo_pkg::*;
#(
    parameter int unsigned PLACES = 4
) (
    input wire                          clk_i,
    input wire                          rst_ni,
    input wire [1:0]                    add_i,           // so many stores are renamed,
    input wire [1:0][43:0]              add_page_i,      // these
    input wire [1:0][11:3]              add_word_i,
    input wire [1:0][7:0]               add_bytes_i,
    input wire [1:0][63:0]              add_data_i,
    input wire [1:0][ROB_W:0]           add_rob_i,
    input wire search_t                 search_i,
    input wire leave_t                  leave_i,
    input wire data_go_t                data_go_i,
    input wire [63:0]                   data_i,
    input wire commit_t [NUM_LANES-1:0] commit_i,
    input wire flush_t                  flush_i,
    input wire lock_t [NUM_LOCKS-1:0]   lock_i,
    input wire before_t                 before_i,
    input wire                          put_ready_i,
    input wire [43:0]                   watch_page_i,
    input wire [11:3]                   watch_word_i,
    input wire [2:0]                    watch_lane_i,
    input wire [7:0]                    memory_i         // what is there first
);
  localparam int unsigned W = $clog2(PLACES);
  typedef logic [W-1:0] at_t;
  typedef logic [W:0]   num_t;             // 0 to PLACES, and a little more
  // The place n behind p.
  function automatic store_t behind(input store_t p, input num_t n);
    logic [STORE_W+1:0] sum;
    sum = (STORE_W+2)'(p[STORE_W-1:0]) + (STORE_W+2)'(n);
    if (sum >= (STORE_W+2)'(PLACES)) return {!p[STORE_W], STORE_W'(sum - (STORE_W+2)'(PLACES))};
    return {p[STORE_W], STORE_W'(sum)};
  endfunction
  // 1, 2, 4 or 8 bytes at a multiple of their number.
  function automatic logic aligned(input logic [7:0] bytes);
    return bytes inside {8'h01, 8'h02, 8'h04, 8'h08, 8'h10, 8'h20, 8'h40, 8'h80,
                         8'h03, 8'h0C, 8'h30, 8'hC0, 8'h0F, 8'hF0, 8'hFF};
  endfunction
  // What a store writes to one lane: counted from its first byte.
  function automatic logic [7:0] byte_of(input logic [63:0] data, input logic [7:0] bytes,
                                         input logic [2:0] lane);
    logic [2:0] n;
    n = lane & 3'($countones(bytes) - 1);
    return data[8*n+:8];
  endfunction

  logic        started = 1'b0;
  logic [43:0] page_n;                     // the watched byte
  logic [11:3] word_n;
  logic [2:0]  lane_n;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!started) begin
      page_n <= watch_page_i;
      word_n <= watch_word_i;
      lane_n <= watch_lane_i;
    end
  end

  // ---- The ring of the reference ----
  store_t                   left_q;
  logic                     gone_q;        // the one before it went to the cache in the last cycle
  num_t                     finals_q, tolds_q, count_q;
  logic [PLACES-1:0][43:0]  page;
  logic [PLACES-1:0][11:3]  word;
  logic [PLACES-1:0][7:0]   bytes;
  logic [PLACES-1:0][63:0]  data;
  logic [PLACES-1:0][ROB_W:0] rob;
  logic [PLACES-1:0]        known_q, paged_q, sent_q, has_q;  // what the queue has heard
  logic [7:0]               mem_q, ram_q;  // now, and what a load in M1 has read
  num_t [PLACES-1:0]        age;           // 0: the oldest one that is not in the cache
  logic [PLACES-1:0]        there, writes; // it writes the watched byte
  always_comb
    for (int i = 0; i < int'(PLACES); i++) begin
      age[i] = num_t'(i) - num_t'(at_t'(left_q)) + ((at_t'(i) < at_t'(left_q)) ? num_t'(PLACES) : '0);
      there[i] = age[i] < count_q;
      writes[i] = (page[i] == page_n) && (word[i] == word_n) && bytes[i][lane_n];
    end

  // ---- Inputs ----
  logic                    flush;
  search_t                 search;
  leave_t                  leave;
  data_go_t                data_go;
  logic [63:0]             data_in;
  commit_t [NUM_LANES-1:0] commit;
  num_t                    came, retired;
  logic                    in_m2_q, go_q;  // a store is in M2; its data were read
  at_t                     m2_q, go_at_q;
  at_t                     s_at, g_at;
  num_t                    s_age;          // stores before the load
  assign flush = flush_i.valid;
  assign s_at = at_t'(search_i.store);
  assign g_at = at_t'(data_go_i.store);
  always_comb begin
    came = num_t'(add_i);
    if (came > num_t'(2)) came = num_t'(2);
    if (count_q + came > num_t'(PLACES)) came = '0;

    s_age = num_t'(s_at) - num_t'(at_t'(left_q)) + ((s_at < at_t'(left_q)) ? num_t'(PLACES) : '0);
    if (!search_i.is_store && (s_age == '0) && search_i.rob[0]) s_age = num_t'(PLACES);
    search = search_i;
    if (!flush) begin
      search.store = behind(left_q, s_age);
      if (search_i.is_store) begin
        search.valid = search_i.valid && (int'(s_at) < int'(PLACES)) && there[s_at] &&
                       (age[s_at] >= finals_q) && !paged_q[s_at] && !(in_m2_q && (m2_q == s_at));
        search.rob = rob[s_at];
        search.offset[11:3] = word[s_at];
        search.bytes = bytes[s_at];
      end else begin
        search.valid = search_i.valid && (int'(s_at) < int'(PLACES)) && (s_age >= finals_q) &&
                       (s_age <= count_q);
        for (int i = 0; i < int'(PLACES); i++)
          if ((age[i] < s_age) && !known_q[i]) search.valid = 1'b0;
      end
    end

    leave = leave_i;
    if (!flush && in_m2_q) begin
      leave.valid = 1'b1;
      if (!aligned(bytes[m2_q]) && (leave_i.answer == M_DATA)) leave.answer = M_REDO;
      if (leave.answer == M_DATA) leave.page = page[m2_q];
    end

    data_go = data_go_i;
    if (!flush) begin
      data_go.store = behind(left_q, age[g_at]);
      data_go.valid = data_go_i.valid && (int'(g_at) < int'(PLACES)) && there[g_at] &&
                      (age[g_at] >= finals_q) && !sent_q[g_at];
    end
    data_in = (go_q && !flush) ? data[go_at_q] : data_i;

    commit = commit_i;
    retired = '0;
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      if (finals_q + retired == tolds_q) commit[l].is_store = 1'b0;
      if (commit[l].valid && commit[l].is_store) retired++;
    end
  end

  // The atomic stands behind b_age stores.
  before_t asker;
  num_t    b_age;
  logic    none, one, one_q, on_q;         // on_q: that was no reset
  always_comb begin
    b_age = num_t'(at_t'(before_i.store)) - num_t'(at_t'(left_q)) +
            ((at_t'(before_i.store) < at_t'(left_q)) ? num_t'(PLACES) : '0);
    if ((b_age == '0) && before_i.store[STORE_W]) b_age = num_t'(PLACES);
    if ((int'(at_t'(before_i.store)) >= int'(PLACES)) || (b_age > count_q)) b_age = count_q;
    asker = '{store: behind(left_q, b_age), offset: before_i.offset};
    one = 1'b0;
    for (int i = 0; i < int'(PLACES); i++)
      if (known_q[i] && (word[i] == asker.offset) &&
          ((there[i] && (age[i] < b_age)) || (!there[i] && gone_q && (age[i] == num_t'(PLACES - 1)) &&
                                              (b_age != num_t'(PLACES)))))
        one = 1'b1;
  end
  always_ff @(posedge clk_i) {one_q, on_q} <= {one, rst_ni};

  found_t     found;
  report_t    report;
  store_put_t put;
  store_t     left;
  logic [11:3] next, next_n;
  slop_ooo_sq #(.PLACES(PLACES)) dut (
      .clk_i, .rst_ni, .search_i(search), .leave_i(leave), .data_go_i(data_go), .commit_i(commit),
      .flush_i, .lock_i, .before_i(asker), .none_o(none), .data_i(data_in), .put_ready_i, .found_o(found), .report_o(report), .put_o(put),
      .next_o(next), .left_o(left));
  always_ff @(posedge clk_i) if (!put.valid || put_ready_i) next_n <= next;

  // ---- What the queue should show ----
  at_t  first, told;
  logic want_put, want_report, taken;
  assign first = at_t'(left_q);
  assign told = at_t'(behind(left_q, tolds_q));
  assign want_put = finals_q != '0;
  assign want_report = (tolds_q < count_q) && paged_q[told] && has_q[told];
  assign taken = want_put && put_ready_i;

  // A load in M1: the stores before it, from the one that has just gone on.
  // by is the youngest that overlaps, want what the program must read.
  logic              asks, any, covers, locked;
  logic [PLACES-1:0] older;
  at_t               by;
  num_t              by_age;               // 0: the one that has gone
  logic [7:0]        want;
  assign asks = search.valid && !search.is_store && !flush;
  always_comb begin
    locked = 1'b0;
    for (int k = 0; k < int'(NUM_LOCKS); k++)
      if (lock_i[k].valid && (lock_i[k].offset == search.offset[11:3]) && rob_before(lock_i[k].rob, search.rob))
        locked = 1'b1;
    any = 1'b0;
    by = '0;
    by_age = '0;
    want = mem_q;
    for (int i = 0; i < int'(PLACES); i++) begin
      logic gone;
      gone = gone_q && (age[i] == num_t'(PLACES - 1));
      older[i] = (age[i] < s_age) || gone;
      if (older[i] && (word[i] == search.offset[11:3]) && ((bytes[i] & search.bytes) != '0) &&
          (!any || (!gone && (age[i] >= by_age)))) begin
        any = 1'b1;
        by = at_t'(i);
        by_age = gone ? '0 : age[i];
      end
    end
    covers = any && ((search.bytes & ~bytes[by]) == '0) &&
             (paged_q[by] || (in_m2_q && (m2_q == by) && (leave.answer == M_DATA))) &&
             (has_q[by] || (go_q && (go_at_q == by)));
    // In program order: the last one that writes it counts.
    for (int n = 0; n < int'(PLACES); n++)
      for (int i = 0; i < int'(PLACES); i++)
        if ((age[i] == num_t'(n)) && (age[i] < s_age) && writes[i])
          want = byte_of(data[i], bytes[i], lane_n);
  end

  logic       asked_q, watched_q, any_q, covers_q, locked_q, by_gone_q, just_q;
  logic [7:0] want_q, cache_q;
  always_ff @(posedge clk_i) begin
    asked_q   <= asks && rst_ni;
    watched_q <= (search.offset[11:3] == word_n) && search.bytes[lane_n];
    any_q     <= any;
    covers_q  <= covers;
    locked_q  <= locked;
    want_q    <= want;
    cache_q   <= ram_q;
    by_gone_q <= any && !there[by];
    just_q    <= covers && !(paged_q[by] && has_q[by]);
  end

  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      left_q <= '0;
      gone_q <= 1'b0;
      finals_q <= '0;
      tolds_q <= '0;
      count_q <= '0;
      in_m2_q <= 1'b0;
      go_q <= 1'b0;
      mem_q <= memory_i;
      ram_q <= memory_i;
      known_q <= '0;
      paged_q <= '0;
      sent_q <= '0;
      has_q <= '0;
    end else begin
      if (taken) left_q <= behind(left_q, num_t'(1));
      gone_q <= taken;
      finals_q <= finals_q + retired - num_t'(taken);
      tolds_q <= (flush ? finals_q + retired : tolds_q + num_t'(want_report)) - num_t'(taken);
      count_q <= (flush ? finals_q + retired : count_q + came) - num_t'(taken);
      ram_q <= mem_q;
      if (taken && writes[first]) mem_q <= byte_of(data[first], bytes[first], lane_n);
      in_m2_q <= search.valid && search.is_store && !flush;
      m2_q <= at_t'(search.store);
      go_q <= data_go.valid && !flush;
      go_at_q <= at_t'(data_go.store);
      if (!flush) begin
        if (search.valid && search.is_store) known_q[s_at] <= 1'b1;
        if (in_m2_q && (leave.answer == M_DATA)) paged_q[m2_q] <= 1'b1;
        if (data_go.valid) sent_q[g_at] <= 1'b1;
        if (go_q) has_q[go_at_q] <= 1'b1;
        for (int k = 0; k < 2; k++)
          if (num_t'(k) < came) begin
            automatic at_t i = at_t'(behind(left_q, count_q + num_t'(k)));
            page[i] <= add_page_i[k];
            word[i] <= add_word_i[k];
            bytes[i] <= add_bytes_i[k];
            data[i] <= add_data_i[k];
            rob[i] <= add_rob_i[k];
            known_q[i] <= 1'b0;
            paged_q[i] <= 1'b0;
            sent_q[i] <= 1'b0;
            has_q[i] <= 1'b0;
          end
      end
    end

  // ---- What must hold ----
  logic wait_for;                          // the load has to try again
  assign wait_for = found.overlap && !(found.covers && (found.page == page_n));
  always_comb if (started && rst_ni) begin
    if (asked_q) begin
      if (locked_q) a_lock: assert (wait_for);
      else a_answer: assert ((found.overlap == any_q) && (!any_q || (found.covers == covers_q)));
      if (watched_q && !wait_for)
        a_load: assert ((found.overlap ? found.data[8*lane_n+:8] : cache_q) == want_q);
    end
    if (on_q) a_none: assert (none == !one_q);
    a_report: assert (report.valid == want_report);
    if (report.valid)
      a_same: assert ((report.at == rob[told][ROB_W-1:0]) && report.done && !report.shut && !report.fail);
    a_put:   assert (put.valid == want_put);
    if (put.valid)
      a_order: assert ((put.addr == {page[first], word[first]}) && (put.bytes == bytes[first]) &&
                       (!bytes[first][lane_n] ||
                        (put.data[8*lane_n+:8] == byte_of(data[first], bytes[first], lane_n))));
    a_next:  assert (!put.valid || (put.addr[11:3] == next_n));
    a_left:  assert (left == left_q);
    c_youngest: cover (asked_q && watched_q && !wait_for && found.overlap && (want_q != cache_q) &&
                       ($countones(writes & there) > 1));
    c_gone:  cover (asked_q && watched_q && !wait_for && by_gone_q && (cache_q != want_q));
    c_just:  cover (asked_q && watched_q && !wait_for && just_q);
    c_part:  cover (asked_q && any_q && !covers_q && (&(paged_q & has_q)));
    c_lock:  cover (asked_q && locked_q && covers_q);
    c_none:  cover (one && (b_age != count_q) && (count_q == num_t'(PLACES)));
    c_full:  cover (finals_q == num_t'(PLACES));
    c_flush: cover (flush && (retired == num_t'(2)) && (tolds_q > finals_q + retired) && taken);
  end

  // ---- How the queue keeps it, for the induction ----
  // Not promises to the outside: they are proven like the rest. The one that
  // has just gone to the cache still counts, its place has no new owner yet.
  logic [PLACES-1:0] gone, held;
  logic              places_ok, heard_ok, bits_ok, kept_ok, mem_ok;
  always_comb begin
    places_ok = (int'(left_q[STORE_W-1:0]) < int'(PLACES)) && (dut.left_q == left_q) &&
                (dut.left_q == (gone_q ? behind(dut.free_q, num_t'(1)) : dut.free_q)) &&
                (dut.next_q == behind(left_q, num_t'(want_put))) &&
                (dut.commit_q == behind(left_q, finals_q)) &&
                (dut.told_q == behind(left_q, tolds_q));
    bits_ok = (dut.store_q == in_m2_q) && (!in_m2_q || (dut.store_at_q == m2_q)) &&
              (dut.go_q == go_q) && (!go_q || (dut.go_at_q == go_at_q));
    heard_ok = (!in_m2_q || (there[m2_q] && known_q[m2_q] && !paged_q[m2_q])) &&
               (!go_q || (there[go_at_q] && sent_q[go_at_q] && !has_q[go_at_q]));
    kept_ok = 1'b1;
    mem_ok = gone_q || (mem_q == ram_q);
    for (int i = 0; i < int'(PLACES); i++) begin
      gone[i] = gone_q && (age[i] == num_t'(PLACES - 1));
      held[i] = there[i] || gone[i];
      bits_ok &= (dut.known_q[i] == (held[i] && known_q[i])) &&
                 (dut.page_q[i] == (held[i] && paged_q[i])) &&
                 (dut.data_q[i] == (held[i] && has_q[i])) &&
                 (dut.final_q[i] == ((age[i] < finals_q) || gone[i]));
      if (held[i]) begin
        heard_ok &= (known_q[i] || !paged_q[i]) && (aligned(bytes[i]) || !paged_q[i]) &&
                    (has_q[i] == (sent_q[i] && !(go_q && (go_at_q == at_t'(i))))) &&
                    (!((age[i] < tolds_q) || gone[i]) || (paged_q[i] && has_q[i]));
        if (known_q[i])
          kept_ok &= (dut.lap_q[i] == (left_q[STORE_W] ^ (at_t'(i) < at_t'(left_q)) ^ gone[i])) &&
                     (dut.offset_q[i] == word[i]) && (dut.bytes_q[i] == bytes[i]) &&
                     (dut.offset_m[i] == word[i]) && (dut.bytes_m[i] == bytes[i]) &&
                     (dut.rob_m[i] == rob[i][ROB_W-1:0]) &&
                     (!aligned(bytes[i]) || ((4'd1 << dut.size_m[i]) == 4'($countones(bytes[i]))));
        if (paged_q[i]) kept_ok &= dut.page_m[i] == page[i];
        if (has_q[i]) kept_ok &= dut.data_m[i] == data[i];
      end
      if (gone[i])
        mem_ok &= mem_q == (writes[i] ? byte_of(data[i], bytes[i], lane_n) : ram_q);
    end
  end
  always_comb if (started && rst_ni) begin
    h_counts: assert ((finals_q <= tolds_q) && (tolds_q <= count_q) &&
                      (count_q <= num_t'(PLACES) - num_t'(gone_q)));
    h_places: assert (places_ok);
    h_heard:  assert (heard_ok);
    h_bits:   assert (bits_ok);
    h_kept:   assert (kept_ok);
    h_mem:    assert (mem_ok);
  end
endmodule
`default_nettype wire
