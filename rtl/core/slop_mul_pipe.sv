// RV64M multiplier that moves with the pipeline (#135).
//
// A multiply does not hold EX. It is sampled as it leaves EX. The low
// half (MUL, MULW) is complete in MEM, like a load's data. The whole
// product leaves MEM as three numbers, which are added in WB:
//
//   EX   operands sampled at the end                       (en_i)
//   MEM  twelve products, counted into three numbers;
//        lo_o = result of MUL, MULW                        (en_i)
//   WB   hi_o = result of MULH, MULHSU, MULHU
//
// en_i is the pipeline-register enable, so the stages here always hold
// the operands and products of the instructions in MEM and WB. Validity,
// squashes and the destination are the pipeline's business: this unit
// has no state of its own and computes on whatever passes by, except
// that mul_i keeps the registers still when no multiply does.
//
// funct3_i[1:0]: 00 MUL, 01 MULH, 10 MULHSU, 11 MULHU. word_op_i: MULW.
// The vector unit's integer multiplies (#112) use the same stages
// while it holds EX: the core feeds its operands, enables the registers
// and hands it prod_o.
//
// The divider is slop_muldiv_mc.
`default_nettype none
module slop_mul_pipe (
    input  wire         clk_i,
    input  wire         en_i,
    input  wire         mul_i,        // a multiply is in EX
    input  wire  [1:0]  funct3_i,
    input  wire         word_op_i,
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,
    output logic [63:0] lo_o,         // MUL, MULW in MEM
    output wire  [63:0] hi_o,         // MULH, MULHSU, MULHU in WB
    output wire  [127:0] prod_o       // the same, whole product
);

  // MEM: operands, extended to 65 bits (MULH both signed, MULHSU a
  // signed, others unsigned: the low half does not depend on it).
  // No reset, so that they can be the input registers of the DSP blocks.
  logic        m_mul_q, m_word_q;
  logic [64:0] m_a_q, m_b_q;
  // WB: three numbers. Their sum is the product.
  logic [127:0] w_ones_q, w_twos_q, w_fours_q;

  // Twelve parts, one DSP block each: a in 26, 26 and 13 bits, b in 17, 17, 17
  // and 14. Only the top parts have a sign.
  logic signed [26:0] a [3];
  logic signed [17:0] b [4];
  /* verilator lint_off UNUSEDSIGNAL */  // the two bits above a part without a sign are 0
  logic signed [44:0] p [3][4];
  /* verilator lint_on UNUSEDSIGNAL */
  assign a[0] = {1'b0, m_a_q[25:0]};
  assign a[1] = {1'b0, m_a_q[51:26]};
  assign a[2] = 27'($signed(m_a_q[64:52]));
  assign b[0] = {1'b0, m_b_q[16:0]};
  assign b[1] = {1'b0, m_b_q[33:17]};
  assign b[2] = {1'b0, m_b_q[50:34]};
  assign b[3] = 18'($signed(m_b_q[64:51]));
  for (genvar i = 0; i < 3; i++) begin : g_a
    for (genvar j = 0; j < 4; j++) begin : g_b
      assign p[i][j] = a[i] * b[j];
    end
  end

  // They lie in six rows without a gap, for 26 + 17 = 43. So no DSP block waits for
  // another one, and one LUT level counts the ones in each column. A sign s in bit n
  // weighs -s * 2^n, which is !s * 2^n - 2^n. The sum of all these -2^n is Signs, in
  // bits 92 and above, where the last two rows end. These two have theirs in bit 91.
  localparam logic [35:0] Signs = -((36'd1 << 24) + (36'd1 << 23) + (36'd1 << 6) + 36'd1);
  logic [127:0] r [6];
  logic [127:0] s0, s1, c0, c1, ones, twos, fours;
  assign r[0] = {12'd0, !p[2][2][44], p[2][2][28:0], p[1][1][42:0], p[0][0][42:0]};
  assign r[1] = {p[2][3][24:0], p[1][2][42:0], p[0][1][42:0], 17'd0};
  assign r[2] = {11'd0, !p[1][3][44], p[1][3][38:0], p[0][2][42:0], 34'd0};
  assign r[3] = {29'd0, !p[2][1][44], p[2][1][28:0], p[1][0][42:0], 26'd0};
  assign r[4] = {Signs, !p[0][3][44], p[0][3][39:0], 51'd0};
  assign r[5] = {36'd0, !p[2][0][44], p[2][0][38:0], 52'd0};
  assign s0 = r[0] ^ r[1] ^ r[2];
  assign s1 = r[3] ^ r[4] ^ r[5];
  assign c0 = (r[0] & r[1]) | (r[0] & r[2]) | (r[1] & r[2]);
  assign c1 = (r[3] & r[4]) | (r[3] & r[5]) | (r[4] & r[5]);
  assign ones  = s0 ^ s1;
  assign twos  = c0 ^ c1 ^ (s0 & s1);
  assign fours = (c0 & c1) | (c0 & s0 & s1) | (c1 & s0 & s1);

  logic [63:0]  lo;
  logic [127:0] prod;
  assign lo = ones[63:0] + (twos[63:0] << 1) + (fours[63:0] << 2);
  assign lo_o = m_word_q ? {{32{lo[31]}}, lo[31:0]} : lo;

  // No reset: a result is only used after its multiply went through.
  always_ff @(posedge clk_i) begin
    if (en_i) begin
      m_mul_q <= mul_i;
      if (mul_i) begin
        m_word_q <= word_op_i;
        m_a_q    <= {(funct3_i[0] ^ funct3_i[1]) && a_i[63], a_i};
        m_b_q    <= {(funct3_i == 2'b01) && b_i[63], b_i};
      end
      if (m_mul_q) {w_ones_q, w_twos_q, w_fours_q} <= {ones, twos, fours};
    end
  end

  assign prod = w_ones_q + (w_twos_q << 1) + (w_fours_q << 2);
  assign hi_o = prod[127:64];
  assign prod_o = prod;

`ifndef SYNTHESIS
  // Every result must equal the combinational reference on the
  // operands sampled in EX.
  logic        chk_mv, chk_wv, chk_mw, chk_ww;
  logic [1:0]  chk_mf, chk_wf;
  logic [63:0] chk_lo, chk_ma, chk_mb, chk_wa, chk_wb, chk_ref, chk_got;
  assign chk_got = (chk_wf == 2'b00) ? chk_lo : hi_o;
  initial begin
    chk_mv = 1'b0;
    chk_wv = 1'b0;
  end
  always @(posedge clk_i) begin
    if (en_i) begin
      chk_mv <= mul_i;
      chk_wv <= chk_mv;
      chk_lo <= lo_o;
      chk_mf <= funct3_i;  chk_mw <= word_op_i;  chk_ma <= a_i;     chk_mb <= b_i;
      chk_wf <= chk_mf;    chk_ww <= chk_mw;     chk_wa <= chk_ma;  chk_wb <= chk_mb;
    end
    if (chk_wv && (chk_got != chk_ref))
      $error("slop_mul_pipe: f3=%0d w=%0d a=%h b=%h: got %h, ref %h",
             chk_wf, chk_ww, chk_wa, chk_wb, chk_got, chk_ref);
  end
  slop_muldiv u_ref (
      .funct3_i  ({1'b0, chk_wf}),
      .word_op_i (chk_ww),
      .a_i       (chk_wa),
      .b_i       (chk_wb),
      .result_o  (chk_ref)
  );
`endif
endmodule
`default_nettype wire
