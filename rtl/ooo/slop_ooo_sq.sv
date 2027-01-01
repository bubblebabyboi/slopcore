// Store queue of the out-of-order core (#191): the stores between
// rename and the data cache, in program order. A load looks for older stores
// here; committed stores go from here to the cache.
//
// The search compares only address bits 11 to 3, which are the same before and
// after translation, so it does not wait for the page. The youngest older store
// that writes one of the bytes decides alone. Bytes of several stores are never
// put together: such a load waits until they are in the cache.
//
//   search_i   M1. A store leaves its offset, at every try the same one. A load
//              asks, and found_o answers one cycle later, in M2. All older
//              stores have been here before it
//   leave_i    M2, the cycle after its search_i. M_DATA: the page of the store
//   data_go_i  G. data_i follows one cycle later: the whole register, of which
//              the low bytes count. Once for each store, before or after its
//              address
//   report_o   done: a store has its page and its data. In program order, one
//              per cycle, one multiplexer behind the registers
//   commit_i   the oldest stores that are not final are final. Only after their
//              report
//   flush_i    all that are not final are gone. The other inputs do not count
//   put_o      the oldest final store, until put_ready_i
//   next_o     where the store behind put_o goes. Without put_o: where that will be in the
//              next cycle, if it is valid then
//   left_o     mem_left_t.store. A place is free one cycle after the write
//   lock_i     bytes that an atomic at the head may write. To a younger load they
//              look like those of a store that has no data yet
//   before_i   an atomic asks whether an older store writes in its 8 bytes. none_o
//              answers one cycle later, for all stores that have been in M1
//
// A store that the cache takes in cycle t is found until t + 1. The load in M1
// then has read the RAM of the cache in t, maybe just before the write. So
// nothing may come for the next store in this place before t + 2; it cannot,
// because it is renamed in t + 1 at the earliest.
`default_nettype none
module slop_ooo_sq
  import slop_ooo_pkg::*;
#(
    parameter int unsigned NEXT_W = 9,          // next store word, including bank bits for large caches
    parameter int unsigned PLACES = NUM_STORES   // fewer in tests and proofs, but at least 4
) (
    input  wire                           clk_i,
    input  wire                           rst_ni,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire search_t                  search_i,
    input  wire leave_t                   leave_i,
    input  wire data_go_t                 data_go_i,
    input  wire commit_t [NUM_LANES-1:0]  commit_i,
    input  wire flush_t                   flush_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire lock_t   [NUM_LOCKS-1:0]  lock_i,
    input  wire before_t                  before_i,
    output logic                          none_o,
    input  wire          [63:0]           data_i,
    input  wire                           put_ready_i,
    output found_t                        found_o,
    output report_t                       report_o,
    output store_put_t                    put_o,
    output wire    [NEXT_W+2:3]           next_o,
    output store_t                        left_o
);
  typedef logic [$clog2(PLACES)-1:0] at_t;       // a place without its lap

  // The place behind p. Not "+": Yosys would take a carry chain for it.
  function automatic store_t after(input store_t p);
    logic carry;
    carry = 1'b1;
    for (int i = 0; i <= int'(STORE_W); i++) begin
      after[i] = p[i] ^ carry;
      carry &= p[i];
    end
    if (p[STORE_W-1:0] == STORE_W'(PLACES - 1)) after = {!p[STORE_W], STORE_W'(0)};
  endfunction

  // Its data may come before its address, so they are kept as they are in the
  // register, and go to all lanes that they may belong to when they are read.
  function automatic logic [1:0] size_of(input logic [7:0] bytes);
    logic two, four;
    two = (&bytes[1:0]) || (&bytes[3:2]) || (&bytes[5:4]) || (&bytes[7:6]);
    four = (&bytes[3:0]) || (&bytes[7:4]);
    return (&bytes) ? 2'd3 : four ? 2'd2 : {1'b0, two};
  endfunction
  function automatic logic [63:0] lanes(input logic [1:0] size, input logic [63:0] data);
    unique case (size)
      2'd0:    return {8{data[7:0]}};
      2'd1:    return {4{data[15:0]}};
      2'd2:    return {2{data[31:0]}};
      default: return data;
    endcase
  endfunction

  logic [PLACES-1:0]        known_q, page_q, data_q;  // its offset, page and data are there
  logic [PLACES-1:0]        final_q, final_d;         // it has committed
  logic [PLACES-1:0]        lap_q;                    // with known_q, like the next two
  logic [PLACES-1:0][11:3]  offset_q;
  logic [PLACES-1:0][7:0]   bytes_q;
  store_t                   told_q;                   // the next one to report
  store_t                   commit_q, commit_d;       // the next one to become final
  store_t                   next_q;                   // the next one for put_o
  store_t                   left_q;                   // the oldest one that is not in the cache
  store_t                   free_q;                   // left_q one cycle ago
  // What is read by place only: LUT RAM.
  logic [ROB_W-1:0]         rob_m   [PLACES];
  logic [11:3]              offset_m[PLACES];
  logic [7:0]               bytes_m [PLACES];
  logic [1:0]               size_m  [PLACES];
  logic [43:0]              page_m  [PLACES];
  logic [63:0]              data_m  [PLACES];

  // ---- M1: the youngest older store that overlaps ----
  // Those in places below that of the load are of its lap, or not older. So it
  // is the highest one below, else the highest one of all.
  logic [PLACES-1:0]   below, same;
  logic [2*PLACES-1:0] over;
  at_t                 at;
  logic                all, whole;       // it writes all bytes; has its page and its data
  logic                locked;
  assign below = ~({PLACES{1'b1}} << at_t'(search_i.store));
  always_comb begin
    at = '0;
    all = 1'b0;
    whole = 1'b0;
    locked = 1'b0;
    for (int k = 0; k < int'(NUM_LOCKS); k++)
      locked |= lock_i[k].valid && !(|(lock_i[k].offset ^ search_i.offset[11:3])) &&
                rob_before(lock_i[k].rob, search_i.rob);
    for (int i = 0; i < int'(PLACES); i++) begin
      same[i] = known_q[i] && !(|(offset_q[i] ^ search_i.offset[11:3])) &&
                (|(bytes_q[i] & search_i.bytes));
      over[i] = same[i] && (lap_q[i] != search_i.store[STORE_W]) && !below[i];
      over[PLACES+i] = same[i] && (lap_q[i] == search_i.store[STORE_W]) && below[i];
    end
    for (int i = 0; i < 2 * int'(PLACES); i++)
      if (over[i]) begin
        at = at_t'(i % int'(PLACES));
        all = !(|(search_i.bytes & ~bytes_q[i%PLACES]));
        whole = page_q[i%PLACES] && data_q[i%PLACES];
      end
  end

  // ---- M2: what it has ----
  logic any_q, all_q, whole_q;
  at_t  at_q;
  always_ff @(posedge clk_i) begin
    any_q   <= (|over) || locked;
    all_q   <= all && !locked;
    whole_q <= whole;                    // still true if it has gone to the cache since
    at_q    <= at;
  end
  assign found_o = '{overlap: any_q, covers: all_q && (whole_q || (page_q[at_q] && data_q[at_q])),
                     page: page_m[at_q], data: lanes(size_m[at_q], data_m[at_q])};

  // ---- For an atomic ----
  logic [PLACES-1:0] low;                // this place is older, if it is of the same lap
  logic              one;
  assign low = ~({PLACES{1'b1}} << at_t'(before_i.store));
  always_comb begin
    one = 1'b0;
    for (int i = 0; i < int'(PLACES); i++)
      one |= known_q[i] && !(|(offset_q[i] ^ before_i.offset)) &&
             ((lap_q[i] == before_i.store[STORE_W]) == low[i]);
  end
  always_ff @(posedge clk_i) none_o <= !one;

  // ---- What comes in, and who goes ----
  logic                 store, store_q;  // a store is in M1, in M2
  logic                 go_q;            // data_i counts
  at_t                  store_at_q, go_at_q;
  logic [NUM_LANES-1:0] more;            // more than so many stores commit
  logic [PLACES-1:0]    drop;
  assign store = search_i.valid && search_i.is_store && !flush_i.valid;
  always_comb begin
    store_t p;
    more = '0;
    for (int l = 0; l < int'(NUM_LANES); l++)
      if (commit_i[l].valid && commit_i[l].is_store) more = {more[NUM_LANES-2:0], 1'b1};
    final_d = final_q;
    commit_d = commit_q;
    p = commit_q;
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      if (more[l]) final_d[at_t'(p)] = 1'b1;
      p = after(p);
      if (more[l]) commit_d = p;
    end
    for (int i = 0; i < int'(PLACES); i++)
      drop[i] = (flush_i.valid && !final_d[i]) ||
                ((free_q != left_q) && (at_t'(free_q) == at_t'(i)));
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      known_q  <= '0;
      page_q   <= '0;
      data_q   <= '0;
      final_q  <= '0;
      commit_q <= '0;
      told_q   <= '0;
      store_q  <= 1'b0;
      go_q     <= 1'b0;
    end else begin
      for (int i = 0; i < int'(PLACES); i++) begin
        if (store && (at_t'(search_i.store) == at_t'(i))) known_q[i] <= 1'b1;
        if (store_q && leave_i.valid && (leave_i.answer == M_DATA) && (store_at_q == at_t'(i)))
          page_q[i] <= 1'b1;
        if (go_q && (go_at_q == at_t'(i))) data_q[i] <= 1'b1;
        if (drop[i]) begin
          known_q[i] <= 1'b0;
          page_q[i]  <= 1'b0;
          data_q[i]  <= 1'b0;
        end
      end
      final_q  <= final_d & ~drop;
      commit_q <= commit_d;
      told_q   <= flush_i.valid ? commit_d : report_o.valid ? after(told_q) : told_q;
      store_q  <= store;
      go_q     <= data_go_i.valid && !flush_i.valid;
    end
  always_ff @(posedge clk_i) begin
    store_at_q <= at_t'(search_i.store);
    go_at_q    <= at_t'(data_go_i.store);
    if (store) begin
      lap_q[at_t'(search_i.store)]    <= search_i.store[STORE_W];
      offset_q[at_t'(search_i.store)] <= search_i.offset[11:3];
      bytes_q[at_t'(search_i.store)]  <= search_i.bytes;
      rob_m[at_t'(search_i.store)]    <= search_i.rob[ROB_W-1:0];
      offset_m[at_t'(search_i.store)] <= search_i.offset[11:3];
      bytes_m[at_t'(search_i.store)]  <= search_i.bytes;
      size_m[at_t'(search_i.store)]   <= size_of(search_i.bytes);
    end
    if (store_q) page_m[store_at_q] <= leave_i.page;
    if (go_q) data_m[go_at_q] <= data_i;
  end

  // When the queue is full and all are reported, told_q is at the oldest one
  // again, one lap on.
  assign report_o = '{valid: page_q[at_t'(told_q)] && data_q[at_t'(told_q)] &&
                             (told_q != {!free_q[STORE_W], free_q[STORE_W-1:0]}),
                      at: rob_m[at_t'(told_q)], done: 1'b1, shut: 1'b0, fail: 1'b0};

  // ---- To the cache ----
  logic        put_valid_q, put_load;
  logic [55:3] put_addr_q;
  logic [7:0]  put_bytes_q;
  logic [63:0] put_data_q;
  assign put_load = !put_valid_q || put_ready_i;
  assign put_o = '{valid: put_valid_q, addr: put_addr_q, bytes: put_bytes_q, data: put_data_q};
  assign next_o = NEXT_W'({page_m[at_t'(next_q)][1:0], offset_m[at_t'(next_q)]});
  assign left_o = left_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      put_valid_q <= 1'b0;
      next_q      <= '0;
      left_q      <= '0;
      free_q      <= '0;
    end else begin
      if (put_load) begin
        put_valid_q <= final_d[at_t'(next_q)];
        if (final_d[at_t'(next_q)]) next_q <= after(next_q);
      end
      if (put_valid_q && put_ready_i) left_q <= after(left_q);
      free_q <= left_q;
    end
  always_ff @(posedge clk_i)
    if (put_load) begin
      put_addr_q  <= {page_m[at_t'(next_q)], offset_m[at_t'(next_q)]};
      put_bytes_q <= bytes_m[at_t'(next_q)];
      put_data_q  <= lanes(size_m[at_t'(next_q)], data_m[at_t'(next_q)]);
    end

`ifndef SYNTHESIS
  // What this block promises (docs/VERIFICATION.md) and what it relies on.
  logic        chk_live_q, chk_flushed_q;
  logic [NEXT_W+2:3] chk_next_q;
  // How many places there are from a to b, which was filled later.
  function automatic int chk_count(input store_t a, input store_t b);
    return int'(b[STORE_W-1:0]) - int'(a[STORE_W-1:0]) + ((a[STORE_W] != b[STORE_W]) ? int'(PLACES) : 0);
  endfunction
  // Place p can belong to a store that is not final.
  function automatic logic chk_open(input store_t p);
    return (chk_count(commit_q, p) >= 0) && (chk_count(free_q, p) >= 0) &&
           (chk_count(free_q, p) < int'(PLACES));
  endfunction
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      chk_live_q    <= 1'b1;
      chk_flushed_q <= 1'b0;
    end else if (chk_live_q) begin
      chk_flushed_q <= flush_i.valid;
      if (put_load) chk_next_q <= next_o;
      if (put_valid_q && (!final_q[at_t'(left_q)] ||
                          (put_addr_q != {page_m[at_t'(left_q)], offset_q[at_t'(left_q)]})))
        $error("slop_ooo_sq: a store goes to the cache before it retired, or out of order");
      if (put_valid_q && (put_addr_q[NEXT_W+2:3] != chk_next_q))
        $error("slop_ooo_sq: a store goes to the cache that next_o has not named");
      if (($countones(final_q) != chk_count(free_q, commit_q)) ||
          (chk_flushed_q && (((known_q | page_q | data_q) & ~final_q) != '0)))
        $error("slop_ooo_sq: a flush removed a store that had retired, or left one that had not");
      for (int l = 0; l < int'(NUM_LANES); l++) begin
        automatic at_t i = at_t'((int'(commit_q[STORE_W-1:0]) + l) % int'(PLACES));
        if (more[l] && ((chk_count(commit_q, told_q) <= l) || !page_q[i] || !data_q[i]))
          $error("slop_ooo_sq: a store retired before it had its page and its data");
      end
      if (!flush_i.valid) begin
        if (search_i.valid && !search_i.is_store) begin
          // From the oldest store to the last one before the load.
          automatic logic any = 1'b0, late = 1'b0;
          automatic at_t  last = '0;
          for (int k = 0; k < chk_count(free_q, search_i.store); k++) begin
            automatic at_t i = at_t'((int'(free_q[STORE_W-1:0]) + k) % int'(PLACES));
            late |= !known_q[i];
            if ((offset_q[i] == search_i.offset[11:3]) && ((bytes_q[i] & search_i.bytes) != '0)) begin
              any = 1'b1;
              last = i;
            end
          end
          if (late) $error("slop_ooo_sq: a load started before an older store");
          else if ((any != |over) ||
                   (any && ((at != last) || (all != ((search_i.bytes & ~bytes_q[last]) == '0)))))
            $error("slop_ooo_sq: a load does not get its bytes from the youngest older store");
        end
        if ((search_i.valid && search_i.is_store && !chk_open(search_i.store)) ||
            (data_go_i.valid && !chk_open(data_go_i.store)))
          $error("slop_ooo_sq: a store in a place that is not free");
        if (store_q && !leave_i.valid) $error("slop_ooo_sq: no answer for a store in M2");
        if (go_q && data_q[go_at_q]) $error("slop_ooo_sq: the data of a store came twice");
      end
    end
`endif
endmodule
`default_nettype wire
