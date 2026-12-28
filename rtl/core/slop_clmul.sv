// The carry-less multiplies (Zbc: CLMUL, CLMULH, CLMULR) of
// slop_crypto_pipe, a new one every cycle (#240).
//
// Only the half of the product that is asked for is computed. For
// CLMULH and CLMULR the operands come in reversed bit order, which
// turns their half into the low one, and the result is reversed back.
//
//   en_i      x_i, y_i and rev_i are a multiply, and the pipeline moves
//   result_o  ready in the next cycle, holds until the next multiply
//
// Bit i of the low half is the XOR of i + 1 products of two bits. They
// are added in groups of 18, so that a group takes two levels of LUTs, and
// at most four groups per bit are kept in registers. A bit and the one that
// takes its place in reversed order have five groups together, which leaves
// one LUT behind the registers.
`default_nettype none
module slop_clmul (
    input  wire         clk_i,
    input  wire         en_i,
    input  wire         rev_i,        // CLMULH, CLMULR
    input  wire  [63:0] x_i,
    input  wire  [63:0] y_i,
    output logic [63:0] result_o
);

  logic [71:0]      x;                // zeros above, for the last group
  logic [134:0]     yr;               // y_i in reversed order, too
  logic [63:0][3:0] part, part_q;
  logic             rev_q;
  always_comb begin
    x = {8'd0, x_i};
    yr = '0;
    for (int i = 0; i < 64; i++) yr[i] = y_i[63-i];
    for (int i = 0; i < 64; i++)
      for (int g = 0; g < 4; g++) part[i][g] = ^(x[18*g +: 18] & yr[63 - i + 18*g +: 18]);
    for (int i = 0; i < 64; i++) result_o[i] = rev_q ? ^part_q[63-i] : ^part_q[i];
  end

  // No reset: a result is only used after its instruction went through.
  always_ff @(posedge clk_i) if (en_i) {rev_q, part_q} <= {rev_i, part};

endmodule
`default_nettype wire
