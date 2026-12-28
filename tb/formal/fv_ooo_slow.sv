// slop_ooo_slow, the queue in front of multiplier, divider and crypto unit of
// the out-of-order core: an instruction that goes in starts once, not before its
// operands are there and its unit is free, the oldest of these first and at
// once. It books one slot for its result, never the one of another instruction,
// and four cycles later the result is there: that of its own operands. After a
// flush nothing is heard of the instructions before it.
//
// Two places in the reorder buffer, any two, are watched (watch). So whatever is
// shown holds for every instruction. What the units compute is left to their
// testbenches. Here they have the timing of the real ones, the divider any time
// at all, and their result says who made it from what (stamp_t).
//
// Assumptions, all on inputs and built in by gating them, but not in the cycle of
// a flush: then uop_i says anything at all.
//   - an instruction for the queue comes only when a place is free
//   - its place in the reorder buffer is not that of one whose result is not there
//     yet, nor that of the other lane
//   - the vector unit multiplies from the third cycle on in which it is busy
// Of the operands only the lowest bits are free, the others are 0.
`default_nettype none
package fv_ooo_slow_pkg;
  typedef struct packed {
    logic [5:0] op;
    logic [1:0] a;
    logic [3:0] b;
  } stamp_t;
  function automatic logic [63:0] low(input stamp_t s);        return {32'd0, 1'b1, 19'd0, s}; endfunction
  function automatic logic [63:0] high(input stamp_t s);       return {32'd1, 20'd0, s}; endfunction
  function automatic logic [63:0] word(input stamp_t s);       return {~32'd0, 1'b1, 19'd0, s}; endfunction
  function automatic logic [63:0] by_crypto(input stamp_t s);  return {32'd2, 20'd0, s}; endfunction
  function automatic logic [63:0] by_aes(input stamp_t s);     return {32'd3, 20'd0, s}; endfunction
  function automatic logic [63:0] by_divider(input stamp_t s); return {32'd4, 20'd0, s}; endfunction
  function automatic logic is_clmul(input logic [5:0] op);
    return op inside {slop_bext_pkg::BOP_CLMUL, slop_bext_pkg::BOP_CLMULH, slop_bext_pkg::BOP_CLMULR};
  endfunction
endpackage

/* verilator lint_off UNUSEDSIGNAL */
module slop_mul_pipe import fv_ooo_slow_pkg::*; (
    input  wire          clk_i,
    input  wire          en_i,
    input  wire          mul_i,
    input  wire  [1:0]   funct3_i,
    input  wire          word_op_i,
    input  wire  [63:0]  a_i,
    input  wire  [63:0]  b_i,
    output logic [63:0]  lo_o,
    output logic [63:0]  hi_o,
    output logic [127:0] prod_o
);
  logic   m_q;
  stamp_t m_stamp_q, w_stamp_q;
  always_ff @(posedge clk_i)
    if (en_i) begin
      m_q <= mul_i;
      if (mul_i) m_stamp_q <= {2'b00, word_op_i, 1'b0, funct3_i, a_i[1:0], b_i[3:0]};
      if (m_q) w_stamp_q <= m_stamp_q;
    end
  assign prod_o = {high(w_stamp_q), low(w_stamp_q)};
endmodule

module slop_crypto_pipe import fv_ooo_slow_pkg::*; #(
    parameter bit FPGA_TIMING = 1'b0,
    parameter bit LATE        = 1'b0       // all but the carry-less multiply one cycle later
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         en_i,
    input  wire         kill_i,
    input  wire         req_i,
    input  wire  [5:0]  op_i,
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,
    output logic        busy_o,
    output logic [63:0] lo_o,
    output logic [63:0] hi_o
);
  logic        aes, clmul, m_aes_q;
  logic [2:0]  left_q;                   // cycles that a carry-less multiply still needs
  stamp_t      stamp, m_stamp_q, l_stamp_q, m_aes_stamp_q, w_aes_stamp_q;
  logic        l_clmul_q;
  logic [63:0] any;                      // anything, in every cycle
  assign aes = slop_bext_pkg::bop_wb(op_i);
  assign clmul = is_clmul(op_i);
  assign stamp = {op_i, a_i[1:0], b_i[3:0]};
  always_ff @(posedge clk_i) begin
    if (en_i) begin
      m_aes_q <= req_i && aes;
      if (req_i && aes) m_aes_stamp_q <= stamp;
      if (m_aes_q) w_aes_stamp_q <= m_aes_stamp_q;
      if (req_i && !aes) m_stamp_q <= stamp;
    end
    l_stamp_q <= m_stamp_q;
    l_clmul_q <= is_clmul(m_stamp_q.op);
    if (!rst_ni || kill_i) left_q <= '0;
    else if (en_i && req_i && clmul) left_q <= 3'd4;
    else if (left_q != '0) left_q <= left_q - 3'd1;
  end
  assign busy_o = left_q != '0;
  assign lo_o = (LATE && !l_clmul_q) ? by_crypto(l_stamp_q) : busy_o ? any : by_crypto(m_stamp_q);
  assign hi_o = by_aes(w_aes_stamp_q);
endmodule

module slop_muldiv_mc import fv_ooo_slow_pkg::*; #(
    parameter int unsigned COMB = 0,
    parameter int unsigned MUL = 1
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         req_i,
    input  wire         ack_i,
    input  wire         kill_i,
    input  wire  [2:0]  funct3_i,
    input  wire         word_op_i,
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,
    output logic        done_o,
    output logic [63:0] result_o
);
  logic        run_q, done_q;
  stamp_t      stamp_q;
  logic [64:0] any;                      // anything, in every cycle
  assign done_o = run_q && (done_q || any[64]);
  assign result_o = done_o ? by_divider(stamp_q) : any[63:0];
  always_ff @(posedge clk_i) begin
    if (!run_q && req_i) stamp_q <= {2'b00, word_op_i, funct3_i, a_i[1:0], b_i[3:0]};
    run_q <= rst_ni && req_i && !kill_i && !(done_o && ack_i);
    done_q <= done_o;
  end
endmodule
/* verilator lint_on UNUSEDSIGNAL */

module fv_ooo_slow
  import slop_ooo_pkg::*;
  import fv_ooo_slow_pkg::*;
#(
    parameter int unsigned PLACES = SLOWQ
) (
    input wire                          clk_i,
    input wire                          rst_ni,
    input wire flush_t                  flush_i,
    input wire uop_t  [NUM_LANES-1:0]   uop_i,
    input wire wait_t [NUM_LANES-1:0][1:0] wait_i,
    input wire places_t                 places_i,
    input wire won_t                    won_i,
    input wire wake_t                   wake_i,
    input wire [1:0]                    a_i,        // operands
    input wire [3:0]                    b_i,
    input wire                          vec_busy_i,
    input wire                          vec_req_i,
    input wire [1:0]                    vec_sgn_i,
    input wire [1:0]                    vec_a_i,
    input wire [3:0]                    vec_b_i,
    input wire rob_t  [1:0]             watch_i
);
  typedef enum logic [1:0] {MUL, DIV, CLMUL, SHORT} kind_e;       // as class_e of the unit
  function automatic kind_e kind_of(input logic [OP_W-1:0] op);
    if (!op[6]) return op[2] ? DIV : MUL;
    return (op[5:0] inside {slop_bext_pkg::BOP_CLMUL, slop_bext_pkg::BOP_CLMULH,
                            slop_bext_pkg::BOP_CLMULR}) ? CLMUL : SHORT;
  endfunction
  // The result that this operation must have.
  function automatic logic [63:0] result_of(input logic [OP_W-1:0] op, input logic [1:0] a,
                                            input logic [3:0] b);
    stamp_t mul, div;
    mul = {2'b00, op[3], 1'b0, op[1:0], a, b};
    div = {2'b00, op[3:0], a, b};
    if (op[6]) return slop_bext_pkg::bop_wb(op[5:0]) ? by_aes({op[5:0], a, b}) : by_crypto({op[5:0], a, b});
    if (op[2]) return by_divider(div);
    return op[3] ? word(mul) : (op[1:0] == 2'b00) ? low(mul) : high(mul);
  endfunction

  logic       started = 1'b0;
  rob_t [1:0] watch;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!started) watch <= {(watch_i[1] == watch_i[0]) ? ~watch_i[0] : watch_i[1], watch_i[0]};
  end

  pause_t       pause;
  slow_go_t     go;
  book_t        book;
  logic [63:0]  result;
  logic [127:0] vec_prod;

  // ---- What was followed so far, as of the last cycle; go says what started in it ----
  typedef struct packed {
    logic [OP_W-1:0] op;
    logic [3:0]      round;
    reg_t [1:0]      src;
    tag_t            dst;
  } insn_t;
  typedef struct packed {                        // as need_t of the unit
    logic [NUM_LANES-1:0][ALUQ-1:0] alu;
    logic                           load, hold, m2;
  } need_t;
  // An operand: it waits for this ALU instruction, or load, and what is announced now.
  function automatic need_t need_of(input logic [NUM_LANES-1:0][ALUQ-1:0] alu, input logic load, input tag_t tag);
    return '{alu: alu, load: load,
             hold: load && !(wake_i.bet && wake_i.bet_won && ({wake_i.bet_fp, wake_i.bet_tag} == {1'b0, tag})),
             m2: {wake_i.m2_fp, wake_i.m2_tag} == {1'b0, tag}};
  endfunction
  // Its data are not there, although what was in M2 may have come.
  function automatic logic is_late(input need_t n);
    return n.load && !(n.m2 && wake_i.sure);
  endfunction
  insn_t [1:0]      insn_q, insn_d;
  need_t [1:0][1:0] need_q, need_d;
  logic  [1:0]      queue_q;                     // was in the queue
  logic  [1:0]      runs_q;                      // started earlier than that, and has no slot
  logic             first_q;                     // watch[0] came before watch[1]
  logic  [1:0]      ready, ready_q;              // had its operands and a free unit
  logic  [2:0]      count_q;
  logic  [1:0]      starts, here, books, enters;
  logic  [1:0]      x_q;                         // started two cycles ago
  logic  [1:0][4:1] booked_q;                    // so many cycles ago,
  kind_e [1:0]      kind_q;                      // by this kind of instruction,
  logic  [1:0]      aes_q;
  logic  [1:0][63:0] want_q;                     // and this must be its result
  // Units
  logic             go_clmul, go_div, go_fixed;
  logic  [6:2]      clmul_q;                     // a carry-less multiply started so many cycles ago
  logic  [1:0][4:2] mine_q;                      // and it was this one
  logic             div_q, div_busy, book_div, book_div_q;
  logic  [2:1]      vec_busy_q;
  logic             pause_q, flush_q;
  logic  [2:1]      vec_req_q;
  stamp_t [2:1]     vec_stamp_q;

  always_comb begin
    go_clmul = go.valid && (kind_of(go.op) == CLMUL);
    go_div   = go.valid && (kind_of(go.op) == DIV);
    go_fixed = go.valid && (kind_of(go.op) inside {MUL, SHORT});
    book_div = book.valid && !go_fixed && !clmul_q[4];
    div_busy = go_div || div_q;
    for (int k = 0; k < 2; k++) begin
      starts[k] = go.valid && (go.rob == watch[k]);
      here[k] = queue_q[k] && !starts[k];
      books[k] = book.valid && (book.rob == watch[k]);
      ready[k] = here[k];
      for (int s = 0; s < 2; s++)
        ready[k] &= ((need_q[k][s].alu & ~won_i) == '0) && !(need_q[k][s].hold && is_late(need_q[k][s]));
      unique case (kind_of(insn_q[k].op))
        MUL:     ready[k] &= !vec_busy_i && !clmul_q[3];
        DIV:     ready[k] &= !div_busy;
        default: ready[k] &= !go_clmul && (clmul_q[4:2] == '0);
      endcase
    end
  end

  // ---- Inputs ----
  uop_t [NUM_LANES-1:0] uop;
  logic [2:0]           count;                   // now in the queue
  logic                 vec_req, first_d;
  always_comb begin
    logic [2:0] used;
    count = count_q - 3'(go.valid);
    used = count;
    uop = uop_i;
    enters = '0;
    first_d = first_q;
    insn_d = insn_q;
    need_d = need_q;
    vec_req = vec_req_i && vec_busy_i && (&vec_busy_q);
    for (int k = 0; k < 2; k++)
      for (int s = 0; s < 2; s++)
        need_d[k][s] = need_of(need_q[k][s].alu & ~places_i.gone, is_late(need_q[k][s]), insn_q[k].src[s].tag);
    if (!flush_i.valid)
      for (int l = 0; l < int'(NUM_LANES); l++)
        if (uop_i[l].d.unit == U_SLOW) begin
          uop[l].d.valid &= used < 3'(PLACES);
          if ((l > 0) && uop[0].d.valid && (uop_i[0].d.unit == U_SLOW) && (uop_i[0].rob == uop_i[l].rob))
            uop[l].d.valid = 1'b0;
          for (int k = 0; k < 2; k++)
            if ((uop_i[l].rob == watch[k]) && (queue_q[k] || runs_q[k] || (booked_q[k][3:1] != '0)))
              uop[l].d.valid = 1'b0;
          used += 3'(uop[l].d.valid);
          for (int k = 0; k < 2; k++)
            if (uop[l].d.valid && (uop_i[l].rob == watch[k])) begin
              enters[k] = 1'b1;
              first_d = (k == 1) ? here[0] || enters[0] : 1'b0;
              insn_d[k] = '{op: uop_i[l].d.op, round: uop_i[l].d.use_konst ? uop_i[l].d.konst[3:0] : '0,
                            src: '0, dst: uop_i[l].d.writes ? uop_i[l].dst.tag : '0};
              for (int s = 0; s < 2; s++) begin
                insn_d[k].src[s].bank = uop_i[l].src[s].from.bank;
                insn_d[k].src[s].tag = uop_i[l].src[s].used ? uop_i[l].src[s].from.tag : '0;
                need_d[k][s] = need_of(wait_i[l][s].place, wait_i[l][s].load, insn_d[k].src[s].tag);
              end
            end
        end
  end
  slop_ooo_slow #(.PLACES(PLACES)) dut (
      .clk_i, .rst_ni, .rst_soon_i(1'b0), .flush_i, .uop_i(uop), .wait_i, .places_i, .won_i, .wake_i,
      .pause_o(pause), .go_o(go), .opnd_i({{60'd0, b_i}, {62'd0, a_i}}), .book_o(book), .result_o(result), .vec_busy_i,
      .vec_req_i(vec_req), .vec_sgn_i, .vec_a_i({62'd0, vec_a_i}), .vec_b_i({60'd0, vec_b_i}),
      .vec_prod_o(vec_prod));

  always_ff @(posedge clk_i) begin
    insn_q <= insn_d;
    need_q <= need_d;
    first_q <= first_d;
    vec_stamp_q <= {vec_stamp_q[1], stamp_t'({2'b00, 1'b0, 1'b0, vec_sgn_i, vec_a_i, vec_b_i})};
    for (int k = 0; k < 2; k++) begin
      if (x_q[k])
        want_q[k] <= result_of(insn_q[k].op, a_i, b_i | (insn_q[k].op[6] ? insn_q[k].round : 4'd0));
      if (books[k]) begin
        kind_q[k] <= kind_of(insn_q[k].op);
        aes_q[k] <= slop_bext_pkg::bop_wb(insn_q[k].op[5:0]);
      end
    end
    vec_busy_q <= {vec_busy_q[1], vec_busy_i};
    vec_req_q  <= {vec_req_q[1], vec_req};
    pause_q    <= pause.alu;
    flush_q    <= flush_i.valid;
    ready_q    <= ready;
    if (!rst_ni || flush_i.valid) begin
      {queue_q, runs_q, count_q, x_q, booked_q, clmul_q, mine_q, div_q, book_div_q} <= '0;
      ready_q <= '0;
      if (!rst_ni) {vec_busy_q, vec_req_q, pause_q, flush_q} <= '0;
    end else begin
      queue_q    <= here | enters;
      runs_q     <= (runs_q | starts) & ~books;
      x_q        <= starts;
      count_q    <= count + 3'(uop[0].d.valid && (uop[0].d.unit == U_SLOW)) +
                    3'(uop[1].d.valid && (uop[1].d.unit == U_SLOW));
      clmul_q    <= {clmul_q[5:2], go_clmul};
      div_q      <= div_busy && !book_div_q;
      book_div_q <= book_div;
      for (int k = 0; k < 2; k++) begin
        booked_q[k] <= {booked_q[k][3:1], books[k]};
        mine_q[k]   <= {mine_q[k][3:2], go_clmul && starts[k]};
      end
    end
  end

  // ---- What must hold ----
  logic same_ok, start_ok, oldest_ok, prompt_ok, only_ok, slot_ok, book_ok, result_ok;
  always_comb begin
    same_ok = 1'b1;
    start_ok = 1'b1;
    prompt_ok = 1'b1;
    only_ok = 1'b1;
    book_ok = 1'b1;
    slot_ok = 1'b1;
    result_ok = 1'b1;
    oldest_ok = !(starts[0] && ready_q[1] && !first_q) && !(starts[1] && ready_q[0] && first_q);
    for (int k = 0; k < 2; k++) begin
      kind_e kind;
      kind = kind_of(insn_q[k].op);
      if (starts[k]) begin
        start_ok &= ready_q[k];
        same_ok &= {go.op, go.src, go.dst} == {insn_q[k].op, insn_q[k].src, insn_q[k].dst};
      end
      if (ready[k]) prompt_ok &= pause.alu;
      // One slot, at its time, and none for anything else.
      if (books[k])
        only_ok &= (kind == CLMUL) ? mine_q[k][4] : (kind == DIV) ? runs_q[k] && !x_q[k] : starts[k];
      if (books[k]) book_ok &= book.dst == {1'b0, BANK_W'(BANK_L), insn_q[k].dst};
      if ((go_fixed && starts[k]) || mine_q[k][4] ||
          (runs_q[k] && (kind == DIV) && dut.u_div.done_o && !go_fixed && !clmul_q[4])) slot_ok &= books[k];
      if (booked_q[k][4]) result_ok &= result == want_q[k];
    end
  end
  always_comb if (started && rst_ni) begin
    a_pause:  assert (flush_q || (go.valid == pause_q));
    a_flush:  assert (!flush_q || !(go.valid || book.valid || pause.alu));
    a_start:  assert (start_ok);
    a_same:   assert (same_ok);
    a_oldest: assert (oldest_ok);
    a_prompt: assert (prompt_ok);
    a_only:   assert (only_ok);
    a_slot:   assert (slot_ok);
    a_book:   assert (book_ok);
    a_result: assert (result_ok);
    a_vector: assert (!vec_req_q[2] || (vec_prod == {high(vec_stamp_q[2]), low(vec_stamp_q[2])}));
    c_full:   cover ((count == 3'(PLACES)) && !pause.alu);
    c_two:    cover ((count_q == 3'd2) && (&enters));
    c_passes: cover (starts[1] && here[0] && first_q);
    c_taken:  cover (here[0] && (kind_of(insn_q[0].op) == MUL) && !vec_busy_i && clmul_q[3] && !pause.alu);
    c_waits:  cover (go_fixed && runs_q[0] && (kind_of(insn_q[0].op) == DIV) && dut.u_div.done_o);
    c_clmul:  cover (booked_q[0][4] && (kind_q[0] == CLMUL));
    c_div:    cover (booked_q[0][4] && (kind_q[0] == DIV) && go_div);
    c_aes:    cover (booked_q[0][4] && aes_q[0] && (kind_q[0] == SHORT) && booked_q[1][3] &&
                     (kind_q[1] == MUL));
    c_flush:  cover (flush_i.valid && runs_q[0] && (kind_of(insn_q[0].op) == DIV) && here[1] &&
                     uop[0].d.valid);
    c_vector: cover (vec_req_q[2] && starts[0] && (kind_of(insn_q[0].op) == SHORT));
  end

  // ---- How the unit keeps it, for the induction ----
  // Not promises to the outside: they are proven like the rest.
  localparam int FROM_LOW = 1, FROM_HIGH = 2, FROM_WORD = 3, FROM_AES = 4, FROM_SHORT = 5, FROM_CLMUL = 6,
                 FROM_DIV = 7;                   // from_e of the unit
  logic [1:0][PLACES-1:0] at;                    // the watched ones in the queue
  logic [3:1]             div_slot;              // its slot was booked so many cycles ago
  logic                   entry_ok, order_ok, kinds_ok, crypto_ok, div_ok, runs_ok, slots_ok, data_ok;
  always_comb begin
    kinds_ok = 1'b1;
    order_ok = 1'b1;
    entry_ok = 1'b1;
    for (int i = 0; i < int'(PLACES); i++) begin
      if (dut.valid_q[i] || (dut.go_q && dut.at_q[i]))
        kinds_ok &= 2'(dut.item_q[i].cls) == 2'(kind_of(dut.item_q[i].op));
      for (int j = i + 1; j < int'(PLACES); j++)
        for (int m = j + 1; m < int'(PLACES); m++)
          if (dut.valid_q[i] && dut.valid_q[j] && dut.valid_q[m])
            order_ok &= (dut.before_q[i][j] != dut.before_q[j][m]) || (dut.before_q[i][m] == dut.before_q[i][j]);
      for (int k = 0; k < 2; k++) begin
        at[k][i] = dut.valid_q[i] && (dut.item_q[i].rob == watch[k]);
        if (at[k][i])
          entry_ok &= ({dut.item_q[i].op, dut.item_q[i].round, dut.item_q[i].src, dut.item_q[i].dst} ==
                       insn_q[k]) && (dut.need_q[i] == need_q[k]);
        if (dut.go_q && dut.at_q[i] && starts[k]) entry_ok &= dut.item_q[i].round == insn_q[k].round;
      end
    end
    for (int k = 0; k < 2; k++) entry_ok &= $onehot0(at[k]) && (here[k] == (at[k] != '0));
    for (int i = 0; i < int'(PLACES); i++)
      for (int j = i + 1; j < int'(PLACES); j++) begin
        if (at[0][i] && at[1][j]) order_ok &= dut.before_q[i][j] == first_q;
        if (at[1][i] && at[0][j]) order_ok &= dut.before_q[i][j] == !first_q;
      end
  end
  always_comb begin
    logic go_crypto;
    go_crypto = go.valid && go.op[6];
    // The carry-less multiply keeps the others out of its unit.
    crypto_ok = (dut.clmul_q == {clmul_q[4:2], go_clmul}) && $onehot0({clmul_q[4:2], go_clmul}) &&
                $onehot0(clmul_q) && !(go_crypto && (clmul_q[5:2] != '0)) &&
                !(dut.x_crypto_q && (clmul_q[6:3] != '0)) &&
                (clmul_q[2] == (dut.x_crypto_q && (kind_of({1'b1, dut.x_op_q}) == CLMUL))) &&
                (dut.u_crypto.left_q == (clmul_q[3] ? 3'd4 : clmul_q[4] ? 3'd3 : clmul_q[5] ? 3'd2 :
                                         clmul_q[6] ? 3'd1 : 3'd0)) &&
                (!dut.x_mul_q || !vec_busy_q[2]) &&
                !(go.valid && (kind_of(go.op) == MUL) && vec_busy_q[1]) &&
                (!clmul_q[4] || !go_fixed);
    // The divider: in G, in X, then it runs until its result is taken.
    for (int j = 1; j <= 3; j++) div_slot[j] = 3'(dut.from_q[j]) == 3'(FROM_DIV);
    div_ok = (dut.div_q == div_busy) && (book_div_q == div_slot[1]) && $onehot0(div_slot) &&
             (dut.u_div.run_q == dut.div_runs_q) && (!dut.div_runs_q || div_q || (div_slot[3:2] != '0)) &&
             (!dut.x_div_q || (div_q && !go_div && !dut.div_runs_q && (div_slot == '0))) &&
             (!(div_busy && !go_div) || dut.x_div_q || dut.div_runs_q) &&
             !(go_div && dut.div_runs_q && !div_slot[3]) && (!div_slot[2] || !div_busy) &&
             (!div_slot[1] || div_q) && (!div_slot[3] || !(dut.x_div_q || div_q)) &&
             ((div_slot == '0) || (dut.div_runs_q && dut.u_div.done_q)) && !(go_div && div_q);
  end
  always_comb begin
    runs_ok = 1'b1;
    slots_ok = !(|(booked_q[0] & booked_q[1]));
    data_ok = 1'b1;
    for (int k = 0; k < 2; k++) begin
      kind_e kind;
      kind = kind_of(insn_q[k].op);
      runs_ok &= !(queue_q[k] && runs_q[k]) && (queue_q[k] || !ready_q[k]) &&
                 $onehot0(mine_q[k]) && ((mine_q[k] & ~clmul_q[4:2]) == '0) &&
                 ((mine_q[k] == '0) || (runs_q[k] && (kind == CLMUL)));
      // Nobody else in a unit has the place of a watched one.
      if (clmul_q[4:2] != '0) runs_ok &= (dut.clmul_rob_q == watch[k]) == (mine_q[k] != '0);
      if (div_q && (div_slot == '0)) runs_ok &= (dut.div_rob_q == watch[k]) == (runs_q[k] && (kind == DIV));
      if (x_q[k]) runs_ok &= (dut.x_op_q == insn_q[k].op[5:0]) && (dut.x_round_q == insn_q[k].round) &&
                             (dut.x_mul_q == (kind == MUL)) && (dut.x_div_q == (kind == DIV)) &&
                             (dut.x_crypto_q == insn_q[k].op[6]) && (runs_q[k] || booked_q[k][1]);
      if (runs_q[k]) begin
        runs_ok &= (kind == DIV) || ((kind == CLMUL) && (mine_q[k] != '0));
        if (kind == CLMUL) runs_ok &= (dut.clmul_rob_q == watch[k]) && (dut.clmul_dst_q == insn_q[k].dst) &&
                                      (mine_q[k][2] == x_q[k]);
        if (kind == DIV) begin
          runs_ok &= div_q && !go_div && (div_slot == '0) && (dut.div_rob_q == watch[k]) &&
                     (dut.div_dst_q == insn_q[k].dst) && (dut.x_div_q == x_q[k]);
          if (!x_q[k]) data_ok &= want_q[k] == by_divider(dut.u_div.stamp_q);
        end
        if ((kind == CLMUL) && !x_q[k])
          data_ok &= (want_q[k] == by_crypto(dut.u_crypto.m_stamp_q)) && is_clmul(dut.u_crypto.m_stamp_q.op);
      end
      slots_ok &= $onehot0(booked_q[k]) && ((booked_q[k] == '0) || !(queue_q[k] || runs_q[k]));
      if (booked_q[k][1]) slots_ok &= (kind_q[k] inside {MUL, SHORT}) == x_q[k];
      if (booked_q[k][1] && x_q[k])
        slots_ok &= (kind_q[k] == kind) && (aes_q[k] == slop_bext_pkg::bop_wb(insn_q[k].op[5:0]));
      if (x_q[k] && !runs_q[k]) slots_ok &= booked_q[k][1] && (kind inside {MUL, SHORT});
      for (int j = 1; j <= 3; j++) begin
        stamp_t s;                               // in the multiplier
        s = (j == 2) ? dut.u_mul.m_stamp_q : dut.u_mul.w_stamp_q;
        if (booked_q[k][j])
          unique case (kind_q[k])
            MUL: begin
              if (j == 1) slots_ok &= 3'(dut.from_q[j]) == 3'(insn_q[k].op[3] ? FROM_WORD :
                                                              (insn_q[k].op[1:0] == 2'b00) ? FROM_LOW : FROM_HIGH);
              else begin
                slots_ok &= 3'(dut.from_q[j]) inside {3'(FROM_LOW), 3'(FROM_HIGH), 3'(FROM_WORD)};
                if (j == 2) slots_ok &= dut.u_mul.m_q;
                data_ok &= want_q[k] == ((3'(dut.from_q[j]) == 3'(FROM_LOW)) ? low(s) :
                                         (3'(dut.from_q[j]) == 3'(FROM_WORD)) ? word(s) : high(s));
              end
            end
            SHORT: begin
              slots_ok &= 3'(dut.from_q[j]) == 3'(aes_q[k] ? FROM_AES : FROM_SHORT);
              if (j == 2) begin
                slots_ok &= (clmul_q[6:3] == '0) && (!aes_q[k] || dut.u_crypto.m_aes_q);
                data_ok &= want_q[k] == (aes_q[k] ? by_aes(dut.u_crypto.m_aes_stamp_q)
                                                  : by_crypto(dut.u_crypto.m_stamp_q)) &&
                           (aes_q[k] || !is_clmul(dut.u_crypto.m_stamp_q.op));
              end
              if (j == 3) data_ok &= want_q[k] == (aes_q[k] ? by_aes(dut.u_crypto.w_aes_stamp_q)
                                                            : by_crypto(dut.u_crypto.l_stamp_q)) &&
                                     (aes_q[k] || !dut.u_crypto.l_clmul_q);
            end
            CLMUL: begin
              slots_ok &= (3'(dut.from_q[j]) == 3'(FROM_CLMUL)) &&
                          ((j == 3) ? (clmul_q[6:3] == '0) : clmul_q[4+j]) &&
                          !(dut.x_crypto_q && (j != 3)) && !((j == 1) && go.valid && go.op[6]);
              data_ok &= (want_q[k] == by_crypto(dut.u_crypto.m_stamp_q)) &&
                         is_clmul(dut.u_crypto.m_stamp_q.op) && ((j != 3) || dut.u_crypto.l_clmul_q);
            end
            DIV: begin
              slots_ok &= div_slot[j];
              data_ok &= (want_q[k] == by_divider(dut.u_div.stamp_q)) && ((j == 1) || (dut.quot_q == want_q[k]));
            end
          endcase
      end
    end
  end
  always_comb if (started) h_watch: assert (watch[0] != watch[1]);
  always_comb if (started && rst_ni) begin
    h_count:  assert ((count_q == 3'($countones(dut.valid_q)) + 3'(go.valid)) && (count_q <= 3'(PLACES)));
    h_go:     assert (!dut.go_q || ($onehot(dut.at_q) && ((dut.at_q & dut.valid_q) == '0)));
    h_kinds:  assert (kinds_ok);
    h_order:  assert (order_ok);
    h_entry:  assert (entry_ok);
    h_crypto: assert (crypto_ok);
    h_div:    assert (div_ok);
    h_runs:   assert (runs_ok);
    h_slots:  assert (slots_ok);
    h_data:   assert (data_ok);
    h_vector: assert (!vec_req_q[1] || (dut.u_mul.m_q && (dut.u_mul.m_stamp_q == vec_stamp_q[1])));
  end
endmodule
`default_nettype wire
