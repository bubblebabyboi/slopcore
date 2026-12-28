// Crypto, byte lookup and bit counting, moving with the pipeline (#207).
//
// Like a multiply (slop_mul_pipe) these instructions do not hold EX. The
// operands are sampled as the instruction leaves EX, and the result is
// ready at one of two points (bop_wb tells which):
//
//   EX   operands arranged and sampled at the end                  (en_i)
//   MEM  lo_o = SHA, XPERM, CLZ, CTZ, CPOP; the carry-less multiply
//        (slop_clmul) after four more cycles, with busy_o high     (en_i)
//   WB   hi_o = AES (slop_aes)
//
// LATE = 1: SHA, XPERM and the counts are in lo_o one cycle later, in WB, with
// a register in the middle of the counting. For a pipeline that stops for
// nothing but busy_o. The carry-less multiply stays where it is.
//
// Apart from that a new instruction can enter every cycle. None takes
// longer for some operands than for others. en_i is the enable of the
// pipeline registers; it must be low while busy_o is high.
// Validity, squashes and the destination are the pipeline's business:
// the unit computes on whatever passes by, except that each part keeps
// its registers still when no instruction of its own does.
`default_nettype none
module slop_crypto_pipe import slop_bext_pkg::*; #(
    parameter bit FPGA_TIMING = 1'b0,     // S-box of slop_aes in block RAM
    parameter bit LATE        = 1'b0
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         en_i,
    input  wire         kill_i,       // a trap empties the pipeline
    input  wire         req_i,        // one of the unit's instructions is in EX
    input  wire  [5:0]  op_i,         // BOP_*, bop_pipe(op_i) if req_i
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,
    output wire         busy_o,       // a CLMUL* needs another cycle in MEM
    output wire  [63:0] lo_o,         // in MEM
    output wire  [63:0] hi_o          // in WB
);

  function automatic logic is_clmul(input logic [5:0] op);
    return (op >= BOP_CLMUL) && (op <= BOP_CLMULR);
  endfunction
  logic req_aes, req_clmul, req_xperm, req_lo;
  assign req_aes = req_i && bop_wb(op_i);
  assign req_clmul = req_i && is_clmul(op_i);
  assign req_xperm = req_i && ((op_i == BOP_XPERM4) || (op_i == BOP_XPERM8));
  assign req_lo = req_i && !bop_wb(op_i);

  slop_aes #(.FPGA_TIMING(FPGA_TIMING)) u_aes (
      .clk_i    (clk_i),
      .en_i     (en_i),
      .req_i    (req_aes),
      .op_i     (op_i),
      .a_i      (a_i),
      .b_i      (b_i),
      .result_o (hi_o)
  );

  // Counting looks for the top set bit: CTZ reverses the operand. The W
  // forms move the word to the top, for CLZW and CTZW with ones below
  // it, so that a zero word counts as 32.
  // CLMULR is a CLMUL of reversed operands with a reversed result, and
  // CLMULH the same one bit further (slop_clmul).
  // XPERM looks up 16 nibbles. XPERM8 asks for the two nibbles of a
  // byte, and for zero (z) if the index is above 7.
  logic [63:0] a_rev, x_d, n_d;
  logic [7:0]  z_d;
  always_comb begin
    for (int i = 0; i < 64; i++) a_rev[i] = a_i[63-i];
    unique case (op_i)
      BOP_CLZW:  x_d = {a_i[31:0], ~32'd0};
      BOP_CTZ, BOP_CLMULR: x_d = a_rev;
      BOP_CLMULH: x_d = a_rev << 1;
      BOP_CTZW:  x_d = {a_rev[63:32], ~32'd0};
      BOP_CPOPW: x_d = {a_i[31:0], 32'd0};
      default:   x_d = a_i;
    endcase
    for (int i = 0; i < 8; i++) begin
      n_d[i*8 +: 8] = b_i[i*8 +: 8];
      z_d[i] = 1'b0;
      if ((op_i == BOP_CLMULH) || (op_i == BOP_CLMULR))
        for (int j = 0; j < 8; j++) n_d[i*8 + j] = b_i[63 - i*8 - j];
      if (op_i == BOP_XPERM8) begin
        n_d[i*8 +: 8] = {b_i[i*8 +: 3], 1'b1, b_i[i*8 +: 3], 1'b0};
        z_d[i] = |b_i[i*8 + 3 +: 5];
      end
    end
  end

  logic [5:0]  m_op_q;
  logic [63:0] m_x_q, m_n_q;
  logic [7:0]  m_z_q;
  // No reset: a result is only used after its instruction went through.
  always_ff @(posedge clk_i) begin
    if (en_i) begin
      if (req_lo) begin
        m_op_q <= op_i;
        m_x_q <= x_d;
      end
      if (req_xperm || req_clmul) begin
        m_n_q <= n_d;
        m_z_q <= z_d;
      end
    end
  end

  logic [63:0] clmul;
  slop_clmul u_clmul (
      .clk_i       (clk_i),
      .rst_ni      (rst_ni),
      .start_i     (en_i && req_clmul),
      .start_rev_i (op_i != BOP_CLMUL),
      .kill_i      (kill_i),
      .rev_i       (m_op_q != BOP_CLMUL),
      .x_i         (m_x_q),
      .y_i         (m_n_q),
      .busy_o      (busy_o),
      .result_o    (clmul)
  );

  logic [63:0]      xperm, m_lo;      // m_lo: all but the multiply and the set bits
  cpop_part_t       m_part;
  logic             m_clmul, m_pop;
  assign m_part = cpop_part(m_x_q);
  assign m_clmul = is_clmul(m_op_q);
  assign m_pop = (m_op_q == BOP_CPOP) || (m_op_q == BOP_CPOPW);
  logic [3:0][15:0] col;              // bit j of all 16 nibbles
  logic [31:0]      w;
  assign w = m_x_q[31:0];
  always_comb begin
    for (int i = 0; i < 16; i++) for (int j = 0; j < 4; j++) col[j][i] = m_x_q[i*4 + j];
    for (int i = 0; i < 16; i++)
      for (int j = 0; j < 4; j++) xperm[i*4 + j] = col[j][m_n_q[i*4 +: 4]] && !m_z_q[i/2];
    unique case (m_op_q)
      BOP_SHA256SIG0: m_lo = sext32(ror32(w, 5'd7) ^ ror32(w, 5'd18) ^ (w >> 3));
      BOP_SHA256SIG1: m_lo = sext32(ror32(w, 5'd17) ^ ror32(w, 5'd19) ^ (w >> 10));
      BOP_SHA256SUM0: m_lo = sext32(ror32(w, 5'd2) ^ ror32(w, 5'd13) ^ ror32(w, 5'd22));
      BOP_SHA256SUM1: m_lo = sext32(ror32(w, 5'd6) ^ ror32(w, 5'd11) ^ ror32(w, 5'd25));
      BOP_SHA512SIG0: m_lo = ror64(m_x_q, 6'd1) ^ ror64(m_x_q, 6'd8) ^ (m_x_q >> 7);
      BOP_SHA512SIG1: m_lo = ror64(m_x_q, 6'd19) ^ ror64(m_x_q, 6'd61) ^ (m_x_q >> 6);
      BOP_SHA512SUM0: m_lo = ror64(m_x_q, 6'd28) ^ ror64(m_x_q, 6'd34) ^ ror64(m_x_q, 6'd39);
      BOP_SHA512SUM1: m_lo = ror64(m_x_q, 6'd14) ^ ror64(m_x_q, 6'd18) ^ ror64(m_x_q, 6'd41);
      BOP_XPERM4, BOP_XPERM8: m_lo = xperm;
      default:                m_lo = {57'd0, lzc64(m_x_q)};
    endcase
  end

  if (LATE) begin : g_late
    logic        l_clmul_q, l_pop_q;
    logic [63:0] l_lo_q;
    cpop_part_t  l_part_q;
    always_ff @(posedge clk_i) begin
      l_clmul_q <= m_clmul;
      l_pop_q   <= m_pop;
      l_lo_q    <= m_lo;
      l_part_q  <= m_part;
    end
    assign lo_o = l_clmul_q ? clmul : l_pop_q ? {57'd0, cpop_sum(l_part_q)} : l_lo_q;
  end else begin : g_mem
    assign lo_o = m_clmul ? clmul : m_pop ? {57'd0, cpop_sum(m_part)} : m_lo;
  end

`ifndef SYNTHESIS
  // Every result must equal the one-cycle reference on the operands
  // sampled in EX.
  logic        chk_mv, chk_wv;
  logic        chk_new;               // the one in WB has come with the last edge
  logic [5:0]  chk_mop, chk_wop;
  logic [63:0] chk_lo, chk_ma, chk_mb, chk_wa, chk_wb, chk_ref, chk_got;
  assign chk_got = bop_wb(chk_wop) ? hi_o : (LATE && !is_clmul(chk_wop)) ? lo_o : chk_lo;
  assign chk_ref = bop_ref(chk_wop, chk_wa, chk_wb);
  initial begin
    chk_mv = 1'b0;
    chk_wv = 1'b0;
  end
  // A reset drops the instructions, like a trap.
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) {chk_mv, chk_wv} <= '0;
    else if (kill_i) {chk_mv, chk_wv} <= '0;
    else if (en_i) {chk_mv, chk_wv} <= {req_i, chk_mv};
  end
  always @(posedge clk_i) begin
    if (en_i) begin
      chk_lo <= lo_o;
      chk_mop <= op_i;     chk_ma <= a_i;     chk_mb <= b_i;
      chk_wop <= chk_mop;  chk_wa <= chk_ma;  chk_wb <= chk_mb;
    end
    chk_new <= en_i;
    if (chk_wv && (chk_new || !LATE) && (chk_got != chk_ref))
      $error("slop_crypto_pipe: op=%0d a=%h b=%h: got %h, ref %h",
             chk_wop, chk_wa, chk_wb, chk_got, chk_ref);
    if (en_i && busy_o) $error("slop_crypto_pipe: the pipeline moved during a CLMUL*");
    if (req_i && !bop_pipe(op_i))
      $error("slop_crypto_pipe: op=%0d is not one of its instructions", op_i);
  end
`endif
endmodule
`default_nettype wire
