// slop_tlb2, the second level of the TLB: what it finds is what the last walk
// of this page handed in, and there was no SFENCE.VMA for the page since.
//
// One page, any one, is followed: its size, its number, and its address
// space, unless it is global. All these are free and stay the same, so the
// proof holds for every page. The page tables behind it are free, too: a walk
// may hand in anything.
//
// Assumptions, all on inputs. They are what slop_mmu does:
//   - a lookup starts only while nothing else runs, or in place of a walk, and
//     not while busy_o is up;
//   - a page comes in only after a lookup that missed, for the same request;
//   - SFENCE.VMA stops the lookup or the walk; a stopped one hands in nothing;
//   - only a page of level 0 has the Svnapot bit.
`default_nettype none
module fv_tlb2 #(
    parameter int unsigned SETS = 4
) (
    input wire        clk_i,
    input wire        rst_ni,
    input wire        look_i,
    input wire [26:0] look_vpn_i,
    input wire [15:0] look_asid_i,
    input wire        look_write_i,
    input wire        stop_i,
    input wire        put_i,
    input wire [63:0] put_pte_i,
    input wire [1:0]  put_level_i,
    input wire        flush_i,
    input wire        flush_one_i,
    input wire [26:0] flush_vpn_i
);
  localparam int unsigned IW = $clog2(SETS);
  localparam logic [1:0] P4K = 2'd0, P2M = 2'd1, P64K = 2'd2;

  // The page that is followed: registers without a reset that never change.
  logic [1:0]  size;
  logic [26:0] page;
  logic [15:0] asid;
  logic        shared;                     // it is global
  always_ff @(posedge clk_i) {size, page, asid, shared} <= {size, page, asid, shared};
  always_comb m_size: assume (size != 2'd3);
  function automatic logic [26:0] number(input logic [26:0] vpn, input logic [1:0] s);
    return (s == P2M) ? {9'd0, vpn[26:9]} : (s == P64K) ? {4'd0, vpn[26:4]} : vpn;
  endfunction

  logic started = 1'b0;
  always_ff @(posedge clk_i) started <= 1'b1;
  always_comb if (!started) m_reset: assume (!rst_ni);

  // ---- The MMU around it ----
  logic [2:0]  step_q;                     // cycle of the lookup, 0: none
  logic        walk_q;                     // it missed; a walk runs
  logic [26:0] vpn_q;
  logic [15:0] asid_q;
  logic        write_q;
  logic        busy, done, hit, look, stop, put;
  logic [63:0] pte;
  logic [1:0]  level;
  assign stop = stop_i || flush_i;
  assign look = look_i && !stop && !put && !busy && (step_q == 3'd0);
  assign put = put_i && !stop && walk_q;
  always_comb m_napot: assume (!put_pte_i[63] || (put_level_i == 2'd0));
  slop_tlb2 #(.SETS(SETS)) dut (
      .clk_i, .rst_ni, .look_i(look), .look_vpn_i, .busy_o(busy),
      .vpn_i(vpn_q), .asid_i(asid_q), .write_i(write_q),
      .done_o(done), .hit_o(hit), .pte_o(pte), .level_o(level), .stop_i(stop),
      .put_i(put), .put_pte_i, .put_level_i,
      .flush_i, .flush_one_i, .flush_vpn_i);
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      step_q <= 3'd0;
      walk_q <= 1'b0;
    end else begin
      if (look) begin
        vpn_q <= look_vpn_i;
        asid_q <= look_asid_i;
        write_q <= look_write_i;
      end
      step_q <= stop || done ? 3'd0 : look ? 3'd1 : step_q + 3'(step_q != 3'd0);
      walk_q <= !stop && ((done && !hit) || (walk_q && !put && !look));
    end

  // ---- The last page handed in ----
  logic        for_it;                     // the request is for the page
  logic        have_q;
  logic [63:0] last_q;
  logic [1:0]  hit_size, put_size;
  assign for_it = (number(vpn_q, size) == page) && (shared || (asid_q == asid));
  assign hit_size = pte[63] ? P64K : (level == 2'd1) ? P2M : P4K;
  assign put_size = put_pte_i[63] ? P64K : (put_level_i == 2'd1) ? P2M : P4K;
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      have_q <= 1'b0;
    end else if (flush_i && (!flush_one_i || (number(flush_vpn_i, size) == page))) begin
      have_q <= 1'b0;
    end else if (put && for_it && (put_size == size) && (put_level_i != 2'd2) &&
                 (put_pte_i[5] == shared)) begin
      have_q <= 1'b1;
      last_q <= put_pte_i;
    end

  logic fenced_q;                          // SFENCE.VMA for another address since
  always_ff @(posedge clk_i) fenced_q <= rst_ni && !put && (fenced_q || (flush_i && flush_one_i));

  // ---- What must hold ----
  always_comb if (started && rst_ni) begin
    if (hit) begin
      a_answer: assert ((step_q != 3'd0) && done && pte[0] && pte[6] && (level != 2'd2) &&
                        (pte[62:54] == '0));
      a_store:  assert (!write_q || pte[7]);
      if (for_it && (hit_size == size) && (pte[5] == shared))
        a_last: assert (have_q && (pte[53:10] == last_q[53:10]) && (pte[7] == last_q[7]) &&
                        (pte[4:1] == last_q[4:1]));
    end
    if (step_q == 3'd4) a_time: assert (done);
    if ((step_q == 3'd0) && done) a_only_then: assert (1'b0);
  end
  always_comb if (started && rst_ni) begin
    c_hit_4k:    cover (hit && for_it && have_q && (size == P4K) && write_q);
    c_hit_2m:    cover (hit && for_it && have_q && (size == P2M));
    c_hit_64k:   cover (hit && for_it && have_q && (size == P64K));
    c_other:     cover (hit && for_it && have_q && shared && (asid_q != asid));
    c_kept:      cover (hit && for_it && have_q && fenced_q);
    c_no_d:      cover (done && !hit && for_it && have_q && write_q && !last_q[7] && !dut.sweep_q);
  end

  // ---- How it keeps that, for the induction ----
  // The set of the page after the write under way, and which ways of it, and
  // of what a lookup has read, hold the page.
  localparam int unsigned EW = 1 + 2 + (27 - IW) + 16 + 44 + 6;
  logic [IW-1:0]  set;
  logic [3:0][EW-1:0] now;
  logic [3:0]     now_it, read_it, out_it;
  logic           now_right;
  logic [EW-1:0]  want;                    // an entry for the last page
  assign set = page[IW-1:0];
  assign want = {1'b1, size, page[26:IW], asid, last_q[53:10], last_q[7], last_q[5],
                 last_q[4], last_q[3], last_q[2], last_q[1]};
  function automatic logic is_it(input logic [EW-1:0] e);
    return e[EW-1] && (e[EW-2-:2] == size) && (e[EW-4-:27-IW] == page[26:IW]) &&
           (e[4] == shared) && (shared || (e[65:50] == asid));
  endfunction
  // (The address space of a global page is the one that brought it in.)
  function automatic logic right(input logic [EW-1:0] e);
    return (e[EW-1:66] == want[EW-1:66]) && (e[49:0] == want[49:0]);
  endfunction
  for (genvar w = 0; w < 4; w++) begin : g_way
    assign now[w] = (dut.we_q[w] && (dut.set_q == set)) ? dut.entry_q : dut.g_way[w].ram[set];
    assign now_it[w] = is_it(now[w]);
    assign read_it[w] = is_it(dut.g_way[w].read_q);
    assign out_it[w] = is_it(dut.out_q[w]);
  end
  always_comb begin
    now_right = 1'b1;
    for (int w = 0; w < 4; w++) now_right &= !now_it[w] || right(now[w]);
  end
  logic [3:0] read_same, out_same;
  for (genvar w = 0; w < 4; w++) begin : g_same
    assign read_same[w] = (read_it[w] == now_it[w]) && (!now_it[w] || (dut.g_way[w].read_q == now[w]));
    assign out_same[w] = (out_it[w] == now_it[w]) && (!now_it[w] || (dut.out_q[w] == now[w]));
  end
  // Any entry of the size to be compared that a lookup has read is still in
  // its set, unless the write under way changes it.
  logic [1:0]  size_out, size_read;        // compared now, in the next cycle
  logic [26:0] page_out;
  logic [IW-1:0] set_out, set_read;
  logic [3:0]  out_live, read_live;
  assign size_out = (step_q == 3'd2) ? P4K : (step_q == 3'd3) ? P2M : P64K;
  assign size_read = (step_q == 3'd1) ? P4K : (step_q == 3'd2) ? P2M : P64K;
  assign page_out = number(vpn_q, size_out);
  assign set_out = IW'(page_out);
  assign set_read = IW'(number(vpn_q, size_read));
  for (genvar w = 0; w < 4; w++) begin : g_live
    logic [EW-1:0] at_out, at_read, e_out, e_read;
    assign at_out = (dut.we_q[w] && (dut.set_q == set_out)) ? dut.entry_q :
                    dut.g_way[w].ram[set_out];
    assign at_read = (dut.we_q[w] && (dut.set_q == set_read)) ? dut.entry_q :
                     dut.g_way[w].ram[set_read];
    assign e_out = dut.out_q[w];
    assign e_read = dut.g_way[w].read_q;
    assign out_live[w] = !(e_out[EW-1] && (e_out[EW-2-:2] == size_out)) || (at_out == e_out);
    assign read_live[w] = !(e_read[EW-1] && (e_read[EW-2-:2] == size_read)) || (at_read == e_read);
    // All four comparisons must select the same ways in the same cycle
    // as comparing the registered RAM output against the live request.
    logic expected;
    assign expected = dut.on_q && (step_q >= 3'd2) && e_out[EW-1] &&
                      (e_out[EW-2-:2] == size_out) && (e_out[EW-4-:27-IW] == page_out[26:IW]) &&
                      (e_out[4] || (e_out[65:50] == asid_q));
    always_comb if (started && rst_ni) begin
      h_match: assert (dut.match[w] == expected);
      h_fits: assert (dut.fits[w] == (expected && (e_out[5] || !write_q)));
    end
  end
  // Sets that are still to be cleared: what they hold does not count.
  logic to_clear;
  logic [2:0] at;                          // step in which this size is compared
  assign to_clear = (dut.sweep_q && (set > dut.set_q)) ||
                    ((dut.clear_q == 2'd2) && (set == IW'(number(dut.clear_vpn_q, P2M)))) ||
                    ((dut.clear_q != 2'd0) && (set == IW'(number(dut.clear_vpn_q, P64K))));
  assign at = (size == P4K) ? 3'd2 : (size == P2M) ? 3'd3 : 3'd4;
  always_comb if (started && rst_ni) begin
    h_step:   assert ((dut.step_q == step_q) && (step_q <= 3'd4) && !(walk_q && (step_q != 3'd0)));
    h_clear:  assert ((dut.clear_q != 2'd3) && ((dut.clear_q == 2'd0) || !dut.sweep_q));
    h_writes: assert (!(dut.sweep_q || (dut.clear_q != 2'd0)) ||
                      ((dut.we_q == '1) && !dut.entry_q[EW-1]));
    if ((step_q != 3'd0) || walk_q) begin
      h_on:     assert (!(dut.on_q && dut.sweep_q) && (dut.clear_q == 2'd0));
      h_writes2: assert (dut.sweep_q || (dut.we_q == 4'd0) || !dut.entry_q[EW-1]);
    end
    if (((step_q == 3'd1) || (step_q == 3'd2)) && !dut.sweep_q)
      h_first: assert (dut.we_q == 4'd0);
    if (step_q >= 3'd2) h_number: assert (dut.page_set_q == set_out);
    if (step_q >= 3'd2) h_size: assert (dut.size_q == size_out);
    if (!to_clear) h_last: assert ((now_it == 4'd0) || (have_q && now_right));
    if (!to_clear) h_once: assert ((now_it & (now_it - 4'd1)) == 4'd0);
    if (for_it && dut.on_q) begin
      if (step_q == at - 3'd1) h_read: assert (&read_same);
      if (step_q == at)        h_out:  assert (&out_same);
      if ((step_q > at) || walk_q) h_gone: assert (now_it == 4'd0);
    end
    if (dut.on_q && (step_q >= 3'd2)) h_out_live: assert (&out_live);
    if (dut.on_q && (step_q >= 3'd1) && (step_q <= 3'd3)) h_read_live: assert (&read_live);
    // Nothing comes in while all sets are being cleared, and only one page
    // after a lookup that started then.
    if (!to_clear && dut.sweep_q) h_empty: assert (now_it == 4'd0);
    if (!dut.sweep_q && !dut.on_q && ((step_q != 3'd0) || walk_q))
      h_still_empty: assert (now_it == 4'd0);
  end
endmodule
`default_nettype wire
