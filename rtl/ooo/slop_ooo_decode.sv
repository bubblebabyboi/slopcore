// Decode of the out-of-order core (#188, #192; docs/OOO_DESIGN.md,
// stage D2): two times slop_decoder, and what turns its answer into
// dec_t. That says where an instruction runs, what it reads and writes, and
// has all constants ready to use, so that no ALU has to add a PC.
//
//   give_i     a group from fetch in program order, from lane 0 on, and only if
//              room_o says that there is room for a whole one. That comes from
//              registers: what rename takes does not run on into fetch
//   take_back_i  the group of the last cycle was a mistake
//   fault_i    lane 0 could not be fetched: a page fault, or else an access fault
//   fs_i, vs_i mstatus, 0: off. A write to it ends with a flush, so nothing
//              that was decoded before it is left
//   slower_i   makes classes of instructions slow, see slower_t
//   dec_o      a group for rename. What take_i leaves comes again, from lane 0 on
//   ctrl_o     what slop_decoder says about it, for the head. Without its
//              valid nothing in it counts: no such instruction, or it is off
//   alone_i    from rename: in the last cycle nothing was left between it and
//              commit, and dec_o was empty
//   empty_o    nothing waits here, whether dec_o shows it or not
`default_nettype none

// dec_t.op, and dec_t.konst of a vset*, from what is stored of the instruction. That
// takes a while, and rename does not look at it.
module slop_ooo_decode_op import slop_ooo_pkg::*; (
    input  wire unit_e           unit_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire slop_pkg::ctrl_t ctrl_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire                  copy_i,        // AUIPC and JAL: the ALU copies the constant
    input  wire                  alu_i,         // U_HEAD: a vset* for an ALU: the smaller one of rs1 and VLMAX,
    input  wire                  reads_i,       // or if it has no register there, the constant
    input  wire stop_e           stop_i,
    input  wire                  vset_i,        // dec_t.safe
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [31:15]          insn_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [10:0]           konst_i,       // that of all others. The rest is 0 for a vset*
    output logic [OP_W-1:0]      op_o,
    output logic [10:0]          konst_o
);
  // vl of a vset* with its type in the instruction is the smaller one of VLMAX and rs1, x0
  // there means VLMAX, or for vsetivli the number in its place.
  logic [9:0] vlmax, vl;                         // of that type, a power of two or 0; the constant
  always_comb begin
    vlmax = ((insn_i[29:28] != 2'b00) || (insn_i[31:30] == 2'b01)) ? '0   // vtype[10:8] are reserved
                                                                   : vlmax_of(insn_i[25:20]);
    vl = insn_i[31] ? at_most({5'd0, insn_i[19:15]}, vlmax) : vlmax;
    konst_o = (vset_i && (insn_i[31:30] != 2'b10)) ? {1'b0, vl} : konst_i;
  end

  op_e alu;
  always_comb
    if (ctrl_i.bext)
      unique case (ctrl_i.bext_op[5:0])
        slop_bext_pkg::BOP_ADD_UW:   alu = OP_ADD_UW;
        slop_bext_pkg::BOP_SH1ADD:   alu = OP_SH1ADD;
        slop_bext_pkg::BOP_SH2ADD:   alu = OP_SH2ADD;
        slop_bext_pkg::BOP_SH3ADD:   alu = OP_SH3ADD;
        slop_bext_pkg::BOP_SH1ADDUW: alu = OP_SH1ADD_UW;
        slop_bext_pkg::BOP_SH2ADDUW: alu = OP_SH2ADD_UW;
        slop_bext_pkg::BOP_SH3ADDUW: alu = OP_SH3ADD_UW;
        slop_bext_pkg::BOP_ANDN:     alu = OP_ANDN;
        slop_bext_pkg::BOP_ORN:      alu = OP_ORN;
        slop_bext_pkg::BOP_XNOR:     alu = OP_XNOR;
        slop_bext_pkg::BOP_MAX:      alu = OP_MAX;
        slop_bext_pkg::BOP_MAXU:     alu = OP_MAXU;
        slop_bext_pkg::BOP_MIN:      alu = OP_MIN;
        slop_bext_pkg::BOP_MINU:     alu = OP_MINU;
        slop_bext_pkg::BOP_SEXT_B:   alu = OP_SEXT_B;
        slop_bext_pkg::BOP_SEXT_H:   alu = OP_SEXT_H;
        slop_bext_pkg::BOP_ORC_B:    alu = OP_ORC_B;
        slop_bext_pkg::BOP_REV8:     alu = OP_REV8;
        slop_bext_pkg::BOP_BCLR:     alu = OP_BCLR;
        slop_bext_pkg::BOP_BINV:     alu = OP_BINV;
        slop_bext_pkg::BOP_BSET:     alu = OP_BSET;
        slop_bext_pkg::BOP_CZEQZ:    alu = OP_CZERO_EQZ;
        slop_bext_pkg::BOP_CZNEZ:    alu = OP_CZERO_NEZ;
        slop_bext_pkg::BOP_PACK:     alu = OP_PACK;
        slop_bext_pkg::BOP_PACKH:    alu = OP_PACKH;
        slop_bext_pkg::BOP_PACKW:    alu = OP_PACKW;
        default:                     alu = OP_BREV8;
      endcase
    else
      unique case (ctrl_i.alu_op)
        slop_pkg::ALU_ADD:    alu = ctrl_i.word_op ? OP_ADDW : OP_ADD;
        slop_pkg::ALU_SUB:    alu = ctrl_i.word_op ? OP_SUBW : OP_SUB;
        slop_pkg::ALU_SLL:    alu = ctrl_i.word_op ? OP_SLLW : OP_SLL;
        slop_pkg::ALU_SRL:    alu = ctrl_i.word_op ? OP_SRLW : OP_SRL;
        slop_pkg::ALU_SRA:    alu = ctrl_i.word_op ? OP_SRAW : OP_SRA;
        slop_pkg::ALU_ROL:    alu = ctrl_i.word_op ? OP_ROLW : OP_ROL;
        slop_pkg::ALU_ROR:    alu = ctrl_i.word_op ? OP_RORW : OP_ROR;
        slop_pkg::ALU_SLT:    alu = OP_SLT;
        slop_pkg::ALU_SLTU:   alu = OP_SLTU;
        slop_pkg::ALU_XOR:    alu = OP_XOR;
        slop_pkg::ALU_OR:     alu = OP_OR;
        slop_pkg::ALU_AND:    alu = OP_AND;
        slop_pkg::ALU_SLL_UW: alu = OP_SLL_UW;
        slop_pkg::ALU_BEXT:   alu = OP_BEXT;
        default:              alu = OP_COPY_B;
      endcase
  always_comb
    unique case (unit_i)
      U_ALU:   op_o = copy_i ? OP_W'(OP_COPY_B) : OP_W'(alu);
      U_SLOW:  op_o = ctrl_i.bext ? {1'b1, ctrl_i.bext_op[5:0]} : {3'b000, ctrl_i.word_op, ctrl_i.funct3};
      U_STOP:  op_o = OP_W'(stop_i);
      U_HEAD:  op_o = !alu_i ? OP_W'(ctrl_i.funct3) : reads_i ? OP_W'(OP_MINU) : OP_W'(OP_COPY_B);
      default: op_o = OP_W'(ctrl_i.funct3);
    endcase
endmodule

// One instruction, without its operation. No registers.
module slop_ooo_decode_one import slop_ooo_pkg::*; (
    input  wire slop_pkg::fetched_t in_i,       // of a fault: ptgt is the address
    input  wire branch_t            branch_i,
    input  wire                     fault_i,
    input  wire                     fault_page_i,
    input  wire [1:0]               fs_i,
    input  wire [1:0]               vs_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire slower_t            slower_i,   // without bet
    /* verilator lint_on UNUSEDSIGNAL */
    output dec_t                    dec_o,      // without valid
    output slop_pkg::ctrl_t         ctrl_o,
    output stop_e                   stop_o,
    output logic                    alone_o     // may not share the window
);
  slop_pkg::ctrl_t c;
  logic [31:0]     insn;
  logic [63:0]     imm, sum;
  logic [4:0]      rs1, rs2, rd;
  assign insn = in_i.instr;
  slop_decoder u_decoder (
      .instr_i(insn), .ctrl_o(c), .imm_o(imm), .rs1_o(rs1), .rs2_o(rs2), .rd_o(rd));

  // Where it runs, and what it reads: that is clear from a few bits, long
  // before the decoder knows whether there is such an instruction.
  typedef enum logic [4:0] {
    LOAD = 5'b00000, LOAD_FP = 5'b00001, MISC_MEM = 5'b00011, OP_IMM = 5'b00100, AUIPC = 5'b00101,
    OP_IMM_32 = 5'b00110, STORE = 5'b01000, STORE_FP = 5'b01001, AMO = 5'b01011, OP = 5'b01100,
    LUI = 5'b01101, OP_32 = 5'b01110, OP_FP = 5'b10100, OP_V = 5'b10101, BRANCH = 5'b11000,
    JALR = 5'b11001, JAL = 5'b11011, SYSTEM = 5'b11100
  } opcode_e;                                    // and 100xx: fused multiply-add
  logic [4:0] opcode;
  logic [2:0] funct3;
  logic [6:0] funct7;
  logic       fused, fp_mem, vec_mem, scalar_mem, needs_f, needs_v;
  logic       legal, orders, jumps, slow, reads1, reads2, bars, alone;
  logic       vset;                              // vset* with its type in the instruction
  logic       csr, open_csr, new_mode;           // a CSR instruction; behind it rename stays open;
                                                 // it may change more of mstatus than SIE and MIE
  unit_e      unit;                              // if it is legal
  always_comb begin
    opcode = insn[6:2];
    funct3 = insn[14:12];
    funct7 = insn[31:25];
    fused = opcode[4:2] == 3'b100;
    fp_mem = (opcode inside {LOAD_FP, STORE_FP}) && (funct3 inside {3'b010, 3'b011});
    vec_mem = (opcode inside {LOAD_FP, STORE_FP}) && !fp_mem;
    scalar_mem = (opcode inside {LOAD, STORE}) || fp_mem;
    jumps = opcode inside {JAL, JALR};
    needs_f = fused || (opcode == OP_FP) || fp_mem || ((opcode == OP_V) && (funct3[1:0] == 2'b01));
    needs_v = (opcode == OP_V) || vec_mem;
    legal = c.valid && !fault_i && !(needs_f && (fs_i == 2'b00)) && !(needs_v && (vs_i == 2'b00));
    ctrl_o = c;
    ctrl_o.valid = legal;

    // ---- Where it runs ----
    // A FENCE has work to do only if it orders a write before a read, and one of its
    // sets has devices, too ("Memory model" in the design).
    orders = (opcode == MISC_MEM) && (funct3 == 3'b000) && insn[24] && insn[21] &&
             (insn[27] || insn[26] || insn[23] || insn[22]);
    // Multiply and divide, bit counts, carry-less multiply, XPERM, AES and SHA-2.
    if (opcode inside {OP, OP_32})
      slow = (funct7 == 7'b0000001) || ((funct7 == 7'b0000101) && !funct3[2]) ||
             ((funct7 == 7'b0010100) && !funct3[0]) || ((funct7[4:3] == 2'b11) && (funct3 == 3'b000));
    else
      slow = (opcode inside {OP_IMM, OP_IMM_32}) && (funct3 == 3'b001) &&
             ((funct7[6:1] inside {6'b000100, 6'b001100}) ||
              ((funct7[6:1] == 6'b011000) && !insn[22]));
    // CSRs that only the head looks at: sstatus, sie, stvec, sscratch, sepc, scause, stval,
    // sip, the same of machine mode, and time.
    csr = (opcode == SYSTEM) && (funct3[1:0] != 2'b00);
    open_csr = csr && (((insn[31:30] == 2'b00) && insn[28] && !insn[27] && (insn[25:23] == 3'b000) &&
                        ((insn[22:20] inside {3'd0, 3'd4}) || (!insn[26] && (insn[22:20] == 3'd5)) ||
                         (insn[26] && !insn[22]))) ||
                       (insn[31:20] == 12'hC01));
    new_mode = csr && !insn[31] && !insn[26] && !insn[22] &&  // sstatus, mstatus
               ((funct3[1:0] == 2'b01) || (!funct3[2] && (rs1 != 5'd0)));
    if (((opcode == SYSTEM) && !open_csr) || ((opcode == MISC_MEM) && (funct3 == 3'b001)))  // FENCE.I
      unit = U_STOP;
    else if (opcode inside {BRANCH, JALR})
      unit = U_BRANCH;
    else if (fused || needs_v || orders || (opcode inside {OP_FP, AMO, SYSTEM}) ||
             (fp_mem ? slower_i.fp : (opcode == LOAD) ? slower_i.load
                                                      : (opcode == STORE) && slower_i.store))
      unit = U_HEAD;
    else if (scalar_mem)
      unit = opcode[3] ? U_STORE : U_LOAD;
    else if ((opcode == MISC_MEM) || (rd == 5'd0))
      unit = U_NONE;
    else
      unit = slow ? U_SLOW : U_ALU;
    bars = (unit == U_HEAD) && (scalar_mem || ((opcode == AMO) && (insn[31:27] != 5'b00010)) || orders ||
                                (vec_mem && opcode[3]) || new_mode);  // 00010: LR
    unique case (unit)
      U_ALU, U_NONE: alone = slower_i.alu;
      U_BRANCH:      alone = slower_i.branch;
      U_SLOW:        alone = slower_i.slow;
      U_HEAD:        alone = slower_i.head;
      default:       alone = 1'b0;
    endcase
    dec_o.unit = legal ? unit : U_STOP;
    dec_o.bars = legal && bars;
    dec_o.safe = legal && (unit == U_HEAD) && (opcode == OP_V) && (funct3 == 3'b111);
    alone_o = legal && alone;
    stop_o = !fault_i ? STOP_INSN : fault_page_i ? STOP_PAGE : STOP_ACCESS;
    dec_o.op = '0;                               // slop_ooo_decode_op

    // ---- What it reads and writes ----
    // Of the vector instructions, those with .vx or .vf and vset* have a
    // register in rs1, but not vsetivli. rs2 is one for vsetvl and for strides.
    reads1 = (opcode == OP_V) ? funct3[2] && !((funct3 == 3'b111) && (insn[31:30] == 2'b11)) :
             (opcode == SYSTEM) ? !funct3[2] :  // CSRR*, SFENCE.VMA; the others have x0
             !(opcode inside {LUI, AUIPC, JAL, MISC_MEM});
    reads2 = (opcode inside {OP, OP_32, STORE, BRANCH, AMO}) ||
             ((opcode == OP_V) && (funct3 == 3'b111) && (insn[31:30] == 2'b10)) ||
             (vec_mem && (insn[27:26] == 2'b10));
    dec_o.fp1 = c.fp_rs1;
    dec_o.fp2 = c.fp_rs2;
    dec_o.fpd = c.fp_rd;
    dec_o.uses1 = legal && (c.fp_rs1 || (reads1 && (rs1 != 5'd0)));
    dec_o.uses2 = legal && (c.fp_rs2 || (reads2 && (rs2 != 5'd0)));
    dec_o.uses3 = legal && fused;
    dec_o.writes = legal && (c.fp_rd || (c.reg_write && (rd != 5'd0)));
    dec_o.rs1 = rs1;
    dec_o.rs2 = rs2;
    dec_o.rs3 = insn[31:27];
    dec_o.rd = rd;
    // Its vl needs an ALU only if there is a register to read or to write.
    vset = (opcode == OP_V) && (funct3 == 3'b111) && (insn[31:30] != 2'b10);
    dec_o.alu = legal && ((unit inside {U_ALU, U_BRANCH}) || (vset && (dec_o.uses1 || dec_o.writes)));

    // ---- Constants ----
    // pc + immediate for AUIPC and a branch that was guessed not taken, else the
    // address behind the instruction. Nothing needs both. The immediate is not
    // the decoder's, which would come late.
    if (opcode == AUIPC)
      sum = {{32{insn[31]}}, insn[31:12], 12'd0};
    else if ((opcode == BRANCH) && !in_i.pred)
      sum = {{52{insn[31]}}, insn[7], insn[30:25], insn[11:8], 1'b0};
    else
      sum = in_i.rvc ? 64'd2 : 64'd4;
    sum = in_i.pc + sum;
    dec_o.use_konst = jumps || (opcode inside {OP_IMM, OP_IMM_32, LUI, AUIPC, OP_V});
    dec_o.konst = fault_i ? in_i.ptgt : (jumps || (opcode == AUIPC)) ? sum
                                       : {imm[63:11] & {53{!vset}}, imm[10:0]};   // vset*: slop_ooo_decode_op
    dec_o.offset = imm[11:0];
    dec_o.target = ((opcode == JALR) && in_i.pred) ? in_i.ptgt : sum;
    dec_o.taken = in_i.pred;
    dec_o.branch = branch_i;
    dec_o.pc = in_i.pc;
    dec_o.half = in_i.rvc;
    dec_o.insn = (in_i.rvc && !legal) ? {16'd0, in_i.parcel} : insn;
    dec_o.valid = 1'b0;
  end
endmodule

module slop_ooo_decode import slop_ooo_pkg::*; (
    input  wire                                     clk_i,
    input  wire                                     rst_ni,
    // Fetch
    output wire                                     room_o,
    input  wire                     [NUM_LANES-1:0] give_i,
    input  wire                                     take_back_i,
    input  wire slop_pkg::fetched_t [NUM_LANES-1:0] instr_i,
    input  wire branch_t            [NUM_LANES-1:0] branch_i,
    input  wire                                     fault_i,
    input  wire                                     fault_page_i,
    input  wire                              [63:0] fault_addr_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire flush_t                             flush_i,
    input  wire resolve_t                           resolve_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire                               [1:0] fs_i,
    input  wire                               [1:0] vs_i,
    input  wire slower_t                            slower_i,
    // Rename
    output dec_t                    [NUM_LANES-1:0] dec_o,
    output slop_pkg::ctrl_t         [NUM_LANES-1:0] ctrl_o,
    input  wire                     [NUM_LANES-1:0] take_i,
    input  wire                                     alone_i,
    output wire                                     empty_o
);
  typedef struct packed {
    slop_pkg::fetched_t i;
    branch_t            branch;
    logic               fault, page;
  } in_t;
  typedef struct packed {
    dec_t            d;
    slop_pkg::ctrl_t c;
    stop_e           stop;
    logic            alone;
  } out_t;

  // Fetch was sent somewhere else: all that is here is wrong. When a flush
  // removes what is behind a wrong branch, that happened long ago, and what is
  // here now is right.
  logic drop;
  assign drop = flush_i.valid ? flush_i.steer : (resolve_i.valid && resolve_i.redirect);

  // ---- A group as it came from fetch ----
  in_t  [1:0] in_q;
  logic [1:0] in_v_q, in_v;
  logic       moves;                      // it goes on into the row that is free
  assign room_o = (in_v_q == '0) || moves;
  assign in_v = in_v_q & {2{!take_back_i}};
  always_ff @(posedge clk_i)
    if (room_o) begin
      for (int l = 0; l < 2; l++)
        in_q[l] <= '{i: instr_i[l], branch: branch_i[l], fault: fault_i && (l == 0),
                     page: fault_page_i};
      if (fault_i) in_q[0].i.ptgt <= fault_addr_i;
    end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) in_v_q <= '0;
    else if (drop) in_v_q <= '0;
    else in_v_q <= room_o ? give_i : in_v;

  // ---- Decode ----
  out_t [1:0] fresh;
  for (genvar l = 0; l < 2; l++) begin : g_lane
    slop_ooo_decode_one u_one (
        .in_i(in_q[l].i), .branch_i(in_q[l].branch), .fault_i(in_q[l].fault),
        .fault_page_i(in_q[l].page), .fs_i, .vs_i, .slower_i, .dec_o(fresh[l].d),
        .ctrl_o(fresh[l].c), .stop_o(fresh[l].stop), .alone_o(fresh[l].alone));
  end

  // ---- Two decoded groups ----
  // Rename sees the oldest two instructions, also if they are of two groups.
  // Where they are comes from registers: one multiplexer in front of rename.
  // How many it takes comes late, so all three answers are ready for it.
  typedef struct packed {
    logic row, lane;
  } at_t;
  typedef struct packed {
    logic [1:0][1:0] v;                   // by row and lane
    at_t  [1:0]      at;                  // the oldest two instructions,
    logic [1:0]      there;               // if there are so many
  } rows_t;
  out_t  [1:0][1:0] row_q;
  rows_t            rows_q;
  rows_t [2:0]      after;                // if rename takes 0, 1, 2
  logic             fill_q, fill;         // the row for the next group. With two groups here, it has the older one
  assign moves = rows_q.v[fill_q] == '0;
  assign fill = fill_q ^ (moves && in_v[0]);
  always_comb
    for (int n = 0; n <= 2; n++) begin
      logic [1:0][1:0] v;
      logic            old, whole;
      v = rows_q.v;
      for (int l = 0; l < n; l++) v[rows_q.at[l].row][rows_q.at[l].lane] = 1'b0;
      if (moves) v[fill_q] = in_v;
      old = ((v[0] != '0) && (v[1] != '0)) ? fill : (v[1] != '0);
      whole = &v[old];
      after[n].v = v;
      after[n].at[0] = '{row: old, lane: !v[old][0]};
      after[n].at[1] = whole ? '{row: old, lane: 1'b1} : '{row: !old, lane: 1'b0};
      after[n].there = {whole || v[!old][0], |v[old]};
    end
  always_ff @(posedge clk_i)
    for (int r = 0; r < 2; r++) if (moves && (fill_q == 1'(r))) row_q[r] <= fresh;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      rows_q <= '0;
      fill_q <= 1'b0;
    end else begin
      rows_q <= take_i[1] ? after[2] : take_i[0] ? after[1] : after[0];
      fill_q <= fill;
      if (drop) begin
        rows_q.v     <= '0;
        rows_q.there <= '0;
      end
    end
  assign empty_o = !rows_q.there[0] && !in_v[0];

  // ---- For rename ----
  // An instruction that has to run alone is shown alone, and only when the
  // window is empty. So is the one behind it.
  out_t [1:0]           oldest;
  logic [1:0][OP_W-1:0] op;
  logic [1:0][10:0]     konst;
  logic                 behind_q;         // the last one that went has to run alone
  logic                 waits;
  for (genvar l = 0; l < 2; l++) begin : g_oldest
    assign oldest[l] = rows_q.at[l].row ? (rows_q.at[l].lane ? row_q[1][1] : row_q[1][0])
                                        : (rows_q.at[l].lane ? row_q[0][1] : row_q[0][0]);
    slop_ooo_decode_op u_op (
        .unit_i(oldest[l].d.unit), .ctrl_i(oldest[l].c), .stop_i(oldest[l].stop),
        .copy_i(oldest[l].d.insn[6:2] inside {5'b00101, 5'b11011}), .alu_i(oldest[l].d.alu),
        .reads_i(oldest[l].d.uses1), .vset_i(oldest[l].d.safe), .insn_i(oldest[l].d.insn[31:15]),
        .konst_i(oldest[l].d.konst[10:0]), .op_o(op[l]), .konst_o(konst[l]));
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) behind_q <= 1'b0;
    else if (take_i[0]) behind_q <= oldest[0].alone;
  assign waits = oldest[0].alone || behind_q;
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      dec_o[l] = oldest[l].d;
      dec_o[l].op = op[l];
      dec_o[l].konst[10:0] = konst[l];
      ctrl_o[l] = oldest[l].c;
    end
    dec_o[0].valid = rows_q.there[0] && (!waits || alone_i);
    dec_o[1].valid = rows_q.there[1] && !waits && !oldest[1].alone;
  end

`ifndef SYNTHESIS
  // The promises of docs/VERIFICATION.md, and what fetch and rename have to
  // keep to.
  // Where fetch went on after an instruction:
  function automatic logic [63:0] leads_to(input logic [63:0] pc, input logic half,
                                           input logic [31:0] insn, input unit_e unit,
                                           input logic taken, input logic [63:0] target);
    if (insn[6:0] == 7'b1101111)                 // JAL
      return pc + {{44{insn[31]}}, insn[19:12], insn[20], insn[30:21], 1'b0};
    if ((unit == U_BRANCH) && insn[2])           // JALR
      return target;
    if ((unit == U_BRANCH) && taken)
      return pc + {{52{insn[31]}}, insn[7], insn[30:25], insn[11:8], 1'b0};
    return pc + (half ? 64'd2 : 64'd4);
  endfunction
  slop_pkg::ctrl_t [1:0] chk_c;
  logic [1:0][63:0]      chk_imm;
  // The constant for vl: VLMAX or a smaller number in the instruction, 0 if there is no such type.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [63:0] chk_vl(input logic [31:0] insn);
    int log2;
    log2 = 6 + int'($signed(insn[22:20])) - int'(insn[25:23]);
    if ((insn[30:28] != {insn[31], 2'b00}) || insn[25] || (insn[22:20] == 3'b100)) return 64'd0;
    return (insn[31] && (32'(insn[19:15]) < (1 << log2))) ? 64'(insn[19:15]) : 64'd1 << log2;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar l = 0; l < 2; l++) begin : g_chk
    /* verilator lint_off PINCONNECTEMPTY */
    slop_decoder u_chk (.instr_i(dec_o[l].insn), .ctrl_o(chk_c[l]), .imm_o(chk_imm[l]),
                        .rs1_o(), .rs2_o(), .rd_o());
    /* verilator lint_on PINCONNECTEMPTY */
  end
  logic        chk_known;                        // the next instruction for rename must be at chk_pc
  logic [63:0] chk_pc;
  initial if (NUM_LANES != 2) $error("slop_ooo_decode: made for two lanes");
  always @(posedge clk_i or negedge rst_ni) begin : chk
    logic        known;
    logic [63:0] pc;
    if (!rst_ni) chk_known <= 1'b0;
    else begin
      if ((give_i != '0) && !room_o) $error("slop_ooo_decode: no room for this group");
      if (give_i[1] && (!give_i[0] || fault_i)) $error("slop_ooo_decode: a group with a gap");
      if ((take_i[0] && !dec_o[0].valid) || (take_i[1] && !(take_i[0] && dec_o[1].valid)))
        $error("slop_ooo_decode: rename takes what is not there");
      known = chk_known;
      pc = chk_pc;
      for (int l = 0; l < 2; l++) begin
        if (dec_o[l].valid) begin
          if (!(dec_o[l].unit inside {U_HEAD, U_STOP}) &&
              (!chk_c[l].valid || chk_c[l].csr || chk_c[l].ecall || chk_c[l].ebreak ||
               chk_c[l].mret || chk_c[l].sret || chk_c[l].wfi || chk_c[l].sfence || chk_c[l].amo ||
               chk_c[l].lr || chk_c[l].sc || chk_c[l].fp_op || chk_c[l].vec))
            $error("slop_ooo_decode: only the head can do %h", dec_o[l].insn);
          if (dec_o[l].safe != ((dec_o[l].unit == U_HEAD) && chk_c[l].vset))
            $error("slop_ooo_decode: can %h fail?", dec_o[l].insn);
          if (ctrl_o[l].valid ? (ctrl_o[l] != chk_c[l]) : (dec_o[l].unit != U_STOP))
            $error("slop_ooo_decode: ctrl_o belongs to another instruction than %h", dec_o[l].insn);
          if (ctrl_o[l].valid && (dec_o[l].unit inside {U_HEAD, U_STOP}) &&
              (dec_o[l].konst != ((chk_c[l].vset && (dec_o[l].insn[31:30] != 2'b10)) ? chk_vl(dec_o[l].insn)
                                                                                     : chk_imm[l])))
            $error("slop_ooo_decode: the head gets a wrong constant for %h", dec_o[l].insn);
        end
        if (take_i[l]) begin
          if (known && (dec_o[l].pc != pc))
            $error("slop_ooo_decode: %h goes to rename, but %h is next", dec_o[l].pc, pc);
          // Nobody says where fetch goes on after a fault.
          known = !((dec_o[l].unit == U_STOP) && (dec_o[l].op[1:0] != STOP_INSN));
          pc = leads_to(dec_o[l].pc, dec_o[l].half, dec_o[l].insn, dec_o[l].unit, dec_o[l].taken,
                        dec_o[l].target);
        end
      end
      chk_known <= known || drop;
      chk_pc <= !drop ? pc : flush_i.valid ? flush_i.pc : resolve_i.pc;
    end
  end
`endif
endmodule
`default_nettype wire
