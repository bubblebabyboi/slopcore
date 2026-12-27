// Reorder buffer of the planned out-of-order core (#188): one place for every
// instruction between rename and commit, filled and emptied in program order.
// It holds only what has become of each; the results are in the registers.
//
//   done    the result is there, or there is nothing to do
//   open    it can still fail: loads, stores, branches and all that runs at
//           the head but is not safe, until a report shuts it
//   failed  it did fail. It stays open, so nothing behind it starts at the head
//
//   the oldest one is        then, one cycle later
//   done and not open        commit_o, and the next ones with it that are, too.
//                            But only one f register and one branch per cycle
//   done and failed          commit_o alone, flush_o
//   failed and not done      flush_o
//
//   uop_i       a group in program order, in the next places, a cycle after
//               its rename
//   report_i    lanes, load pipe, store queue, head. Each instruction is done
//               once, and each that can fail is shut or failed once, in any
//               order, but not done after it failed. For the others shut says
//               nothing: it may come with their result or not
//   progress_o  in every cycle what held in the cycle before
//
// After a flush the next instruction gets the place that progress_o.oldest
// shows in the cycle after it. What the inputs say in the cycle of a flush
// does not count.
`default_nettype none
module slop_ooo_rob
  import slop_ooo_pkg::*;
#(
    parameter int unsigned PLACES = WINDOW   // even. Fewer in tests and proofs
) (
    input  wire                           clk_i,
    input  wire                           rst_ni,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire uop_t    [NUM_LANES-1:0]  uop_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire report_t [NUM_LANES+2:0]  report_i,
    input  wire head_runs_t               head_runs_i,
    input  wire head_next_t               head_next_i,
    output commit_t      [NUM_LANES-1:0]  commit_o,
    output flush_t                        flush_o,
    output progress_t                     progress_o
);
  localparam int unsigned W = $clog2(PLACES);
  localparam int unsigned BANK_BITS = $clog2(NUM_LANES);
  localparam int unsigned ROWS = PLACES >> BANK_BITS;
  localparam int unsigned ROW_W = $clog2(ROWS);
  typedef logic [W-1:0]         at_t;       // a place without its lap
  typedef logic [BANK_BITS-1:0] in_bank_t;
  typedef struct packed {
    commit_t     commit;                    // but valid
    logic        at_head;
    logic [63:0] pc;
  } entry_t;                                // what stays the same from rename to commit

  // The place behind p. Not "+": Yosys would take a carry chain for it.
  function automatic rob_t after(input rob_t p);
    logic carry;
    carry = 1'b1;
    for (int i = 0; i <= int'(ROB_W); i++) begin
      after[i] = p[i] ^ carry;
      carry &= p[i];
    end
    if (p[ROB_W-1:0] == ROB_W'(PLACES - 1)) after = {!p[ROB_W], ROB_W'(0)};
  endfunction
  // The oldest of some places if `from` is the oldest of all, and if there is
  // one: from there on they have its lap, below the other one.
  function automatic logic [ROB_W+1:0] oldest_of(input logic [PLACES-1:0] v, input rob_t from);
    logic any, any_on;
    at_t  below, on;
    any = 1'b0;
    any_on = 1'b0;
    below = '0;
    on = '0;
    for (int i = int'(PLACES) - 1; i >= 0; i--)
      if (v[i]) begin
        any = 1'b1;
        below = at_t'(i);
        if (at_t'(i) >= at_t'(from)) begin
          any_on = 1'b1;
          on = at_t'(i);
        end
      end
    return {any, from[ROB_W] ^ !any_on, ROB_W'(any_on ? on : below)};
  endfunction

  logic [PLACES-1:0]    done_q, open_q, failed_q;
  rob_t                 head_q;             // the oldest place, or the next free one
  rob_t [NUM_LANES:0]   at;                 // from there on
  always_comb begin
    rob_t p;
    p = head_q;
    for (int l = 0; l <= int'(NUM_LANES); l++) begin
      at[l] = p;
      p = after(p);
    end
  end

  // ---- What enters ----
  logic   [NUM_LANES-1:0] in_done, in_open;
  entry_t [NUM_LANES-1:0] in;
  always_comb
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      in_done[l] = uop_i[l].d.unit == U_NONE;
      in_open[l] = (uop_i[l].d.unit inside {U_BRANCH, U_LOAD, U_STORE, U_HEAD, U_STOP}) && !uop_i[l].d.safe;
      in[l].commit = '{valid: 1'b0, writes: uop_i[l].d.writes, fpd: uop_i[l].d.fpd,
                       rd: uop_i[l].d.rd, is_store: uop_i[l].d.unit == U_STORE,
                       is_branch: uop_i[l].d.unit == U_BRANCH, is_load: uop_i[l].d.unit == U_LOAD,
                       is_call: (uop_i[l].d.insn[6:0] == 7'b1101111) &&
                                (uop_i[l].d.rd inside {5'd1, 5'd5})};
      in[l].at_head = uop_i[l].d.unit inside {U_HEAD, U_STOP};
      in[l].pc = uop_i[l].d.pc;
    end

  // Places next to each other are in different banks.
  entry_t [NUM_LANES-1:0]      out;         // of the oldest places
  entry_t [2**BANK_BITS-1:0]   out_bank;
  for (genvar b = 0; b < 2 ** BANK_BITS; b++) begin : g_bank
    (* ram_style = "distributed" *) entry_t ram_q [0:ROWS-1];
    logic             we;
    logic [ROW_W-1:0] waddr, raddr;
    entry_t           wdata;
    always_comb begin
      we = 1'b0;
      waddr = '0;
      wdata = '0;
      raddr = '0;
      for (int l = 0; l < int'(NUM_LANES); l++) begin
        if (uop_i[l].d.valid && (in_bank_t'(uop_i[l].rob) == in_bank_t'(b))) begin
          we = 1'b1;
          waddr |= ROW_W'(uop_i[l].rob >> BANK_BITS);
          wdata |= in[l];
        end
        if (in_bank_t'(at[l]) == in_bank_t'(b)) raddr |= ROW_W'(at[l] >> BANK_BITS);
      end
    end
    always_ff @(posedge clk_i) if (we) ram_q[waddr] <= wdata;
    assign out_bank[b] = ram_q[raddr];
  end
  always_comb for (int l = 0; l < int'(NUM_LANES); l++) out[l] = out_bank[in_bank_t'(at[l])];

  // ---- What leaves ----
  logic [NUM_LANES-1:0] go;
  logic                 fail;               // the oldest one has failed
  always_comb begin
    logic more, writes_f, branch;           // the next one may go, too; what those before it are
    fail = failed_q[at_t'(head_q)] && !flush_o.valid;
    more = !flush_o.valid;
    writes_f = 1'b0;
    branch = 1'b0;
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      more = more && done_q[at_t'(at[l])] && (!open_q[at_t'(at[l])] || (fail && (l == 0))) &&
             !(writes_f && out[l].commit.writes && out[l].commit.fpd) &&
             !(branch && out[l].commit.is_branch);
      go[l] = more;
      if (fail) more = 1'b0;
      writes_f |= out[l].commit.writes && out[l].commit.fpd;
      branch |= out[l].commit.is_branch;
    end
  end

  // ---- Who can still fail ----
  // A group that enters in this cycle counts at once: one of its lanes may ask
  // about another in the next cycle.
  progress_t         progress_d;
  logic [PLACES-1:0] others;                // open, without the one that runs at the head
  always_comb begin
    logic any_new;
    rob_t is_new;
    any_new = 1'b0;
    is_new = '0;
    for (int l = int'(NUM_LANES) - 1; l >= 0; l--)
      if (uop_i[l].d.valid && in_open[l]) begin
        any_new = 1'b1;
        is_new = uop_i[l].rob;
      end
    for (int i = 0; i < int'(PLACES); i++)
      others[i] = open_q[i] && !(head_runs_i.valid && (at_t'(head_runs_i.rob) == at_t'(i)));
    {progress_d.any_open, progress_d.open} = oldest_of(open_q, head_q);
    {progress_d.any_other, progress_d.other} = oldest_of(others, head_q);
    if (!progress_d.any_open) {progress_d.any_open, progress_d.open} = {any_new, is_new};
    if (!progress_d.any_other) {progress_d.any_other, progress_d.other} = {any_new, is_new};
    if (flush_o.valid) begin
      progress_d.any_open = 1'b0;
      progress_d.any_other = 1'b0;
    end
    progress_d.oldest = head_q;
  end

  // ---- State ----
  logic [PLACES-1:0] done_d, open_d, failed_d;
  always_comb begin
    done_d = done_q;
    open_d = open_q;
    failed_d = failed_q;
    for (int i = 0; i < int'(PLACES); i++) begin
      rob_t left;
      for (int k = 0; k < int'(NUM_LANES) + 3; k++)
        if (report_i[k].valid && (at_t'(report_i[k].at) == at_t'(i))) begin
          done_d[i] |= report_i[k].done;
          open_d[i] &= !report_i[k].shut;
          failed_d[i] |= report_i[k].fail;
        end
      // Those of commit_o are not open. The next one here comes later.
      left = progress_o.oldest;
      for (int l = 0; l < int'(NUM_LANES); l++) begin
        if (commit_o[l].valid && (at_t'(left) == at_t'(i))) done_d[i] = 1'b0;
        left = after(left);
        if (uop_i[l].d.valid && (at_t'(uop_i[l].rob) == at_t'(i))) begin
          done_d[i] = in_done[l];
          open_d[i] = in_open[l];
        end
      end
    end
    if (flush_o.valid) begin
      done_d = '0;
      open_d = '0;
      failed_d = '0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      done_q     <= '0;
      open_q     <= '0;
      failed_q   <= '0;
      head_q     <= '0;
      commit_o   <= '0;
      flush_o    <= '0;
      progress_o <= '0;
    end else begin
      done_q     <= done_d;
      open_q     <= open_d;
      failed_q   <= failed_d;
      progress_o <= progress_d;
      for (int l = 0; l < int'(NUM_LANES); l++) begin
        commit_o[l]       <= out[l].commit;
        commit_o[l].valid <= go[l];
        if (go[l]) head_q <= at[l+1];
      end
      // A branch steered fetch long ago. The head knows where to go on after
      // its own; a load or store is done again.
      flush_o.valid   <= fail;
      flush_o.steer   <= !out[0].commit.is_branch;
      flush_o.pc      <= out[0].at_head ? head_next_i.pc : out[0].pc;
      flush_o.to_head <= !out[0].at_head || head_next_i.to_head;
    end

`ifndef SYNTHESIS
  // What this block promises (docs/VERIFICATION.md) and what it relies on.
  rob_t        chk_first_q;       // the oldest place that was not on commit_o before this cycle
  rob_t        chk_next_q;        // the place behind the last one that was filled
  rob_t        chk_told_q;        // progress_o.oldest when the group in uop_i was renamed
  head_runs_t  chk_ran_q;         // head_runs_i when progress_o was found out
  logic [PLACES-1:0] chk_could_q; // it could fail when it came in
  int unsigned chk_quiet_q;       // cycles without a commit
  logic        chk_live_q;
  // How many places there are from a to b, which was filled later.
  function automatic int unsigned chk_count(input rob_t a, input rob_t b);
    return 32'(b[ROB_W-1:0]) - 32'(a[ROB_W-1:0]) + ((a[ROB_W] != b[ROB_W]) ? PLACES : 0);
  endfunction
  // Place i with its lap.
  function automatic rob_t chk_place(input at_t i);
    return {chk_first_q[ROB_W] ^ (i < at_t'(chk_first_q)), ROB_W'(i)};
  endfunction
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      chk_live_q  <= 1'b1;
      chk_first_q <= '0;
      chk_next_q  <= '0;
      chk_told_q  <= '0;
      chk_ran_q   <= '0;
      chk_could_q <= '0;
      chk_quiet_q <= 0;
    end else if (chk_live_q) begin
      automatic rob_t              first = chk_first_q, next = chk_next_q;
      automatic logic [PLACES-1:0] done = done_q, shut = ~open_q;
      automatic logic              failed = 1'b0, writes_f = 1'b0, branch = 1'b0;

      // Only what is in the window leaves, in order, done, and nothing with or
      // behind a failed one.
      for (int l = 0; l < int'(NUM_LANES); l++)
        if (commit_o[l].valid) begin
          automatic at_t i = at_t'(first);
          if ((first == next) || failed || !done_q[i] ||
              (open_q[i] && !(failed_q[i] && flush_o.valid)))
            $error("slop_ooo_rob: something retired that is not done, or behind a failed one");
          if ((writes_f && commit_o[l].writes && commit_o[l].fpd) ||
              (branch && commit_o[l].is_branch))
            $error("slop_ooo_rob: two that write an f register, or two branches, retired together");
          failed |= failed_q[i];
          writes_f |= commit_o[l].writes && commit_o[l].fpd;
          branch |= commit_o[l].is_branch;
          first = after(first);
        end
      if (flush_o.valid && !failed_q[at_t'(chk_first_q)])
        $error("slop_ooo_rob: a flush, but the oldest instruction did not fail");
      if (progress_o.oldest != chk_first_q)
        $error("slop_ooo_rob: progress_o.oldest gives a place free too early or too late");
      if (chk_quiet_q == 100_000) $error("slop_ooo_rob: nothing has retired for 100,000 cycles");

      if (!flush_o.valid) begin
        // Nobody is told that nothing older can fail while something can.
        for (int i = 0; i < int'(PLACES); i++)
          if (open_q[i]) begin
            if (!progress_o.any_open || rob_before(chk_place(at_t'(i)), progress_o.open))
              $error("slop_ooo_rob: progress_o.open hides an instruction that can still fail");
            if ((!progress_o.any_other || rob_before(chk_place(at_t'(i)), progress_o.other)) &&
                !(chk_ran_q.valid && (at_t'(chk_ran_q.rob) == at_t'(i))))
              $error("slop_ooo_rob: progress_o.other hides an instruction that can still fail");
          end
        // A report is about an instruction in its place, and new.
        for (int k = 0; k < int'(NUM_LANES) + 3; k++)
          if (report_i[k].valid) begin
            automatic at_t i = at_t'(report_i[k].at);
            if ((chk_count(chk_first_q, chk_place(i)) >= chk_count(chk_first_q, chk_next_q)) ||
                failed_q[i] || (report_i[k].done && done[i]) ||
                (((report_i[k].shut && chk_could_q[i]) || report_i[k].fail) && shut[i]) ||
                (report_i[k].shut && report_i[k].fail))
              $error("slop_ooo_rob: a report about nothing, or a second one");
            done[i] |= report_i[k].done;
            shut[i] |= report_i[k].shut || report_i[k].fail;
          end
        // A group fills the next places, and rename was told that they are free.
        for (int l = 0; l < int'(NUM_LANES); l++)
          if (uop_i[l].d.valid) begin
            if (uop_i[l].d.safe && (uop_i[l].d.unit != U_HEAD))
              $error("slop_ooo_rob: only what runs at the head is called safe");
            if ((uop_i[l].rob != next) || (chk_count(chk_told_q, next) >= PLACES))
              $error("slop_ooo_rob: an instruction in a wrong place, or in one that is not free");
            chk_could_q[at_t'(next)] <= in_open[l];
            next = after(next);
          end
      end
      chk_first_q <= first;
      chk_next_q  <= flush_o.valid ? first : next;
      chk_told_q  <= progress_o.oldest;
      chk_ran_q   <= head_runs_i;
      chk_quiet_q <= commit_o[0].valid ? 0 : chk_quiet_q + 1;
    end
`endif
endmodule
`default_nettype wire
