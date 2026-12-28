// slop_ooo_alu, the one-cycle ALU of the out-of-order core: for every
// operation and all operands the same result as slop_alu and slop_bext of
// the in-order core, and less_o is right wherever a branch uses it. No assumptions.
// The registers are there because the search for planted bugs wants a state.
`default_nettype none
module fv_ooo_alu import slop_ooo_pkg::*; (
    input wire        clk_i,
    input wire [5:0]  op_i,
    input wire [63:0] a_i,
    input wire [63:0] b_i
);
  logic [5:0]  op;
  logic [63:0] a, b;
  always_ff @(posedge clk_i) {op, a, b} <= {op_i, a_i, b_i};

  logic [63:0] result, today_alu, today_bext;
  logic        less;
  slop_ooo_alu dut (.c_i(decode(op)), .a_i(a), .b_i(b), .result_o(result), .less_o(less));

  // ---- The same operation in the in-order core ----
  slop_pkg::alu_op_e alu_op;
  logic [5:0]        bext_op;
  logic              word, bext;
  slop_alu  u_alu  (.op_i(alu_op), .word_op_i(word), .a_i(a), .b_i(b), .result_o(today_alu));
  slop_bext u_bext (.op_i(bext_op), .a_i(a), .b_i(b), .result_o(today_bext));
  always_comb begin
    alu_op = slop_pkg::ALU_ADD;
    bext_op = '0;
    bext = 1'b0;
    word = op inside {OP_ADDW, OP_SUBW, OP_SLLW, OP_SRLW, OP_SRAW, OP_ROLW, OP_RORW};
    case (op)
      OP_ADD, OP_ADDW: alu_op = slop_pkg::ALU_ADD;
      OP_SUB, OP_SUBW: alu_op = slop_pkg::ALU_SUB;
      OP_SLT:          alu_op = slop_pkg::ALU_SLT;
      OP_SLTU:         alu_op = slop_pkg::ALU_SLTU;
      OP_AND:          alu_op = slop_pkg::ALU_AND;
      OP_OR:           alu_op = slop_pkg::ALU_OR;
      OP_XOR:          alu_op = slop_pkg::ALU_XOR;
      OP_COPY_B:       alu_op = slop_pkg::ALU_COPY_B;
      OP_SLL, OP_SLLW: alu_op = slop_pkg::ALU_SLL;
      OP_SRL, OP_SRLW: alu_op = slop_pkg::ALU_SRL;
      OP_SRA, OP_SRAW: alu_op = slop_pkg::ALU_SRA;
      OP_ROL, OP_ROLW: alu_op = slop_pkg::ALU_ROL;
      OP_ROR, OP_RORW: alu_op = slop_pkg::ALU_ROR;
      OP_SLL_UW:       alu_op = slop_pkg::ALU_SLL_UW;
      OP_BEXT:         alu_op = slop_pkg::ALU_BEXT;
      default: begin
        bext = 1'b1;
        case (op)
          OP_ADD_UW:     bext_op = slop_bext_pkg::BOP_ADD_UW;
          OP_SH1ADD:     bext_op = slop_bext_pkg::BOP_SH1ADD;
          OP_SH2ADD:     bext_op = slop_bext_pkg::BOP_SH2ADD;
          OP_SH3ADD:     bext_op = slop_bext_pkg::BOP_SH3ADD;
          OP_SH1ADD_UW:  bext_op = slop_bext_pkg::BOP_SH1ADDUW;
          OP_SH2ADD_UW:  bext_op = slop_bext_pkg::BOP_SH2ADDUW;
          OP_SH3ADD_UW:  bext_op = slop_bext_pkg::BOP_SH3ADDUW;
          OP_MIN:        bext_op = slop_bext_pkg::BOP_MIN;
          OP_MINU:       bext_op = slop_bext_pkg::BOP_MINU;
          OP_MAX:        bext_op = slop_bext_pkg::BOP_MAX;
          OP_MAXU:       bext_op = slop_bext_pkg::BOP_MAXU;
          OP_ANDN:       bext_op = slop_bext_pkg::BOP_ANDN;
          OP_ORN:        bext_op = slop_bext_pkg::BOP_ORN;
          OP_XNOR:       bext_op = slop_bext_pkg::BOP_XNOR;
          OP_BSET:       bext_op = slop_bext_pkg::BOP_BSET;
          OP_BCLR:       bext_op = slop_bext_pkg::BOP_BCLR;
          OP_BINV:       bext_op = slop_bext_pkg::BOP_BINV;
          OP_SEXT_B:     bext_op = slop_bext_pkg::BOP_SEXT_B;
          OP_SEXT_H:     bext_op = slop_bext_pkg::BOP_SEXT_H;
          OP_ORC_B:      bext_op = slop_bext_pkg::BOP_ORC_B;
          OP_REV8:       bext_op = slop_bext_pkg::BOP_REV8;
          OP_BREV8:      bext_op = slop_bext_pkg::BOP_BREV8;
          OP_CZERO_EQZ:  bext_op = slop_bext_pkg::BOP_CZEQZ;
          OP_CZERO_NEZ:  bext_op = slop_bext_pkg::BOP_CZNEZ;
          OP_PACK:       bext_op = slop_bext_pkg::BOP_PACK;
          OP_PACKH:      bext_op = slop_bext_pkg::BOP_PACKH;
          default:       bext_op = slop_bext_pkg::BOP_PACKW;
        endcase
      end
    endcase
  end

  for (genvar o = 0; o <= OP_PACKW; o++) begin : g_op
    always_comb
      if (op == 6'(o)) begin
        a_same:  assert (result == (bext ? today_bext : today_alu));
        c_works: cover (result != '0);
      end
  end
  always_comb begin
    if (op == OP_SLT)  a_less:  assert (less == ($signed(a) < $signed(b)));
    if (op == OP_SLTU) a_lessu: assert (less == (a < b));
  end
endmodule
`default_nettype wire
