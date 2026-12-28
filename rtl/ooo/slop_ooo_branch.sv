// Was the guess for this branch or JALR right, and where does it go? A part of
// the out-of-order core (#189), beside the ALU of lane 0.
//
// JALR goes to a + offset, and the guess is known. Whether the two are the same
// shows without the carry chain of the sum (Cortadella and Llaberia, 1992):
// a + offset = target means a + offset + ~target = -1. One LUT per bit makes
// two numbers out of the three, and two numbers add up to -1 only if each is
// the inverse of the other.
`default_nettype none
module slop_ooo_branch (
    input  wire         is_jalr_i,  // else a conditional branch
    input  wire         order_i,    // branch: asks which one is less, else if they are equal
    input  wire         invert_i,   // and is taken if that is not so
    input  wire         guess_i,    // branch: taken
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,
    input  wire         less_i,     // a < b, from the ALU
    input  wire  [11:0] offset_i,
    input  wire  [63:0] target_i,   // branch: where it goes if the guess is wrong. JALR: the guess
    output logic        taken_o,
    output logic        wrong_o,    // the guess was
    output logic [63:0] pc_o        // where it goes. Not for a branch that was guessed right
);
  logic [63:0] offset;
  logic [63:1] sums, sum;
  logic [62:0] carries;
  logic        unused;
  always_comb begin
    offset = {{52{offset_i[11]}}, offset_i};
    // JALR clears bit 0 of the sum, so only its carry counts.
    carries[0] = a_i[0] & offset[0];
    for (int i = 1; i < 63; i++)
      carries[i] = (a_i[i] & offset[i]) | ((a_i[i] | offset[i]) & ~target_i[i]);
    for (int i = 1; i < 64; i++) sums[i] = a_i[i] ^ offset[i] ^ ~target_i[i];
    taken_o = is_jalr_i || ((order_i ? less_i : (a_i == b_i)) ^ invert_i);
    wrong_o = is_jalr_i ? !(&(sums ^ carries)) : (taken_o != guess_i);
    {sum, unused} = a_i + offset;
    pc_o = is_jalr_i ? {sum, 1'b0} : target_i;
  end
endmodule
`default_nettype wire
