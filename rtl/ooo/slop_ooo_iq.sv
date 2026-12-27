// The ALU queues of the planned out-of-order core (#185, #190), one for the
// ALU of each lane. An instruction waits here for its operands; of those that
// have them, the oldest one in each queue starts. All of this takes one cycle:
// whoever needs the result of an instruction that starts now can start in the
// next one.
//
//   ready  ->  pick the oldest one  ->  who waited for it?  ->  ready
//
// So nothing in this loop may read or compare a register number. An operand
// that an ALU makes is waited for by place: one bit for every place in the
// queues, and a pick clears its column (a matrix scheduler: Goshima et al.,
// 2001). What the load pipe brings (loads, slow units, head) is announced
// early enough to compare numbers.
//
//   Q  uop_i     what rename chose these queues for: at most one for each,
//                and only if it has room. wait_o says what the operands of all
//                instructions wait for, also of those for other queues
//   S  places_o  the picks of this cycle, for all queues
//   G  go_o      what was picked, for the registers and the ALUs
//
// wake_i.bet may turn out wrong ("The early wakeup" in docs/OOO_DESIGN.md). So an
// instruction that starts on it, or on the result of one that did, keeps its
// place until came_i has said that its operands came. If they did not, it has
// not started, and waits again for what it still waits for (waits_q, load_q).
`default_nettype none
module slop_ooo_iq
  import slop_ooo_pkg::*;
(
    input  wire                         clk_i,
    input  wire                         rst_ni,
    /* verilator lint_off UNUSEDSIGNAL */ // no PC, no third operand, ...
    input  wire uop_t [NUM_LANES-1:0]   uop_i,
    input  wire flush_t                 flush_i,
    input  wire pause_t                 pause_i,
    input  wire wake_t                  wake_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [NUM_LANES-1:0]         came_i,   // in G: go_o has all its operands
    output wait_t [NUM_LANES-1:0][2:0]  wait_o,   // without what is there for good from the next cycle on
    output places_t                     places_o,
    output won_t                        won_o,
    output alu_go_t [NUM_LANES-1:0]     go_o
);
  typedef logic [NUM_LANES-1:0][ALUQ-1:0] spots_t;       // one bit for each place in the queues
  localparam int unsigned AT_W = $clog2(ALUQ);

  spots_t                                     valid_q;
  spots_t [NUM_LANES-1:0][ALUQ-1:0][1:0]      waits_q;   // operand s waits for the instruction in this place
  logic   [NUM_LANES-1:0][ALUQ-1:0][1:0]      load_q;    // or for the load pipe,
  logic   [NUM_LANES-1:0][ALUQ-1:0][1:0]      hold_q;    // the same, but not in the cycle after its bet
  logic   [NUM_LANES-1:0][ALUQ-1:0][1:0]      firm_q;    // that bet cannot be lost
  logic   [NUM_LANES-1:0][ALUQ-1:0][1:0]      m2_q;      // its number was in M2 in the last cycle
  tag_t   [NUM_LANES-1:0][ALUQ-1:0][1:0]      src_q;     // 0: nothing to read
  tag_t   [NUM_LANES-1:0][ALUQ-1:0]           dst_q;     // 0: none
  logic   [NUM_LANES-1:0][ALUQ-1:0][ALUQ-1:0] before_q;  // [i][j], i < j: place i was filled before place j
  logic   [2*NUM_REGS-1:0]                    busy_q;    // {fp, tag}: will come out of the load pipe

  function automatic logic same(input tag_t a, b);
    return !(|(a ^ b));
  endfunction

  // ---- Pick: the oldest one that waits for nothing ----
  spots_t                                ready, start, gone;
  spots_t                                try_q;          // started on a bet one cycle ago
  spots_t                                won_q;          // two cycles ago, and the operands came
  spots_t [NUM_LANES-1:0][ALUQ-1:0][1:0] view_q;         // waits_q, if all bets are won
  logic   [NUM_LANES-1:0][ALUQ-1:0][1:0] late;           // load_q, without what has come
  assign late = load_q & ~(m2_q & {$bits(m2_q){wake_i.sure}});
  always_comb
    for (int q = 0; q < NUM_LANES; q++) begin
      for (int i = 0; i < ALUQ; i++)
        ready[q][i] = valid_q[q][i] && !try_q[q][i] && !won_q[q][i] && (view_q[q][i] == '0) &&
                      ((hold_q[q][i] & late[q][i]) == '0);
      for (int i = 0; i < ALUQ; i++) begin
        // Slow units read their operands through the last lane.
        start[q][i] = ready[q][i] && !(pause_i.alu && (q == NUM_LANES - 1));
        for (int j = 0; j < ALUQ; j++)
          if (ready[q][j] && ((j < i) ? before_q[q][j][i] : (j > i) && !before_q[q][i][j]))
            start[q][i] = 1'b0;
      end
    end
  // If the bet of an instruction was lost, whoever starts two cycles after it has
  // lost his, too: the queues hear of that one cycle too late.
  assign places_o = '{started: start | try_q, gone: gone};
  assign won_o = won_q;

  // ---- Places for the new ones: the lowest one that is free ----
  logic [NUM_LANES-1:0][NUM_LANES-1:0] enters;           // [q][l]: the one of lane l goes into queue q
  spots_t                              room, fresh;      // the place, and whether it is filled now
  always_comb
    for (int q = 0; q < NUM_LANES; q++) begin
      for (int l = 0; l < NUM_LANES; l++)
        enters[q][l] = uop_i[l].d.valid && (uop_i[l].d.unit inside {U_ALU, U_BRANCH}) &&
                       (uop_i[l].lane == BANK_W'(q));
      for (int i = 0; i < ALUQ; i++) begin
        room[q][i] = !valid_q[q][i];
        for (int j = 0; j < i; j++) if (!valid_q[q][j]) room[q][i] = 1'b0;
      end
      fresh[q] = (enters[q] != '0) ? room[q] : '0;
    end

  // ---- What their operands wait for, before the picks of this cycle ----
  wait_t [NUM_LANES-1:0][2:0] need;
  always_comb
    for (int l = 0; l < NUM_LANES; l++)
      for (int s = 0; s < 3; s++) begin
        source_t src;
        logic    fp;
        src = uop_i[l].src[s];
        fp = src.from.fp || (s == 2);                    // the third operand is always an f register,
        need[l][s].load = src.used && (fp || (src.from.bank == BANK_W'(BANK_L))) &&  // and no ALU writes those
            (src.pair || (busy_q[{fp, src.from.tag}] &&
                          !(wake_i.sure && (wake_i.sure_fp == fp) && same(wake_i.sure_tag, src.from.tag))));
        // The queue of the bank has the instruction, or it enters it now: no
        // other one does.
        for (int q = 0; q < NUM_LANES; q++)
          for (int i = 0; i < ALUQ; i++)
            need[l][s].place[q][i] = src.used && !fp && (src.from.bank == BANK_W'(q)) &&
                (src.pair ? room[q][i] : valid_q[q][i] && same(dst_q[q][i], src.from.tag));
        wait_o[l][s] = '{place: need[l][s].place & ~gone, load: need[l][s].load};
      end

  // ---- The queues ----
  uop_t    [NUM_LANES-1:0]      in;                      // what goes into queue q
  wait_t   [NUM_LANES-1:0][1:0] in_need;
  tag_t    [NUM_LANES-1:0][1:0] in_src;
  alu_go_t [NUM_LANES-1:0]      in_go;
  always_comb
    for (int q = 0; q < NUM_LANES; q++) begin
      in[q] = uop_i[0];
      in_need[q] = need[0][1:0];
      for (int l = 1; l < NUM_LANES; l++)
        if (enters[q][l]) begin
          in[q] = uop_i[l];
          in_need[q] = need[l][1:0];
        end
      for (int s = 0; s < 2; s++) in_src[q][s] = in[q].src[s].used ? in[q].src[s].from.tag : '0;
      in_go[q] = '{
          valid: 1'b1, rob: in[q].rob, is_branch: in[q].d.unit == U_BRANCH,
          is_jalr: in[q].d.insn[2],                      // the opcodes are 1100011 and 1100111
          op: in[q].d.op,
          src: {reg_t'{1'b0, in[q].src[1].from.bank, in_src[q][1]},
                reg_t'{1'b0, in[q].src[0].from.bank, in_src[q][0]}},
          bet: '0, dst: in[q].d.writes ? in[q].dst.tag : '0, use_konst: in[q].d.use_konst,
          konst: in[q].d.konst, offset: in[q].d.offset, target: in[q].d.target,
          taken: in[q].d.taken, branch: in[q].d.branch};
    end

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      valid_q <= '0;
      busy_q  <= '0;
    end else if (flush_i.valid) begin
      valid_q <= '0;
      busy_q  <= '0;
    end else begin
      valid_q <= (valid_q & ~gone) | fresh;
      for (int r = 0; r < 2 * NUM_REGS; r++) begin
        if (wake_i.sure && ({wake_i.sure_fp, wake_i.sure_tag} == (REG_W+1)'(r))) busy_q[r] <= 1'b0;
        for (int l = 0; l < NUM_LANES; l++)
          if (uop_i[l].d.valid && uop_i[l].d.writes && (uop_i[l].dst.bank == BANK_W'(BANK_L)) &&
              ({uop_i[l].dst.fp, uop_i[l].dst.tag} == (REG_W+1)'(r)))
            busy_q[r] <= 1'b1;
      end
    end

  // The operands with the new ones, and which of them wake_i means.
  tag_t   [NUM_LANES-1:0][ALUQ-1:0][1:0] src;
  spots_t [NUM_LANES-1:0][ALUQ-1:0][1:0] waits;
  logic   [NUM_LANES-1:0][ALUQ-1:0][1:0] load, bet;
  always_comb
    for (int q = 0; q < NUM_LANES; q++)
      for (int i = 0; i < ALUQ; i++)
        for (int s = 0; s < 2; s++) begin
          src[q][i][s] = fresh[q][i] ? in_src[q][s] : src_q[q][i][s];
          bet[q][i][s] = wake_i.bet && !wake_i.bet_fp && same(src[q][i][s], wake_i.bet_tag);
          waits[q][i][s] = fresh[q][i] ? in_need[q][s].place : waits_q[q][i][s];
          load[q][i][s] = fresh[q][i] ? in_need[q][s].load : late[q][i][s];
        end
  always_ff @(posedge clk_i)
    for (int q = 0; q < NUM_LANES; q++)
      for (int i = 0; i < ALUQ; i++) begin
        for (int s = 0; s < 2; s++) begin
          src_q[q][i][s]   <= src[q][i][s];
          waits_q[q][i][s] <= waits[q][i][s] & ~gone;
          view_q[q][i][s]  <= waits[q][i][s] & ~(start | try_q | won_q);
          load_q[q][i][s]  <= load[q][i][s];
          hold_q[q][i][s]  <= load[q][i][s] && !bet[q][i][s];
          firm_q[q][i][s]  <= bet[q][i][s] && wake_i.bet_won;
          m2_q[q][i][s]    <= !wake_i.m2_fp && same(src[q][i][s], wake_i.m2_tag);
        end
        if (fresh[q][i]) dst_q[q][i] <= in_go[q].dst;
        for (int j = i + 1; j < ALUQ; j++)
          if (fresh[q][i] || fresh[q][j]) before_q[q][i][j] <= fresh[q][j];
      end

  // ---- Bets ----
  logic   [NUM_LANES-1:0][ALUQ-1:0][1:0] open;           // the operand is there only if a bet is won
  logic   [NUM_LANES-1:0][ALUQ-1:0][1:0] open_q;         // in the last cycle
  always_comb
    for (int q = 0; q < NUM_LANES; q++)
      for (int i = 0; i < ALUQ; i++) begin
        for (int s = 0; s < 2; s++)
          open[q][i][s] = ((waits_q[q][i][s] & ~won_q) != '0) || (late[q][i][s] && !firm_q[q][i][s]);
        gone[q][i] = (start[q][i] && (open[q][i] == '0)) || won_q[q][i];
      end
  always_ff @(posedge clk_i) open_q <= open;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      try_q <= '0;
      won_q <= '0;
    end else
      for (int q = 0; q < NUM_LANES; q++) begin
        try_q[q] <= flush_i.valid ? '0 : start[q] & ~gone[q];
        won_q[q] <= (flush_i.valid || !came_i[q]) ? '0 : try_q[q];
      end

  // ---- To the ALUs. What they need is in LUT RAM, read by place ----
  for (genvar q = 0; q < NUM_LANES; q++) begin : g_go
    alu_go_t         ram [ALUQ];
    logic            valid;
    logic [AT_W-1:0] at_in, at_start, at_q;
    always_comb begin
      at_in = '0;
      at_start = '0;
      for (int i = 0; i < ALUQ; i++) begin
        if (fresh[q][i]) at_in |= AT_W'(i);
        if (start[q][i]) at_start |= AT_W'(i);
      end
      go_o[q] = ram[at_q];
      go_o[q].valid = valid;
      go_o[q].bet = open_q[q][at_q];
      if (q != 0) begin                                  // branches run in lane 0
        {go_o[q].is_branch, go_o[q].is_jalr, go_o[q].taken} = '0;
        go_o[q].offset = '0;
        go_o[q].target = '0;
        go_o[q].branch = '0;
      end
    end
    always_ff @(posedge clk_i) begin
      if (enters[q] != '0) ram[at_in] <= in_go[q];
      at_q <= at_start;
    end
    always_ff @(posedge clk_i or negedge rst_ni)
      if (!rst_ni) valid <= 1'b0;
      else         valid <= (start[q] != '0) && !flush_i.valid;
  end

`ifndef SYNTHESIS
  // ---- What this block promises (docs/VERIFICATION.md), in every cycle ----
  // A second book, by register number and by place in the reorder buffer. The
  // queues must do in every cycle what it says.
  logic [2*NUM_REGS-1:0]          chk_there_q;           // whoever starts now or later finds the register:
  logic [2*NUM_REGS-1:0]          chk_there;             // with what has come out of M2, or has won its bet,
  logic [2*NUM_REGS-1:0]          chk_now_q;             // or only who starts now, if the bets are won,
  logic [2*NUM_REGS-1:0]          chk_firm_q;            // as they always are for these
  logic [WINDOW-1:0]              chk_waits_q;           // is in one of the queues
  rob_t [NUM_LANES-1:0][ALUQ-1:0] chk_rob_q;
  spots_t                         chk_try_q, chk_won_q;  // started on a bet; and won it
  spots_t                         chk_ready, chk_start, chk_gone;
  logic                           chk_live_q;
  logic [REG_W:0]                 chk_m2_q;
  always_comb begin
    chk_there = chk_there_q;
    if (wake_i.sure) chk_there[{wake_i.sure_fp, wake_i.sure_tag}] = 1'b1;
    for (int q = 0; q < NUM_LANES; q++)
      for (int i = 0; i < ALUQ; i++) if (chk_won_q[q][i]) chk_there[{1'b0, dst_q[q][i]}] = 1'b1;
    for (int q = 0; q < NUM_LANES; q++) begin
      for (int i = 0; i < ALUQ; i++) begin
        chk_ready[q][i] = valid_q[q][i] && !chk_try_q[q][i] && !chk_won_q[q][i];
        chk_gone[q][i] = 1'b1;
        for (int s = 0; s < 2; s++) begin
          chk_ready[q][i] &= chk_there[{1'b0, src_q[q][i][s]}] || chk_now_q[{1'b0, src_q[q][i][s]}];
          chk_gone[q][i] &= chk_there[{1'b0, src_q[q][i][s]}] || chk_firm_q[{1'b0, src_q[q][i][s]}];
        end
      end
      chk_start[q] = (pause_i.alu && (q == NUM_LANES - 1)) ? '0 : chk_ready[q];
      for (int i = 0; i < ALUQ; i++)
        for (int j = 0; j < ALUQ; j++)
          if (chk_ready[q][j] && rob_before(chk_rob_q[q][j], chk_rob_q[q][i])) chk_start[q][i] = 1'b0;
      chk_gone[q] = (chk_gone[q] & chk_start[q]) | chk_won_q[q];
    end
  end
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      chk_live_q  <= 1'b1;
      chk_there_q <= '1;
      chk_now_q   <= '0;
      chk_firm_q  <= '0;
      chk_waits_q <= '0;
      chk_try_q   <= '0;
      chk_won_q   <= '0;
    end else if (chk_live_q && flush_i.valid) begin
      chk_there_q <= '1;
      chk_now_q   <= '0;
      chk_firm_q  <= '0;
      chk_waits_q <= '0;
      chk_try_q   <= '0;
      chk_won_q   <= '0;
    end else if (chk_live_q) begin
      if (start != chk_start)
        $error("slop_ooo_iq: not the oldest ones that have their operands start");
      if ((gone != chk_gone) || ($countones(valid_q) != $countones(chk_waits_q)))
        $error("slop_ooo_iq: an instruction leaves twice, too early or never");
      chk_try_q <= chk_start & ~chk_gone;
      chk_now_q <= '0;
      if (wake_i.bet) chk_now_q[{wake_i.bet_fp, wake_i.bet_tag}] <= 1'b1;
      chk_firm_q <= '0;
      if (wake_i.bet && wake_i.bet_won) chk_firm_q[{wake_i.bet_fp, wake_i.bet_tag}] <= 1'b1;
      if (wake_i.sure) chk_there_q[{wake_i.sure_fp, wake_i.sure_tag}] <= 1'b1;
      for (int q = 0; q < NUM_LANES; q++) begin
        chk_won_q[q] <= came_i[q] ? chk_try_q[q] : '0;
        for (int i = 0; i < ALUQ; i++) begin
          if (chk_start[q][i] || chk_try_q[q][i]) chk_now_q[{1'b0, dst_q[q][i]}] <= 1'b1;
          if (chk_gone[q][i]) chk_there_q[{1'b0, dst_q[q][i]}] <= 1'b1;
          if (chk_gone[q][i]) chk_waits_q[chk_rob_q[q][i][ROB_W-1:0]] <= 1'b0;
          if (fresh[q][i]) chk_rob_q[q][i] <= in[q].rob;
        end
      end
      for (int l = 0; l < NUM_LANES; l++)
        if (uop_i[l].d.valid) begin
          if (uop_i[l].d.unit inside {U_ALU, U_BRANCH}) chk_waits_q[uop_i[l].rob[ROB_W-1:0]] <= 1'b1;
          if (uop_i[l].d.writes) chk_there_q[{uop_i[l].dst.fp, uop_i[l].dst.tag}] <= 1'b0;
        end

      // And what this block needs from the others.
      for (int q = 0; q < NUM_LANES; q++)
        if (!$onehot0(enters[q]) || ((enters[q] != '0) && (&valid_q[q])))
          $error("slop_ooo_iq: no room in queue %0d", q);
      for (int l = 0; l < NUM_LANES; l++)
        if (uop_i[l].d.valid) begin
          if ((uop_i[l].d.unit == U_BRANCH) && (uop_i[l].lane != '0))
            $error("slop_ooo_iq: a branch in the wrong lane");
          if (uop_i[l].d.writes &&
              ({uop_i[l].dst.fp, uop_i[l].dst.bank} != ((uop_i[l].d.unit inside {U_ALU, U_BRANCH})
                  ? {1'b0, uop_i[l].lane} : {uop_i[l].dst.fp, BANK_W'(BANK_L)})))
            $error("slop_ooo_iq: a result for the wrong bank");
        end
      if (wake_i.sure && ({wake_i.sure_fp, wake_i.sure_tag} != '0) &&
          !busy_q[{wake_i.sure_fp, wake_i.sure_tag}])
        $error("slop_ooo_iq: a result that nobody expects: of an instruction that was removed?");
      if (wake_i.sure && ({wake_i.sure_fp, wake_i.sure_tag} != chk_m2_q))
        $error("slop_ooo_iq: a result that was not in M2 in the last cycle");
      chk_m2_q <= {wake_i.m2_fp, wake_i.m2_tag};
    end
  end
`endif
endmodule
`default_nettype wire
