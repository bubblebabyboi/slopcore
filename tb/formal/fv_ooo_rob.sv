// slop_ooo_rob: instructions retire in program order, each once, only when
// they are done, and nothing with or behind one that failed; one flush, a
// cycle after a failed one was the oldest; nobody is told that nothing older
// can fail while something can; and a place is free only after the cycle in
// which its instruction retired. None of this comes late, either.
//
// The reference is a ring of its own: first_q is the oldest instruction that
// has not been seen on commit_o, count_q says how many there are, and is_*
// what is known about each place, from the inputs alone. A retired one leaves
// the ring at the end of the cycle in which it is on commit_o. What goes in
// and comes out unchanged (rd, PC, ...) is checked for one place, any one,
// chosen freely during the first reset.
//
// Assumptions, all on inputs and built in by gating them, but not in the
// cycle of a flush: then the inputs say anything at all.
//   - a group fills the next places, as many as progress_o.oldest left free in
//     the cycle before
//   - a report is about an instruction that came in before this cycle. Each
//     instruction is done once, and not after it failed. It fails only while
//     it can, once, and is not shut with that or later. Else shut comes at any
//     time and as often as it likes, also for what never could fail
//   - what runs at the head came in before this cycle, too
`default_nettype none
module fv_ooo_rob
  import slop_ooo_pkg::*;
#(
    parameter int unsigned PLACES = 8
) (
    input wire                          clk_i,
    input wire                          rst_ni,
    input wire uop_t    [NUM_LANES-1:0] uop_i,
    input wire report_t [NUM_LANES+2:0] report_i,
    input wire head_runs_t              head_runs_i,
    input wire head_next_t              head_next_i,
    input wire [$clog2(PLACES)-1:0]     watch_i,
    input wire [$clog2(PLACES)-1:0]     asks_i,      // whoever wants to know in this cycle
    input wire [$clog2(PLACES)-1:0]     older_i      // about this one
);
  localparam int unsigned W = $clog2(PLACES);
  localparam int unsigned REPORTERS = NUM_LANES + 3;
  typedef logic [W-1:0] at_t;
  typedef logic [W:0]   num_t;             // 0 to PLACES, and a little more
  // The place n behind p.
  function automatic rob_t behind(input rob_t p, input num_t n);
    logic [ROB_W+1:0] sum;
    sum = (ROB_W+2)'(p[ROB_W-1:0]) + (ROB_W+2)'(n);
    if (sum >= (ROB_W+2)'(PLACES)) return {!p[ROB_W], ROB_W'(sum - (ROB_W+2)'(PLACES))};
    return {p[ROB_W], ROB_W'(sum)};
  endfunction

  logic started = 1'b0;
  at_t  watch;                             // a place, any one
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!started) watch <= (int'(watch_i) < int'(PLACES)) ? watch_i : '0;
  end

  // ---- The ring of the reference ----
  rob_t              first_q;
  num_t              count_q;
  num_t              left_q;               // so many retired in the last cycle
  logic [PLACES-1:0] is_done, is_open, is_failed, is_f, is_branch;    // 0 for a free place
  dec_t              watched_q;
  logic [PLACES-1:0] there;
  num_t [PLACES-1:0] age;                  // 0: the oldest one
  always_comb
    for (int i = 0; i < int'(PLACES); i++) begin
      age[i] = num_t'(i) - num_t'(at_t'(first_q)) + ((at_t'(i) < at_t'(first_q)) ? num_t'(PLACES) : '0);
      there[i] = age[i] < count_q;
    end

  // ---- Inputs ----
  uop_t    [NUM_LANES-1:0] uop;
  report_t [NUM_LANES+2:0] report;
  commit_t [NUM_LANES-1:0] commit;
  flush_t                  flush;
  progress_t               progress;
  head_runs_t              head_runs;
  num_t                    came, left;     // in this cycle
  logic [PLACES-1:0]       done, open, failed;    // is_* after the reports of this cycle
  always_comb begin
    came = '0;
    uop = uop_i;
    if (!flush.valid)
      for (int l = 0; l < int'(NUM_LANES); l++) begin
        uop[l].d.valid = uop_i[l].d.valid && (count_q + left_q + came < num_t'(PLACES));
        uop[l].rob = behind(first_q, count_q + came);
        came += num_t'(uop[l].d.valid);
      end
    report = report_i;
    done = is_done;
    open = is_open;
    failed = is_failed;
    if (!flush.valid)
      for (int k = 0; k < int'(REPORTERS); k++) begin
        at_t i;
        i = at_t'(report_i[k].at);
        report[k].valid = report_i[k].valid && (int'(report_i[k].at) < int'(PLACES)) && there[i] &&
                          !is_failed[i] && !(report_i[k].done && done[i]) &&
                          !(report_i[k].fail && !open[i]) &&
                          !((report_i[k].shut || report_i[k].fail) && failed[i]) &&
                          !(report_i[k].shut && report_i[k].fail);
        if (report[k].valid) begin
          done[i] |= report_i[k].done;
          open[i] &= !report_i[k].shut;
          failed[i] |= report_i[k].fail;
        end
      end
    head_runs = head_runs_i;
    head_runs.valid = head_runs_i.valid && (flush.valid || (there[at_t'(head_runs_i.rob)] &&
                                                            (int'(head_runs_i.rob[ROB_W-1:0]) < int'(PLACES))));
    left = '0;
    for (int l = 0; l < int'(NUM_LANES); l++) left += num_t'(commit[l].valid);
  end
  slop_ooo_rob #(.PLACES(PLACES)) dut (
      .clk_i, .rst_ni, .uop_i(uop), .report_i(report), .head_runs_i(head_runs), .head_next_i,
      .commit_o(commit), .flush_o(flush), .progress_o(progress));

  function automatic logic can_fail(input unit_e unit, input logic safe);
    return (unit != U_ALU) && (unit != U_SLOW) && (unit != U_NONE) && !safe;
  endfunction
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      first_q <= '0;
      count_q <= '0;
      left_q <= '0;
      is_done <= '0;
      is_open <= '0;
      is_failed <= '0;
      is_f <= '0;
      is_branch <= '0;
    end else begin
      first_q <= behind(first_q, left);
      left_q <= left;
      count_q <= flush.valid ? '0 : count_q + came - left;
      for (int i = 0; i < int'(PLACES); i++) begin
        logic stays;
        stays = !flush.valid && there[i] && (age[i] >= left);
        is_done[i] <= stays && done[i];
        is_open[i] <= stays && open[i];
        is_failed[i] <= stays && failed[i];
        is_f[i] <= stays && is_f[i];
        is_branch[i] <= stays && is_branch[i];
        for (int l = 0; l < int'(NUM_LANES); l++)
          if (!flush.valid && uop[l].d.valid && (at_t'(uop[l].rob) == at_t'(i))) begin
            is_done[i] <= uop[l].d.unit == U_NONE;
            is_open[i] <= can_fail(uop[l].d.unit, uop[l].d.safe);
            is_f[i] <= uop[l].d.writes && uop[l].d.fpd;
            is_branch[i] <= uop[l].d.unit == U_BRANCH;
            if (at_t'(i) == watch) watched_q <= uop[l].d;
          end
      end
    end

  // ---- What the outputs must say, one cycle later ----
  at_t               at0, at1;             // the oldest one that is not on commit_o, and the next
  num_t              w_left_q;             // so many had to retire
  logic              w_flush_q, w_runs_q;
  at_t               w_ran_q;
  head_next_t        w_next_q;
  logic [PLACES-1:0] w_open_q;             // could fail when progress_o was found out
  always_comb begin
    at0 = at_t'(behind(first_q, left));
    at1 = at_t'(behind(first_q, left + 1'b1));
  end
  always_ff @(posedge clk_i) begin
    w_left_q <= '0;
    w_flush_q <= 1'b0;
    if (rst_ni && !flush.valid) begin
      w_flush_q <= is_failed[at0];
      if (is_done[at0] && (is_failed[at0] || !is_open[at0]))
        w_left_q <= (!is_failed[at0] && is_done[at1] && !is_open[at1] && (count_q > left + 1'b1) &&
                     !(is_f[at0] && is_f[at1]) && !(is_branch[at0] && is_branch[at1])) ? 2 : 1;
    end
    w_runs_q <= head_runs.valid;
    w_ran_q <= at_t'(head_runs_i.rob);
    w_next_q <= head_next_i;
    w_open_q <= is_open;
    for (int l = 0; l < int'(NUM_LANES); l++)
      if (uop[l].d.valid && can_fail(uop[l].d.unit, uop[l].d.safe)) w_open_q[at_t'(uop[l].rob)] <= 1'b1;
    if (flush.valid || !rst_ni) w_open_q <= '0;
  end

  logic order_ok, same_ok, open_ok, other_ok, fresh_ok, head_ok, hidden;
  rob_t asks;
  commit_t [NUM_LANES-1:0] of_watched;
  always_comb begin
    // A later lane only behind an earlier one, and only what is in the ring.
    order_ok = left <= count_q;
    for (int l = 1; l < int'(NUM_LANES); l++) order_ok &= commit[l-1].valid || !commit[l].valid;
    same_ok = 1'b1;
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      of_watched[l] = '{valid: 1'b1, writes: watched_q.writes, fpd: watched_q.fpd, rd: watched_q.rd,
                        is_store: watched_q.unit == U_STORE, is_branch: watched_q.unit == U_BRANCH,
                        is_load: watched_q.unit == U_LOAD,
                        is_call: (watched_q.insn[6:0] == 7'b1101111) &&
                                 (watched_q.rd inside {5'd1, 5'd5})};
      if (commit[l].valid && (at_t'(behind(first_q, num_t'(l))) == watch))
        same_ok &= commit[l] == of_watched[l];
    end
    head_ok = watched_q.unit inside {U_HEAD, U_STOP};
    if (flush.valid && (at_t'(first_q) == watch))
      same_ok &= (flush.steer == (watched_q.unit != U_BRANCH)) &&
                 (!flush.steer || ((flush.to_head == (!head_ok || w_next_q.to_head)) &&
                                   (flush.pc == (head_ok ? w_next_q.pc : watched_q.pc))));
    // Any one that asks, and any older one that can still fail.
    asks = behind(first_q, age[asks_i]);
    hidden = (int'(asks_i) < int'(PLACES)) && (int'(older_i) < int'(PLACES)) && there[asks_i] &&
             is_open[older_i] && (age[older_i] < age[asks_i]);
    open_ok = !hidden || !certain(progress.any_open, progress.open, asks);
    other_ok = !hidden || !certain(progress.any_other, progress.other, asks) ||
               (w_runs_q && (w_ran_q == older_i));
    // The one that is named could fail in the cycle before.
    fresh_ok = (!progress.any_open || w_open_q[at_t'(progress.open)]) &&
               (!progress.any_other || (w_open_q[at_t'(progress.other)] &&
                                        !(w_runs_q && (w_ran_q == at_t'(progress.other)))));
  end
  always_comb if (started && rst_ni) begin
    a_order:  assert (order_ok);
    a_retire: assert (left == w_left_q);
    a_flush:  assert (flush.valid == w_flush_q);
    a_same:   assert (same_ok);
    a_pair:   assert (!commit[1].valid || !((commit[0].writes && commit[0].fpd &&
                                              commit[1].writes && commit[1].fpd) ||
                                             (commit[0].is_branch && commit[1].is_branch)));
    a_open:   assert (open_ok);
    a_other:  assert (other_ok);
    a_fresh:  assert (fresh_ok);
    a_oldest: assert (progress.oldest == first_q);
    c_full:   cover ((count_q == num_t'(PLACES)) && first_q[ROB_W]);
    c_two:    cover ((left == 2) && (came == 2));
    c_wrong:  cover (flush.valid && (left == 1) && (count_q > 2) && uop[0].d.valid && report[4].valid);
    c_again:  cover (flush.valid && (left == 0) && flush.steer);
    c_both:   cover (!flush.valid && report[2].valid && report[4].valid &&
                     (report[2].at == report[4].at) && report[4].fail);
    c_never:  cover (!flush.valid && report[0].valid && report[1].valid &&
                     report[0].done && report[1].done && report[0].shut && report[1].shut &&
                     !is_open[at_t'(report[0].at)] && !is_open[at_t'(report[1].at)]);
    c_behind: cover (progress.any_open && progress.any_other && (progress.open != progress.other) &&
                     is_open[at_t'(progress.open)]);
  end

  // ---- How the unit keeps it, for the induction ----
  // Not promises to the outside: they are proven like the rest.
  logic ring_ok, clean_ok, leaves_ok, ram_ok;
  typedef struct packed {                  // as in the unit
    commit_t     commit;
    logic        at_head;
    logic [63:0] pc;
  } entry_t;
  entry_t [PLACES-1:0] ram;
  for (genvar i = 0; i < PLACES; i++) assign ram[i] = dut.g_bank[i%2].ram_q[i/2];
  always_comb begin
    ring_ok = (int'(first_q[ROB_W-1:0]) < int'(PLACES)) && (count_q <= num_t'(PLACES) - left_q) &&
              (left_q <= num_t'(NUM_LANES));
    clean_ok = 1'b1;
    leaves_ok = !flush.valid || (is_failed[at_t'(first_q)] && (left <= 1));
    ram_ok = 1'b1;
    for (int i = 0; i < int'(PLACES); i++) begin
      if (there[i] && (age[i] < left))     // it is on commit_o
        leaves_ok &= is_done[i] && (is_open[i] == flush.valid) && (is_failed[i] == flush.valid);
      clean_ok &= (there[i] || !(is_done[i] || is_open[i] || is_f[i] || is_branch[i])) &&
                  (!is_failed[i] || is_open[i]);
      if (there[i])
        ram_ok &= (is_f[i] == (ram[i].commit.writes && ram[i].commit.fpd)) &&
                  (is_branch[i] == ram[i].commit.is_branch);
    end
    if (there[watch])
      ram_ok &= ({1'b1, ram[watch].commit[$bits(commit_t)-2:0]} == of_watched[0]) &&
                (ram[watch].at_head == head_ok) && (ram[watch].pc == watched_q.pc);
  end
  always_comb if (started) h_exists: assert (int'(watch) < int'(PLACES));  // in a reset too
  always_comb if (started && rst_ni) begin
    h_ring:  assert (ring_ok);
    h_head:  assert (dut.head_q == behind(first_q, left));
    h_state: assert ((dut.done_q == is_done) && (dut.open_q == is_open) && (dut.failed_q == is_failed));
    h_clean: assert (clean_ok);
    h_leave: assert (leaves_ok);
    h_ram:   assert (ram_ok);
  end
endmodule
`default_nettype wire
