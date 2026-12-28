// The slow units of the out-of-order core (#190, #154; docs/OOO_DESIGN.md):
// a small queue in front of multiplier, divider and crypto unit, which are
// those of the in-order core.
//
//   Q   uop_i     go into the queue
//   S   pause_o   the oldest one that has its operands and whose unit is free
//                 starts. The last ALU pauses, because
//   G   go_o      reads the operands through its ports
//   X   opnd_i    into the unit
//       book_o    a result takes the slot of a load, and is promised four cycles
//                 before it is there
//   M2  result_o  the result, for all who start one cycle earlier or later
//
//   Cycles from S to           book_o  result_o  S of a user  S of the next one
//   multiply, AES, SHA, XPERM,
//   count bits or zeros             1         5            4                  1
//   carry-less multiply             4         8            7                  5
//   divide, n steps, at least   4 + n     8 + n        7 + n              6 + n
//
// There is one slot in every cycle. The first two kinds need theirs at a fixed
// time, so nothing starts that would need the one of a carry-less multiply. A
// divide says only when it is done, and then waits for a free one. For n see
// slop_muldiv_mc. A divide by zero or with an overflow has its book_o after 3.
//
// Everybody believes a book_o. So a flush empties the queue and the units, and
// what was in them is never heard of again. And so nothing starts here on a bet that
// may be lost: a multiply books in G, and only then the bet would be over.
//
// The vector unit multiplies here, too. While it is busy no other multiply
// starts. The first cycle of vec_busy_i and the next one still belong to one
// that has started before.
`default_nettype none
module slop_ooo_slow
  import slop_ooo_pkg::*;
#(
    parameter int unsigned PLACES      = SLOWQ,
    parameter bit          FPGA_TIMING = 1'b0        // of slop_crypto_pipe: S-boxes in block RAM
) (
    input  wire                               clk_i,
    input  wire                               rst_ni,
    input  wire                               rst_soon_i,  // a reset follows: nothing for slop_crypto_pipe
    /* verilator lint_off UNUSEDSIGNAL */     // not every field is for this block
    input  wire flush_t                       flush_i,
    // Q
    input  wire uop_t    [NUM_LANES-1:0]      uop_i,
    input  wire wait_t   [NUM_LANES-1:0][1:0] wait_i,  // without what comes in this cycle
    // S
    input  wire places_t                      places_i,
    input  wire won_t                         won_i,
    input  wire wake_t                        wake_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output pause_t                            pause_o, // alu: also, one place is free in the next cycle
    // G
    output slow_go_t                          go_o,
    // X
    input  wire  [1:0][63:0]                  opnd_i,
    // Results
    output book_t                             book_o,
    output logic [63:0]                       result_o,
    // Vector unit
    input  wire                               vec_busy_i,
    input  wire                               vec_req_i,
    input  wire  [1:0]                        vec_sgn_i,
    input  wire  [63:0]                       vec_a_i,
    input  wire  [63:0]                       vec_b_i,
    output wire  [127:0]                      vec_prod_o   // two cycles after vec_req_i
);
  typedef logic [PLACES-1:0] spots_t;            // one bit for each place
  typedef enum logic [1:0] {
    C_MUL,
    C_DIV,
    C_CLMUL,
    C_SHORT                                      // the others of slop_crypto_pipe
  } class_e;
  typedef struct packed {                        // what an operand waits for
    logic [NUM_LANES-1:0][ALUQ-1:0] alu;         // an instruction in this place of an ALU queue
    logic                           load;        // the load pipe,
    logic                           hold;        // the same, but not in the cycle after its bet
    logic                           m2;          // its number was in M2 in the last cycle
  } need_t;
  typedef struct packed {
    rob_t            rob;
    class_e          cls;
    logic [OP_W-1:0] op;
    logic [3:0]      round;                      // of AES64KS1I; others with a constant ignore it
    reg_t [1:0]      src;                        // tag 0: nothing to read
    tag_t            dst;                        // 0: none
  } item_t;

  spots_t                   valid_q;
  item_t [PLACES-1:0]       item_q;
  need_t [PLACES-1:0][1:0]  need_q;
  spots_t [PLACES-1:0]      before_q;            // [i][j], i < j: place i was filled before place j
  logic                     go_q;                // in G: one that has started,
  spots_t                   at_q;                // and its place
  logic  [4:1]              clmul_q;             // a carry-less multiply that has started so many cycles ago
  logic                     div_q;               // the divider is not free for the next one

  // ---- Places for the new ones: lane 0 from below, lane 1 from above ----
  logic  [NUM_LANES-1:0]      enters;
  spots_t [1:0]               place;
  item_t [NUM_LANES-1:0]      in;
  need_t [NUM_LANES-1:0][1:0] in_need;
  function automatic class_e class_of(input logic [OP_W-1:0] op);
    if (!op[OP_W-1]) return op[2] ? C_DIV : C_MUL;     // funct3
    return (op[5:0] inside {slop_bext_pkg::BOP_CLMUL, slop_bext_pkg::BOP_CLMULH,
                            slop_bext_pkg::BOP_CLMULR}) ? C_CLMUL : C_SHORT;
  endfunction
  function automatic logic same(input tag_t a, input tag_t b);
    return !(|(a ^ b));
  endfunction
  // What it still waits for in the next cycle.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic need_t still(input logic [NUM_LANES-1:0][ALUQ-1:0] alu, input logic load, input tag_t tag,
                                  input wake_t wake);
    still = '{alu: alu, load: load,
              hold: load && !(wake.bet && wake.bet_won && !wake.bet_fp && same(tag, wake.bet_tag)),
              m2: !wake.m2_fp && same(tag, wake.m2_tag)};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
    logic below, above;                          // a free place nearer to that end
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      enters[l] = uop_i[l].d.valid && (uop_i[l].d.unit == U_SLOW);
      in[l] = '{rob: uop_i[l].rob, cls: class_of(uop_i[l].d.op), op: uop_i[l].d.op,
                round: uop_i[l].d.use_konst ? uop_i[l].d.konst[3:0] : '0,
                src: '0, dst: uop_i[l].d.writes ? uop_i[l].dst.tag : '0};
      for (int s = 0; s < 2; s++) begin
        in[l].src[s].bank = uop_i[l].src[s].from.bank;
        if (uop_i[l].src[s].used) in[l].src[s].tag = uop_i[l].src[s].from.tag;
        in_need[l][s] = still(wait_i[l][s].place, wait_i[l][s].load, in[l].src[s].tag, wake_i);
      end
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
  end

  // ---- S: the oldest one that waits for nothing ----
  logic [3:0] free;                              // the unit of a class, and a slot for the result
  spots_t     ready, start;
  logic [PLACES-1:0][1:0] late;                  // it still waits for the load pipe
  always_comb begin
    free = '0;
    free[C_MUL]   = !vec_busy_i && !clmul_q[3];
    free[C_DIV]   = !div_q;
    free[C_CLMUL] = (clmul_q == '0);
    free[C_SHORT] = (clmul_q == '0);
    for (int i = 0; i < int'(PLACES); i++) begin
      ready[i] = valid_q[i] && free[item_q[i].cls];
      for (int s = 0; s < 2; s++) begin
        late[i][s] = need_q[i][s].load && !(need_q[i][s].m2 && wake_i.sure);
        ready[i] &= ((need_q[i][s].alu & ~won_i) == '0) && !(need_q[i][s].hold && late[i][s]);
      end
    end
    for (int i = 0; i < int'(PLACES); i++) begin
      start[i] = ready[i];
      for (int j = 0; j < int'(PLACES); j++)
        if (ready[j] && ((j < i) ? before_q[j][i] : (j > i) && !before_q[i][j])) start[i] = 1'b0;
    end
    pause_o = '{alu: (ready != '0), mem: 1'b0};
  end

  // ---- The queue ----
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) valid_q <= '0;
    else         valid_q <= flush_i.valid ? '0 : (valid_q & ~start) | place[0] | place[1];
  always_ff @(posedge clk_i)
    for (int i = 0; i < int'(PLACES); i++) begin
      for (int s = 0; s < 2; s++)
        if (place[0][i] || place[1][i]) need_q[i][s] <= in_need[place[1][i]][s];
        else
          need_q[i][s] <= still(need_q[i][s].alu & ~places_i.gone, late[i][s], item_q[i].src[s].tag, wake_i);
      if (place[0][i] || place[1][i]) item_q[i] <= in[place[1][i]];
      for (int j = i + 1; j < int'(PLACES); j++)
        if (place[0][i] || place[1][i]) before_q[i][j] <= place[0][i] && place[1][j];
        else if (place[0][j] || place[1][j]) before_q[i][j] <= 1'b1;
    end

  // ---- G ----
  item_t g;
  always_comb begin
    g = '0;
    for (int i = 0; i < int'(PLACES); i++) if (at_q[i]) g |= item_q[i];
    go_o = '{valid: go_q, rob: g.rob, op: g.op, src: g.src, dst: g.dst};
  end

  // ---- Units ----
  // Those in X, and the two whose result is booked later.
  logic            x_mul_q, x_div_q, x_crypto_q;
  logic [OP_W-2:0] x_op_q;
  logic [3:0]      x_round_q;
  rob_t            clmul_rob_q, div_rob_q;
  tag_t            clmul_dst_q, div_dst_q;
  logic            div_runs_q, div_done, div_taken, crypto_busy;
  logic [63:0]     div_result, crypto_lo, crypto_hi;
  logic [127:0]    prod;

  slop_mul_pipe u_mul (
      .clk_i,
      .en_i      (1'b1),
      .mul_i     (x_mul_q || vec_req_i),
      .funct3_i  (x_mul_q ? x_op_q[1:0] : vec_sgn_i),
      .word_op_i (x_mul_q && x_op_q[3]),
      .a_i       (x_mul_q ? opnd_i[0] : vec_a_i),
      .b_i       (x_mul_q ? opnd_i[1] : vec_b_i),
      /* verilator lint_off PINCONNECTEMPTY */
      .lo_o      (),
      .hi_o      (),
      /* verilator lint_on PINCONNECTEMPTY */
      .prod_o    (prod)
  );
  assign vec_prod_o = prod;

  slop_muldiv_mc #(.MUL(0)) u_div (
      .clk_i, .rst_ni,
      .req_i     (x_div_q || div_runs_q),
      .ack_i     (div_taken),
      .kill_i    (flush_i.valid),
      .funct3_i  (x_op_q[2:0]),
      .word_op_i (x_op_q[3]),
      .a_i       (opnd_i[0]),
      .b_i       (opnd_i[1]),
      .done_o    (div_done),
      .result_o  (div_result)
  );

  slop_crypto_pipe #(.FPGA_TIMING(FPGA_TIMING), .LATE(1'b1)) u_crypto (
      .clk_i, .rst_ni,
      .en_i      (!crypto_busy),
      .kill_i    (flush_i.valid),
      .req_i     (x_crypto_q && !rst_soon_i),
      .op_i      (x_op_q),
      .a_i       (opnd_i[0]),
      .b_i       ({opnd_i[1][63:4], opnd_i[1][3:0] | x_round_q}),
      .busy_o    (crypto_busy),
      .lo_o      (crypto_lo),
      .hi_o      (crypto_hi)
  );

  // ---- Slots ----
  typedef enum logic [2:0] {                     // where a result comes from
    FROM_NOBODY, FROM_LOW, FROM_HIGH, FROM_WORD, FROM_AES, FROM_SHORT, FROM_CLMUL, FROM_DIV
  } from_e;
  from_e       from;                             // of book_o,
  from_e [3:1] from_q;                           // and of one that came so many cycles ago
  logic        div_ready;                        // it is done, and nothing is booked for it
  always_comb begin
    div_ready = div_q && div_done && (from_q[1] != FROM_DIV) && (from_q[3] != FROM_DIV);
    book_o = '{valid: 1'b1, rob: g.rob, dst: '{fp: 1'b0, bank: BANK_W'(BANK_L), tag: g.dst}};
    from = FROM_NOBODY;
    if (go_q && (g.cls == C_MUL)) begin
      from = g.op[3] ? FROM_WORD : (g.op[1:0] == 2'b00) ? FROM_LOW : FROM_HIGH;
    end else if (go_q && (g.cls == C_SHORT)) begin
      from = slop_bext_pkg::bop_wb(g.op[5:0]) ? FROM_AES : FROM_SHORT;
    end else if (clmul_q[4]) begin
      from = FROM_CLMUL;
      book_o.rob = clmul_rob_q;
      book_o.dst.tag = clmul_dst_q;
    end else begin
      if (div_ready) from = FROM_DIV;
      book_o.valid = div_ready;
      book_o.rob = div_rob_q;
      book_o.dst.tag = div_dst_q;
    end
  end
  assign div_taken = (from_q[3] == FROM_DIV);

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      {go_q, clmul_q, div_q, div_runs_q, x_mul_q, x_div_q, x_crypto_q} <= '0;
      from_q <= {3{FROM_NOBODY}};
    end else if (flush_i.valid) begin
      {go_q, clmul_q, div_q, div_runs_q, x_mul_q, x_div_q, x_crypto_q} <= '0;
      from_q <= {3{FROM_NOBODY}};
    end else begin
      go_q <= (start != '0);
      clmul_q <= {clmul_q[3:1], 1'b0};
      if (from_q[1] == FROM_DIV) div_q <= 1'b0;  // then the next one meets an idle unit in X
      for (int i = 0; i < int'(PLACES); i++)
        if (start[i]) begin
          if (item_q[i].cls == C_CLMUL) clmul_q[1] <= 1'b1;
          if (item_q[i].cls == C_DIV) div_q <= 1'b1;
        end
      x_mul_q    <= go_q && (g.cls == C_MUL);
      x_div_q    <= go_q && (g.cls == C_DIV);
      x_crypto_q <= go_q && (g.cls inside {C_CLMUL, C_SHORT});
      div_runs_q <= (x_div_q || div_runs_q) && !div_taken;
      from_q     <= {from_q[2:1], from};
    end

  logic [63:0] quot_q;                           // of the divider, which holds its result for three cycles and more
  always_ff @(posedge clk_i) begin
    at_q <= start;
    x_op_q <= g.op[OP_W-2:0];
    x_round_q <= g.round;
    if (go_q && (g.cls == C_CLMUL)) {clmul_rob_q, clmul_dst_q} <= {g.rob, g.dst};
    if (go_q && (g.cls == C_DIV)) {div_rob_q, div_dst_q} <= {g.rob, g.dst};
    if (div_done) quot_q <= div_result;
    unique case (from_q[3])
      FROM_LOW:   result_o <= prod[63:0];
      FROM_HIGH:  result_o <= prod[127:64];
      FROM_WORD:  result_o <= {{32{prod[31]}}, prod[31:0]};
      FROM_AES:   result_o <= crypto_hi;
      FROM_SHORT, FROM_CLMUL: result_o <= crypto_lo;
      default:    result_o <= quot_q;
    endcase
  end

`ifndef SYNTHESIS
  // ---- What this block promises (docs/VERIFICATION.md), in every cycle ----
  logic [WINDOW-1:0] chk_waits_q;                // by place in the reorder buffer: in the queue,
  logic [WINDOW-1:0] chk_runs_q;                 // or started, and no slot is booked
  logic [ROB_W-1:0]  chk_go, chk_book;
  assign chk_go = go_o.rob[ROB_W-1:0];
  assign chk_book = book_o.rob[ROB_W-1:0];
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {chk_waits_q, chk_runs_q} <= '0;
    else if (flush_i.valid) {chk_waits_q, chk_runs_q} <= '0;
    else begin
      if (go_o.valid) begin
        if (!chk_waits_q[chk_go])
          $error("slop_ooo_slow: an instruction starts twice, or after it was removed");
        chk_waits_q[chk_go] <= 1'b0;
        chk_runs_q[chk_go] <= 1'b1;
      end
      if (book_o.valid) begin
        if (!chk_runs_q[chk_book] && !(go_o.valid && (go_o.rob == book_o.rob)))
          $error("slop_ooo_slow: a second result, or one of an instruction that was removed");
        chk_runs_q[chk_book] <= 1'b0;
      end
      if ($countones(chk_waits_q) != $countones(valid_q) + 32'(go_o.valid))
        $error("slop_ooo_slow: an instruction is lost in the queue");
      if ((from_q[3] == FROM_DIV) && (!div_done || (quot_q != div_result)))
        $error("slop_ooo_slow: the quotient in the register is not that of the divider");
      if ((x_mul_q && vec_req_i) || (x_crypto_q && crypto_busy) || (x_div_q && div_runs_q))
        $error("slop_ooo_slow: two instructions in one unit");
      for (int i = 0; i < int'(PLACES); i++)
        for (int j = 0; j < int'(PLACES); j++)
          if (start[i] && ready[j] && rob_before(item_q[j].rob, item_q[i].rob))
            $error("slop_ooo_slow: an older instruction could have started");
      for (int l = 0; l < int'(NUM_LANES); l++)
        if (enters[l]) begin
          if (place[l] == '0) $error("slop_ooo_slow: no room");
          chk_waits_q[uop_i[l].rob[ROB_W-1:0]] <= 1'b1;
        end
      if ((place[0] & place[1]) != '0) $error("slop_ooo_slow: one place for two instructions");
    end
`endif
endmodule
`default_nettype wire
