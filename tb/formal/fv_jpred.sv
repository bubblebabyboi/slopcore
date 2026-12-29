// slop_jpred with ANY_ORDER = 1, as the out-of-order core uses it (#400). The question is
// not whether its guesses are right, but whose they are. Some address and some privilege
// level are picked, any of them:
//   - if this level has not itself used the address since satp was last written, by a
//     return address or by the target of an indirect jump, then no return and no
//     indirect jump of this level is guessed to go there, whatever the other levels do
//     with it, and whatever the RAMs held before the reset.
//
// Assumptions, all on inputs. Each but the second is looser than what the core does
// (docs/OOO_DESIGN.md: resolve_t, commit_t, flush_t):
//   - fetch hands over at most one branch or JALR per cycle, none while all numbers are
//     in use, at most one call or one return, and nothing during a redirect
//   - at most 60 calls are on their way, for they are counted modulo 64. (The core can hold
//     a few more, if it holds next to nothing else.)
//   - one of those on their way turns out wrong, or the oldest one commits; what commits
//     is what fetch gave, in this order. Only one that turned out wrong is learned
//   - another level, or a write to satp, comes with a trap, and nothing is handed over,
//     turns out wrong or commits in the cycle behind it
`default_nettype none
module fv_jpred #(
    parameter int unsigned IW = 2,
    parameter int unsigned BRANCHES = 4,
    localparam int unsigned BW = $clog2(BRANCHES)
) (
    input wire          clk_i,
    input wire          rst_ni,
    input wire [18:1]   pc_i,
    input wire [38:1]   after_i,
    input wire [38:1]   ex_to_i,
    input wire          jump_i, call_i, ret_i, ind_i, give_i,
    input wire          wrong_i, ex_jump_i,
    input wire [BW-1:0] at_i,              // of this one, 0 is the oldest
    input wire          commit_i, commit_wrong_i,
    input wire [1:0]    calls_i,
    input wire          trap_i, satp_i,
    input wire [1:0]    priv_i,
    input wire [38:1]   some_to_i,         // picked during the reset
    input wire [1:0]    some_level_i
);
  typedef logic [BW:0] few_t;
  typedef logic [5:0] calls_t;             // calls, modulo 64

  logic started = 1'b0;
  always_ff @(posedge clk_i) started <= 1'b1;
  logic [38:1] the_to;
  logic [1:0]  the_level;
  always_ff @(posedge clk_i) if (!rst_ni) {the_to, the_level} <= {some_to_i, some_level_i};
  always_comb begin
    if (!started) m_reset: assume (!rst_ni);
    m_level: assume (some_level_i != 2'd2);
  end

  // ---- The core around it: a queue of branches and JALR, oldest first ----
  few_t                  count_q;          // on their way
  logic [BW-1:0]         first_q;          // number of the oldest one
  calls_t                given_q;          // calls that fetch has given,
  calls_t                old_q;            // and that have committed
  calls_t [BRANCHES-1:0] calls_q;          // by number: given up to this one, with it
  logic [BRANCHES-1:0]   is_call_q;        // it is one itself
  logic                  found_q;          // one of them turned out wrong
  logic [1:0]            level_q;          // in the last cycle
  logic                  trap_q, satp_q;   // there
  logic                  used_q;           // the level has used the address since satp was written

  logic   fresh, trap, wrong, redirect, call, ret, ind, jump, give, commit, learns;
  few_t   left;
  logic [1:0]    calls;
  logic [BW-1:0] second, wrong_no;
  calls_t limit, room;
  always_comb begin
    m_priv:  assume ((priv_i != 2'd2) && (trap_q || (priv_i == level_q)));
    m_satp:  assume (trap || !satp_i);
  end
  assign fresh = satp_q || (priv_i != level_q);
  assign trap = trap_i;
  assign wrong = wrong_i && !trap && !fresh && ({1'b0, at_i} < count_q);
  assign wrong_no = first_q + at_i;
  assign redirect = trap || wrong;
  assign give = give_i && !redirect && !fresh && !count_q[BW];
  assign call = call_i && !redirect && !fresh && (calls_t'(given_q - old_q) < 6'd60);
  assign ret = ret_i && !redirect && !fresh && !call_i && give;
  assign ind = ind_i && !redirect && !fresh && !ret_i && give;
  assign jump = jump_i && !redirect && !fresh;
  // What commits. Lane 0 is before lane 1.
  assign second = first_q + BW'(1);
  assign commit = commit_i && !trap && !fresh && (count_q != '0) && !(wrong && (at_i == '0)) &&
                  (calls_t'(calls_q[first_q] - old_q) == 6'(calls_i[0]) + 6'(is_call_q[first_q]));
  assign left = count_q - few_t'(commit);
  always_comb begin
    // Direct calls up to the next branch or JALR that has not committed
    limit = given_q;
    if (left != '0) limit = commit ? calls_q[second] - 6'(is_call_q[second]) : calls_q[first_q] - 6'(is_call_q[first_q]);
    room = limit - (commit ? calls_q[first_q] : old_q);
    calls[0] = commit ? calls_i[0] : calls_i[0] && (room != '0) && !trap && !fresh;
    calls[1] = calls_i[1] && !trap && !fresh && !(wrong && commit) && (room > 6'(calls[0] && !commit));
  end
  assign learns = commit && commit_wrong_i && found_q;

  logic          known, ret_known;
  logic [38:1]   to, ret_to;
  slop_jpred #(.IW(IW), .ANY_ORDER(1'b1), .BRANCHES(BRANCHES)) dut (
    .clk_i, .rst_ni, .pc_i, .jump_i(jump), .call_i(call), .after_i, .ret_i(ret), .ind_i(ind),
    .ret_known_o(ret_known), .ret_o(ret_to), .known_o(known), .to_o(to), .busy_o(),
    .ex_jump_i, .ex_to_i, .done_i(1'b0), .ex_call_i(1'b0), .ex_ret_i(1'b0), .ex_ind_i(1'b0),
    .ex_guessed_i(1'b0), .ex_wrong_i(1'b0), .mem_go_i(1'b0),
    .give_i(give), .no_i(first_q + BW'(count_q)), .wrong_no_i(wrong_no),
    .none_i(count_q == '0), .oldest_i(first_q), .commit_i(commit), .commit_wrong_i(learns), .calls_i(calls),
    .redirect_i(redirect), .trap_i(trap), .priv_i, .satp_i);

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      {count_q, first_q, given_q, old_q, is_call_q, found_q, trap_q, satp_q, used_q} <= '0;
      level_q <= 2'd3;
    end else begin
      level_q <= priv_i;
      trap_q <= trap;
      satp_q <= satp_i;
      old_q <= (commit ? calls_q[first_q] : old_q) + 6'(calls[1]) + 6'(calls[0] && !commit);
      first_q <= first_q + BW'(commit);
      count_q <= trap ? '0 : wrong ? few_t'(at_i) + few_t'(1) - few_t'(commit) : left + few_t'(give);
      if (trap) given_q <= old_q;
      else if (wrong) given_q <= calls_q[wrong_no];
      else given_q <= given_q + 6'(call);
      if (give) begin
        calls_q[first_q + BW'(count_q)] <= given_q + 6'(call && ind);
        is_call_q[first_q + BW'(count_q)] <= call && ind;
      end
      found_q <= !trap && (found_q || wrong);
      if (satp_q) used_q <= 1'b0;
      else if ((priv_i == the_level) && ((call && (after_i == the_to)) || (wrong && (ex_to_i == the_to)))) used_q <= 1'b1;
    end

  // ---- Promises ----
  logic mine;                              // the level runs, and has not used the address
  assign mine = (priv_i == the_level) && !fresh && !used_q;
  always_comb if (rst_ni) begin
    a_jump:   assert (!(mine && known && (to == the_to)));
    a_return: assert (!(mine && ret_known && (ret_to == the_to)));
  end

  // ---- Situations ----
  // Somebody else has used the address, and the level gets as far as a guess.
  logic theirs_q, call_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {theirs_q, call_q} <= '0;
    else begin
      if ((level_q != the_level) && dut.g_tables.learn_q && !dut.g_tables.clears && (dut.g_tables.learn_to_q == the_to)) theirs_q <= 1'b1;
      if ((priv_i != the_level) && call && (after_i == the_to)) call_q <= 1'b1;
    end
  always_comb if (rst_ni) begin
    c_jump:   cover (mine && theirs_q && known);
    c_return: cover (mine && call_q && ret_known);
    c_empty:  cover (mine && call_q && !ret_known);
    c_same:   cover ((priv_i == the_level) && !fresh && used_q && known && (to == the_to));
    c_back:   cover ((priv_i == the_level) && !fresh && used_q && ret_known && (ret_to == the_to) && call_q);
    c_full:   cover (count_q[BW]);
  end

  // ---- Facts about the inside, for the induction ----
  // Which places of the ring were written since the level changed or satp was written
  logic [31:0] wrote_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) wrote_q <= '0;
    else if (fresh) wrote_q <= '0;
    else if (call) wrote_q[given_q[4:0]] <= 1'b1;
  calls_t from_moved, waiting;             // from the first call that has not moved
  logic [BRANCHES-1:0] order, ring_ok;
  logic [31:0] wrote, good, below;
  assign from_moved = given_q - dut.g_any_order.moved_q;
  assign waiting = old_q - dut.g_any_order.moved_q;
  for (genvar i = 0; i < BRANCHES; i++) begin : g_queue      // in the order of the program
    logic [BW-1:0] no;
    calls_t        prior, here, newest, next;
    logic          in_ring;
    logic [2:0]    top;
    assign {in_ring, newest, top, next} = dut.g_any_order.behind_ram[no];
    assign no = first_q + BW'(i);
    assign prior = ((i == 0) ? old_q : calls_q[BW'(no - 1)]) - dut.g_any_order.moved_q;
    assign here = calls_q[no] - dut.g_any_order.moved_q;
    assign order[i] = (few_t'(i) >= count_q) ||
        ((prior <= here) && (here <= from_moved) && (!is_call_q[no] || (prior < here)) &&
         (next == calls_q[no]));
    assign ring_ok[i] = (few_t'(i) >= count_q) || !in_ring || wrote_q[newest[4:0]];
  end
  for (genvar r = 0; r < 32; r++) begin : g_ring
    logic [2:0]  place;
    logic [38:1] to;
    logic        in_ring;
    calls_t      no;
    assign {place, to} = dut.g_any_order.ring_ram[r];
    assign {in_ring, no} = dut.g_any_order.below_ram[r];
    assign wrote[r] = wrote_q[r] || ({1'b0, 5'(5'(r) - dut.g_any_order.moved_q[4:0])} >= from_moved);
    assign good[r] = !wrote_q[r] || used_q || (level_q != the_level) || (to != the_to);
    assign below[r] = !wrote_q[r] || !in_ring || wrote_q[no[4:0]];
  end
  logic [7:0] kept;                        // the stack of the level
  for (genvar p = 0; p < 8; p++) begin : g_stack
    logic [4:0] at;
    assign at = {the_level, 3'(p)};
    assign kept[p] = used_q || (dut.stack_ram[at] != the_to) ||
        !(dut.there_q[at] || (dut.put_q && dut.put_there_q && (dut.place_q == at)));
  end
  logic [2:0] rows, read;                  // what the tables hold, and what was read
  for (genvar t = 0; t < 3; t++) begin : g_tables
    logic [2**IW-1:0] ok;
    for (genvar r = 0; r < 2 ** IW; r++) begin : g_rows
      logic [1:0]  level;                  // entry_t of the tables, a vector in its RAM
      logic [3:0]  writes;
      logic [7:0]  tag;
      logic [38:1] to;
      assign {level, writes, tag, to} = dut.g_tables.g_table[t].entry_ram[r];
      assign ok[r] = dut.g_tables.clears ?
          ((IW + 1)'(r) >= dut.g_tables.row_q) || (level == 2'd2) :
          (level == 2'd2) ||
          ((writes <= dut.g_tables.writes_q) &&
           (used_q || (to != the_to) ||
            ({level, writes} != {the_level, dut.g_tables.writes_q})));
    end
    assign rows[t] = &ok;
    assign read[t] = !dut.g_tables.comp_q || dut.g_tables.blind_q ||
        (dut.g_tables.g_table[t].entry_q.owner.level == 2'd2) ||
        ((dut.g_tables.g_table[t].entry_q.owner.writes <= dut.g_tables.writes_q) &&
         (used_q || (dut.g_tables.g_table[t].entry_q.to != the_to) ||
          (dut.g_tables.g_table[t].entry_q.owner != {the_level, dut.g_tables.writes_q})));
  end
  always_comb if (rst_ni) begin
    h_level:  assert ((the_level != 2'd2) && (dut.level_q == level_q) && (dut.satp_q == satp_q) && (level_q != 2'd2) && (trap_q || !satp_q));
    h_count:  assert ((count_q <= few_t'(BRANCHES)) && (!trap_q || ((count_q == '0) && (given_q == old_q) && !found_q)));
    h_calls:  assert ((dut.g_any_order.ret_q.next == given_q) && (dut.g_any_order.old_q.next == old_q) &&
                      (waiting <= from_moved) && (from_moved <= 6'd60) && (calls_t'(given_q - old_q) <= 6'd60));
    h_order:  assert (&order);
    h_wrote:  assert (&wrote);
    h_ring:   assert (&good);
    h_newest: assert ((&ring_ok) && (&below) &&
                      (!dut.g_any_order.ret_q.newest.in_ring || wrote_q[dut.g_any_order.ret_q.newest.no[4:0]]) &&
                      (!dut.g_any_order.old_q.newest.in_ring || wrote_q[dut.g_any_order.old_q.newest.no[4:0]]));
    h_stack:  assert (&kept);
    h_rows:   assert (dut.g_tables.row_q <= (IW + 1)'(2 ** IW));
    h_tables: assert (&rows);
    h_read:   assert (&read);
    h_known:  assert (!dut.known_o || used_q || (level_q != the_level) || (to != the_to));
    h_after:  assert (!trap_q || (!dut.known_o && !dut.g_tables.learn_q && dut.start_q));
    h_learn:  assert (!(found_q || dut.g_tables.learn_q) || used_q || (level_q != the_level) ||
                      (dut.g_tables.learn_to_q != the_to));
  end
endmodule
`default_nettype wire
