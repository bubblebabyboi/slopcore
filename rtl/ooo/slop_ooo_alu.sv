// One-cycle ALU of the out-of-order core (#187), built for few
// levels: the control signals come decoded from registers, and the
// shifter, the longest part, meets the other results only in its last
// step.
//
//   shift    1  choose the word and start the rotation amount
//          2-4  rotate right by 1s, 4s, 16s
//            5  replace the bits that came round; sign of a W result
//            6  take in the other results and that sign
`default_nettype none
module slop_ooo_alu import slop_ooo_pkg::*; (
    input  var ctrl_t   c_i,
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,
    output logic [63:0] result_o,
    output logic        less_o     // a < b, if c_i.sub: for branches
);
  // ---- Add, subtract, compare ----
  logic [63:0] x, sum;
  logic        unused;
  always_comb begin
    // First the shift, then what uw clears: that fits into the LUTs of the
    // carry chain.
    x = a_i << c_i.scale;
    for (int i = 32; i < 64; i++) x[i] &= !c_i.uw || (i - 32 < int'(c_i.scale));
    // One carry chain for all: the lowest bit brings in the carry, and one
    // more bit on top (the sign) makes the comparison its last sum bit.
    {less_o, sum, unused} = {a_i[63] && !c_i.unsigned_, x, 1'b1} +
                          {(b_i[63] && !c_i.unsigned_) ^ c_i.sub, b_i ^ {64{c_i.sub}}, c_i.sub};
  end

  // ---- Shift: a rotate right by n ----
  // Left by b is right by -b modulo 64. Negation flips each bit above
  // the lowest set bit. Use the low bits first while the high bits settle.
  logic [63:0] s, keep;
  logic [5:0]  n;
  logic        fill;
  assign n[0] = b_i[0];
  for (genvar i = 1; i < 6; i++) begin : g_amount
    assign n[i] = b_i[i] ^ (c_i.left && (|b_i[i-1:0]));
  end
  always_comb begin
    s = {c_i.word ? a_i[31:0] : (a_i[63:32] & {32{!c_i.uw}}), a_i[31:0]};
    for (int k = 0; k <= 4; k += 2)
      unique case (n[k+:2])
        2'd0: s = s;
        2'd1: s = (s >> (1 << k)) | (s << (64 - (1 << k)));
        2'd2: s = (s >> (2 << k)) | (s << (64 - (2 << k)));
        2'd3: s = (s >> (3 << k)) | (s << (64 - (3 << k)));
      endcase
    // What a shift does not keep has come round from the other end.
    for (int i = 0; i < 64; i++)
      if (c_i.word && (i > 31)) keep[i] = 1'b0;
      else if (c_i.rotate) keep[i] = 1'b1;
      else if (c_i.bext) keep[i] = i == 0;
      else if (c_i.left) keep[i] = ({!c_i.word && b_i[5], b_i[4:0]} <= 6'(i));
      else if (c_i.word) keep[i] = (b_i[4:0] <= 5'(31 - i % 32));
      else               keep[i] = (b_i[5:0] <= 6'(63 - i));
    fill = c_i.arith && (c_i.word ? a_i[31] : a_i[63]);
    s = {64{c_i.shift}} & ((s & keep) | ({64{fill}} & ~keep));
  end

  // ---- The easy ones ----
  logic [63:0] easy, bits, b;
  logic        zero;
  always_comb begin
    b = b_i ^ {64{c_i.invert_b}};
    zero = (b_i == 64'd0);
    for (int i = 0; i < 64; i++) bits[i] = (b_i[5:0] == 6'(i));
    easy = '0;
    if (c_i.band)   easy |= a_i & b;
    if (c_i.bor)    easy |= a_i | b;
    if (c_i.bxor)   easy |= a_i ^ b;
    if (c_i.copy_b) easy |= b_i;
    if (c_i.bset)   easy |= a_i | bits;
    if (c_i.bclr)   easy |= a_i & ~bits;
    if (c_i.binv)   easy |= a_i ^ bits;
    if (c_i.sext_b) easy |= {{56{a_i[7]}}, a_i[7:0]};
    if (c_i.sext_h) easy |= {{48{a_i[15]}}, a_i[15:0]};
    if (c_i.pack)   easy |= {b_i[31:0], a_i[31:0]};
    if (c_i.packh)  easy |= {48'd0, b_i[7:0], a_i[7:0]};
    if (c_i.packw)  easy |= {{32{b_i[15]}}, b_i[15:0], a_i[15:0]};
    if (c_i.czero && (zero == c_i.czero_nez)) easy |= a_i;
    for (int i = 0; i < 64; i++) begin
      if (c_i.orc_b) easy[i] |= |a_i[i/8*8+:8];
      if (c_i.rev8)  easy[i] |= a_i[(7-i/8)*8 + i%8];
      if (c_i.brev8) easy[i] |= a_i[i/8*8 + 7-i%8];
    end
  end

  // ---- All together, the late ones last ----
  logic [63:0] compared;
  logic        sign;
  always_comb begin
    compared = {64{c_i.minmax}} & ((less_o ^ c_i.max) ? a_i : b_i);
    compared[0] |= c_i.less && less_o;
    sign = c_i.word && ((c_i.add && sum[31]) || s[31]);
    result_o = {sum[63:32] & {32{c_i.add && !c_i.word}}, sum[31:0] & {32{c_i.add}}} |
               (compared | (s | easy)) | {{32{sign}}, 32'd0};
  end
endmodule
`default_nettype wire
