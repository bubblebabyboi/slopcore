// slop_ooo_slow alone, with registers in front of it and behind what other
// blocks use in the same cycle, so that a timing tool sees one cycle from
// register to register, and with a port for each field that it uses, so that a
// testbench needs no layout of the structs (#190).
`default_nettype none
module slop_ooo_slow_top
  import slop_ooo_pkg::*;
#(
    parameter int FPGA_TIMING = 0
) (
    input  wire                                           clk_i,
    input  wire                                           rst_ni,
    input  wire                                           flush_i,
    input  wire  [NUM_LANES-1:0]                          in_valid_i,
    input  wire  [NUM_LANES-1:0][2:0]                     in_unit_i,
    input  wire  [NUM_LANES-1:0][ROB_W:0]                 in_rob_i,
    input  wire  [NUM_LANES-1:0][OP_W-1:0]                in_op_i,
    input  wire  [NUM_LANES-1:0]                          in_use_konst_i,
    input  wire  [NUM_LANES-1:0][63:0]                    in_konst_i,
    input  wire  [NUM_LANES-1:0]                          in_writes_i,
    input  wire  [NUM_LANES-1:0][REG_W-1:0]               in_dst_i,
    input  wire  [NUM_LANES-1:0][1:0]                     in_used_i,
    input  wire  [NUM_LANES-1:0][1:0][BANK_W-1:0]         in_bank_i,
    input  wire  [NUM_LANES-1:0][1:0][REG_W-1:0]          in_tag_i,
    input  wire  [NUM_LANES-1:0][1:0][NUM_LANES*ALUQ-1:0] in_place_i,
    input  wire  [NUM_LANES-1:0][1:0]                     in_load_i,
    input  wire  [NUM_LANES*ALUQ-1:0]                     won_i,
    input  wire  [NUM_LANES*ALUQ-1:0]                     gone_i,
    input  wire                                           bet_i,
    input  wire                                           bet_won_i,
    input  wire                                           bet_fp_i,
    input  wire  [REG_W-1:0]                              bet_tag_i,
    input  wire                                           m2_fp_i,
    input  wire  [REG_W-1:0]                              m2_tag_i,
    input  wire                                           sure_i,
    input  wire                                           sure_fp_i,
    input  wire  [REG_W-1:0]                              sure_tag_i,
    input  wire  [1:0][63:0]                              opnd_i,
    input  wire                                           vec_busy_i,
    input  wire                                           vec_req_i,
    input  wire  [1:0]                                    vec_sgn_i,
    input  wire  [63:0]                                   vec_a_i,
    input  wire  [63:0]                                   vec_b_i,
    output logic                                          pause_o,       // one cycle late,
    output logic                                          book_valid_o,  // and so is the booking
    output logic [ROB_W:0]                                book_rob_o,
    output logic                                          book_fp_o,
    output logic [BANK_W-1:0]                             book_bank_o,
    output logic [REG_W-1:0]                              book_tag_o,
    output wire                                           go_valid_o,
    output wire  [ROB_W:0]                                go_rob_o,
    output wire  [OP_W-1:0]                               go_op_o,
    output wire  [1:0][BANK_W-1:0]                        go_bank_o,
    output wire  [1:0][REG_W-1:0]                         go_tag_o,
    output wire  [REG_W-1:0]                              go_dst_o,
    output wire  [63:0]                                   result_o,
    output wire  [127:0]                                  vec_prod_o
);
  uop_t    [NUM_LANES-1:0]      uop, uop_q;
  wait_t   [NUM_LANES-1:0][1:0] waits, waits_q;
  flush_t                       flush_q;
  places_t                      places_q;
  won_t                         won_q;
  wake_t                        wake_q;
  logic    [1:0][63:0]          opnd_q;
  logic                         vec_busy_q, vec_req_q;
  logic    [1:0]                vec_sgn_q;
  logic    [63:0]               vec_a_q, vec_b_q;
  slow_go_t                     go;
  /* verilator lint_off UNUSEDSIGNAL */       // mem
  pause_t                       pause;
  /* verilator lint_on UNUSEDSIGNAL */
  book_t                        book;
  always_comb begin
    uop = '0;
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      uop[l].d.valid     = in_valid_i[l];
      uop[l].d.unit      = unit_e'(in_unit_i[l]);
      uop[l].d.op        = in_op_i[l];
      uop[l].d.use_konst = in_use_konst_i[l];
      uop[l].d.konst     = in_konst_i[l];
      uop[l].d.writes    = in_writes_i[l];
      uop[l].rob         = in_rob_i[l];
      uop[l].dst         = '{fp: 1'b0, bank: BANK_W'(BANK_L), tag: in_dst_i[l]};
      for (int s = 0; s < 2; s++) begin
        uop[l].src[s] = '{used: in_used_i[l][s], pair: 1'b0,
                          from: '{fp: 1'b0, bank: in_bank_i[l][s], tag: in_tag_i[l][s]}};
        waits[l][s] = '{place: in_place_i[l][s], load: in_load_i[l][s]};
      end
    end
  end
  always_ff @(posedge clk_i) begin
    uop_q      <= uop;
    waits_q    <= waits;
    flush_q    <= '{valid: flush_i, default: '0};
    places_q   <= '{started: '1, gone: gone_i};  // started: may be a bet, so it must not count
    won_q      <= won_i;
    wake_q     <= '{bet: bet_i, bet_won: bet_won_i, bet_fp: bet_fp_i, bet_tag: bet_tag_i,
                    m2_fp: m2_fp_i, m2_tag: m2_tag_i,
                    sure: sure_i, sure_fp: sure_fp_i, sure_tag: sure_tag_i};
    opnd_q     <= opnd_i;
    vec_busy_q <= vec_busy_i;
    vec_req_q  <= vec_req_i;
    vec_sgn_q  <= vec_sgn_i;
    vec_a_q    <= vec_a_i;
    vec_b_q    <= vec_b_i;
    pause_o    <= pause.alu;
    {book_valid_o, book_rob_o, book_fp_o, book_bank_o, book_tag_o} <= book;
  end
  slop_ooo_slow #(.FPGA_TIMING(FPGA_TIMING != 0)) u_slow (
      .clk_i, .rst_ni, .rst_soon_i(1'b0), .flush_i(flush_q), .uop_i(uop_q), .wait_i(waits_q),
      .places_i(places_q), .won_i(won_q), .wake_i(wake_q), .pause_o(pause), .go_o(go), .opnd_i(opnd_q), .book_o(book), .result_o,
      .vec_busy_i(vec_busy_q), .vec_req_i(vec_req_q), .vec_sgn_i(vec_sgn_q), .vec_a_i(vec_a_q),
      .vec_b_i(vec_b_q), .vec_prod_o);
  assign {go_valid_o, go_rob_o, go_op_o, go_dst_o} = {go.valid, go.rob, go.op, go.dst};
  for (genvar s = 0; s < 2; s++) begin : g_src
    assign go_bank_o[s] = go.src[s].bank;
    assign go_tag_o[s] = go.src[s].tag;
  end
endmodule
`default_nettype wire
