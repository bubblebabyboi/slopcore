// Which vector instructions are legal (RVV 1.0). The decoder has accepted
// the encoding; whether the instruction may run also depends on vtype,
// vstart, frm and mstatus, and on the numbers of its registers. An illegal
// one traps, writes nothing and does not reach the vector unit.
`default_nettype none
module slop_vlegal import slop_pkg::*; (
    // The instruction as decoded, and its bits.
    /* verilator lint_off UNUSEDSIGNAL */ // only the fields of vector instructions
    input  wire ctrl_t       ctrl_i,
    input  wire [31:0]       instr_i,
    input  wire [7:0]        imm_i,       // sub-operation
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [4:0]        rd_i,
    // The state it would run with.
    input  wire              vill_i,      // vtype
    input  wire [2:0]        sew_i,
    input  wire [2:0]        lmul_i,
    input  wire [63:0]       vstart_i,
    input  wire [1:0]        vs_i,        // mstatus.VS, mstatus.FS: 0 is off
    input  wire [1:0]        fs_i,
    input  wire [2:0]        frm_i,
    output wire              illegal_o,   // never set for other instructions
    output wire              vstart0_o    // illegal if vstart is not 0: judge it only
                                          // when nothing older can change vstart
);
  // Per-class group geometry for legality and write width.
  // vmv.s.x / vmv.x.s / vcpop / vfirst touch one register or
  // a scalar, so group rules do not apply; vmv<nr>r.v copies
  // whole registers independent of vtype (legal even with
  // vill set) and is handled by its own alignment rule.
  logic ex_is_wide, ex_is_narrow, ex_is_mask_dest;
  logic signed [3:0] ex_lmul_log2, ex_vd_log2, ex_vs2_log2, ex_vs1_log2;
  assign ex_is_wide =
      ((ctrl_i.bext_op >= VOP_WADD) &&
       (ctrl_i.bext_op <= VOP_WMACCUS)) ||
      (ctrl_i.bext_op == VOP_FBINW) ||
      (ctrl_i.bext_op == VOP_FMACCW) ||
      ((ctrl_i.bext_op == VOP_FCVT) &&
       (imm_i[4:0] >= 5'd8) && (imm_i[4:0] < 5'd16));
  assign ex_is_narrow =
      ((ctrl_i.bext_op >= VOP_NSRL) &&
       (ctrl_i.bext_op <= VOP_NCLIPU)) ||
      ((ctrl_i.bext_op == VOP_FCVT) &&
       (imm_i[4:0] >= 5'd16));
  assign ex_is_mask_dest = (ctrl_i.bext_op == VOP_MADC) ||
      (ctrl_i.bext_op == VOP_MSBC) ||
      ((ctrl_i.bext_op >= VOP_CMPEQ) &&
       (ctrl_i.bext_op <= VOP_CMPGT)) ||
      (ctrl_i.bext_op == VOP_MLOG) ||
      (ctrl_i.bext_op == VOP_MSBIT) ||
      (ctrl_i.bext_op == VOP_FCMP);
  always_comb begin
    logic signed [3:0] mvr_log2;
    unique case (lmul_i)
      3'd5: ex_lmul_log2 = -4'sd3;
      3'd6: ex_lmul_log2 = -4'sd2;
      3'd7: ex_lmul_log2 = -4'sd1;
      default: ex_lmul_log2 = 4'(signed'({1'b0, lmul_i}));
    endcase
    mvr_log2 = (instr_i[19:15] == 5'd1) ? 4'sd1 :
               (instr_i[19:15] == 5'd3) ? 4'sd2 :
               (instr_i[19:15] == 5'd7) ? 4'sd3 : 4'sd0;
    if (ctrl_i.bext_op == VOP_MVR) begin
      ex_vd_log2 = mvr_log2;
      ex_vs2_log2 = mvr_log2;
    end else if (ex_is_wide) begin
      ex_vd_log2 = ex_lmul_log2 + 4'sd1;
      ex_vs2_log2 = ((ctrl_i.bext_op == VOP_WADDW) ||
                     (ctrl_i.bext_op == VOP_WADDUW) ||
                     (ctrl_i.bext_op == VOP_WSUBW) ||
                     (ctrl_i.bext_op == VOP_WSUBUW) ||
                     ((ctrl_i.bext_op == VOP_FBINW) &&
                      imm_i[7]))
                    ? (ex_lmul_log2 + 4'sd1) : ex_lmul_log2;
    end else if (ex_is_narrow) begin
      ex_vd_log2 = ex_lmul_log2;
      ex_vs2_log2 = ex_lmul_log2 + 4'sd1;
    end else if (ex_is_mask_dest ||
                 (ctrl_i.bext_op == VOP_RED) ||
                 (ctrl_i.bext_op == VOP_WRED) ||
                 (ctrl_i.bext_op == VOP_FRED) ||
                 (ctrl_i.bext_op == VOP_FWRED)) begin
      ex_vd_log2 = -4'sd3;  // single register: no constraint
      // Mask-register sources (logicals, vmsbf family) are
      // single registers; data sources use the full group.
      ex_vs2_log2 = ((ctrl_i.bext_op == VOP_MLOG) ||
                     (ctrl_i.bext_op == VOP_MSBIT))
                    ? -4'sd3 : ex_lmul_log2;
    end else if (ctrl_i.bext_op == VOP_IOTA) begin
      ex_vd_log2 = ex_lmul_log2;
      ex_vs2_log2 = -4'sd3;  // vs2 is a mask register
    end else if (ctrl_i.bext_op == VOP_EXT) begin
      ex_vd_log2 = ex_lmul_log2;
      // imm[2:1]: 01=/8, 10=/4, 11=/2
      ex_vs2_log2 = ex_lmul_log2 -
                    (4'sd4 - 4'(signed'({2'b00, imm_i[2:1]})));
    end else begin
      ex_vd_log2 = ex_lmul_log2;
      ex_vs2_log2 = ex_lmul_log2;
    end
    ex_vs1_log2 = (ctrl_i.bext_op == VOP_GATHEREI16)
        ? (ex_lmul_log2 + 4'sd1 -
           4'(signed'({1'b0, sew_i})))
        : ex_lmul_log2;
  end
  // Register-number bits inside a group of 2^log2n registers
  // (none for a single register or a fractional group).
  function automatic logic [4:0] grp_mask(input logic signed [3:0] log2n);
    grp_mask = (log2n == 4'sd1) ? 5'b00001 :
               (log2n == 4'sd2) ? 5'b00011 :
               (log2n >= 4'sd3) ? 5'b00111 : 5'b00000;
  endfunction
  function automatic logic align_bad(
      input logic [4:0] regno, input logic signed [3:0] log2n);
    align_bad = |(regno & grp_mask(log2n));
  endfunction
  // viota.m: vs2 inside the vd group breaks the overlap rule
  // (RVV 1.0 sec. 15.8 / 5.2: reserved); trapped, as Spike does.
  // vd is LMUL-aligned here (else illegal anyway), so vs2 is in
  // the group iff it equals vd above the in-group bits.
  logic ex_iota_overlap;
  assign ex_iota_overlap = (ctrl_i.bext_op == VOP_IOTA) &&
      (((instr_i[24:20] ^ rd_i) & ~grp_mask(ex_lmul_log2)) == 5'd0);
  // Instructions that raise illegal-instruction when vstart != 0
  // (RVV 1.0): reductions (sec. 14), vcpop.m, vfirst.m, vmsbf.m,
  // vmsif.m, vmsof.m (15.2-15.6), viota.m (15.8), vcompress.vm
  // (16.5).
  assign vstart0_o = (ctrl_i.bext_op == VOP_RED) ||
      (ctrl_i.bext_op == VOP_WRED) ||
      (ctrl_i.bext_op == VOP_FRED) ||
      (ctrl_i.bext_op == VOP_FWRED) ||
      (ctrl_i.bext_op == VOP_CPOP) ||
      (ctrl_i.bext_op == VOP_FIRST) ||
      (ctrl_i.bext_op == VOP_MSBIT) ||
      (ctrl_i.bext_op == VOP_IOTA) ||
      (ctrl_i.bext_op == VOP_COMPRESS);
  logic vec_align_bad;
  assign vec_align_bad =
      (ctrl_i.bext_op != VOP_MVSX) &&
      (ctrl_i.bext_op != VOP_MVXS) &&
      (ctrl_i.bext_op != VOP_FMVFS) &&
      (ctrl_i.bext_op != VOP_CPOP) &&
      (ctrl_i.bext_op != VOP_FIRST) &&
      !(ctrl_i.mem_read || ctrl_i.mem_write) &&
      (align_bad(rd_i, ex_vd_log2) ||
       // vs2/vs1 group fields (vs1 only in VV form; the vs2
       // slot holds a stride/index group for LS, excluded)
       align_bad(instr_i[24:20], ex_vs2_log2) ||
       ((ctrl_i.fpu_aux == VFORM_VV) &&
        (ctrl_i.bext_op != VOP_RED) &&
        (ctrl_i.bext_op != VOP_WRED) &&
        (ctrl_i.bext_op != VOP_FRED) &&
        (ctrl_i.bext_op != VOP_FWRED) &&
        (ctrl_i.bext_op != VOP_EXT) &&
        (ctrl_i.bext_op != VOP_MSBIT) &&
        (ctrl_i.bext_op != VOP_MLOG) &&
        (ctrl_i.bext_op != VOP_COMPRESS) &&
        (ctrl_i.bext_op != VOP_IOTA) &&
        // FCVT/FUNARY carry a sub-op in the vs1 field, not
        // a register group.
        (ctrl_i.bext_op != VOP_FCVT) &&
        (ctrl_i.bext_op != VOP_FUNARY) &&
        (ctrl_i.bext_op != VOP_ID) &&
        (ctrl_i.bext_op != VOP_MVR) &&
        align_bad(instr_i[19:15], ex_vs1_log2)) ||
       // Masked destination may not overlap the v0 register,
       // except mask-register destinations (compares and
       // friends), which may write v0 under its own mask.
       (ctrl_i.vec_rd && !instr_i[25] &&
        !ex_is_mask_dest &&
        // Reductions write a single element and may target
        // v0 under a mask.
        (ctrl_i.bext_op != VOP_RED) &&
        (ctrl_i.bext_op != VOP_WRED) &&
        (ctrl_i.bext_op != VOP_FRED) &&
        (ctrl_i.bext_op != VOP_FWRED) &&
        (ctrl_i.bext_op != VOP_ADC) &&
        (ctrl_i.bext_op != VOP_SBC) &&
        (ctrl_i.bext_op != VOP_MERGE) &&
        (ctrl_i.bext_op != VOP_MADC) &&
        (ctrl_i.bext_op != VOP_MSBC) &&
        (rd_i < (5'd1 << ((ex_vd_log2 < 0) ? 3'd0
                                           : ex_vd_log2[2:0])))));
  // Widening needs SEW < ELEN and LMUL < 8; narrowing needs
  // 2*LMUL <= 8; extends need SEW >= 8*ratio.
  logic ex_vec_bad;
  assign ex_vec_bad =
      (ex_is_wide && ((sew_i == 3'd3) ||
                      (ex_lmul_log2 == 4'sd3))) ||
      // Widening reductions: 2*SEW dest, any LMUL.
      (((ctrl_i.bext_op == VOP_WRED) ||
        (ctrl_i.bext_op == VOP_FWRED)) &&
       (sew_i == 3'd3)) ||
      (ex_is_narrow && ((sew_i == 3'd3) ||
                        (ex_lmul_log2 == 4'sd3))) ||
      ((ctrl_i.bext_op == VOP_EXT) &&
       (4'(signed'({1'b0, sew_i})) <
        (4'sd4 - 4'(signed'({2'b00, imm_i[2:1]})))));
  // FP vector legality (stage 9): FS must be enabled, SEW
  // must name a supported FP width (32/64; no Zvfh/Zvfhmin),
  // and rounding forms need a legal dynamic frm. FPU op codes
  // ride in imm[4:0]: ADD/SUB/MUL/DIV are 0..3. At SEW=16 the
  // int16 <-> f32 conversions are defined by Zve32f/Zve64d
  // (their FP operand is EEW=32): vfwcvt.f.xu.v / f.x.v (sub-op
  // 10/11) and vfncvt.xu.f.w / x.f.w / rtz.xu.f.w / rtz.x.f.w
  // (16/17/22/23).
  logic ex_fp_vec, ex_fp_rounds, ex_fp_bad, ex_fp_cvt16;
  assign ex_fp_cvt16 = (sew_i == 3'd1) &&
      (ctrl_i.bext_op == VOP_FCVT) &&
      ((imm_i[4:1] == 4'b0101) ||
       (imm_i[4:1] == 4'b1000) ||
       (imm_i[4:1] == 4'b1011));
  assign ex_fp_vec =
      ((ctrl_i.bext_op >= VOP_FBIN) &&
       (ctrl_i.bext_op <= VOP_FMVFS)) ||
      (ctrl_i.vec && ctrl_i.fp_rs1 &&
       !ctrl_i.mem_read && !ctrl_i.mem_write);
  assign ex_fp_rounds =
      (((ctrl_i.bext_op == VOP_FBIN) ||
        (ctrl_i.bext_op == VOP_FBINW)) &&
       (imm_i[4:0] <= 5'd3)) ||
      (ctrl_i.bext_op == VOP_FMACC) ||
      (ctrl_i.bext_op == VOP_FMACCW) ||
      ((ctrl_i.bext_op == VOP_FUNARY) &&
       (imm_i[1:0] != 2'd1)) ||
      (((ctrl_i.bext_op == VOP_FRED) ||
        (ctrl_i.bext_op == VOP_FWRED)) &&
       (imm_i[1:0] < 2'd2)) ||
      ((ctrl_i.bext_op == VOP_FCVT) &&
       (imm_i[2:0] < 3'd6));
  assign ex_fp_bad = ex_fp_vec &&
      ((fs_i == 2'b00) || ((sew_i < 3'd2) && !ex_fp_cvt16) ||
       (ex_fp_rounds && (frm_i > 3'd4)));
  // Vector LS legality, by class (bext_op = VLS_*):
  // data EMUL in [1/8, 8] with group alignment; masked loads
  // may not overwrite v0. For indexed forms funct3 is the
  // index EEW and the data EEW is SEW; whole-register forms
  // align to the register count and must be unmasked.
  logic [2:0] ex_eew_code;
  logic signed [3:0] ex_emul_log2, ex_idx_emul_log2;
  logic [6:0] ex_vls_regs;  // NFIELDS * EMUL, up to 64
  logic ex_vls_bad;
  assign ex_eew_code = (ctrl_i.funct3 == 3'b000) ? 3'd0 :
                       (ctrl_i.funct3 == 3'b101) ? 3'd1 :
                       (ctrl_i.funct3 == 3'b110) ? 3'd2 : 3'd3;
  always_comb begin
    ex_emul_log2 = (ctrl_i.bext_op == VLS_INDEXED)
        ? ex_lmul_log2
        : (4'(signed'({1'b0, ex_eew_code})) -
           4'(signed'({1'b0, sew_i})) + ex_lmul_log2);
    ex_idx_emul_log2 = 4'(signed'({1'b0, ex_eew_code})) -
                       4'(signed'({1'b0, sew_i})) +
                       ex_lmul_log2;
    ex_vls_regs = (7'(instr_i[31:29]) + 7'd1) <<
                  ((ex_emul_log2 < 0) ? 3'd0 : ex_emul_log2[2:0]);
  end
  always_comb begin
    logic signed [3:0] whole_log2;
    whole_log2 = (instr_i[31:29] == 3'd1) ? 4'sd1 :
                 (instr_i[31:29] == 3'd3) ? 4'sd2 :
                 (instr_i[31:29] == 3'd7) ? 4'sd3 : 4'sd0;
    if (ctrl_i.bext_op == VLS_MASK) begin
      ex_vls_bad = !instr_i[25];  // vlm/vsm are unmasked-only
    end else if (ctrl_i.bext_op == VLS_WHOLE) begin
      ex_vls_bad = !instr_i[25] ||
                   align_bad(rd_i, whole_log2);
    end else begin
      ex_vls_bad = (ex_emul_log2 > 4'sd3) ||
          (ex_emul_log2 < -4'sd3) ||
          // At most 8 registers, and none past v31.
          (ex_vls_regs > 7'd8) ||
          ((7'(rd_i) + ex_vls_regs) > 7'd32) ||
          align_bad(rd_i, ex_emul_log2) ||
          ((ctrl_i.bext_op == VLS_INDEXED) &&
           ((ex_idx_emul_log2 > 4'sd3) ||
            (ex_idx_emul_log2 < -4'sd3) ||
            align_bad(instr_i[24:20], ex_idx_emul_log2))) ||
          (ctrl_i.mem_read && !instr_i[25] &&
           (rd_i < (5'd1 << ((ex_emul_log2 < 0) ? 3'd0
                                                : ex_emul_log2[2:0]))));
    end
  end
  assign illegal_o = ctrl_i.vec &&
      ((vs_i == 2'b00) ||
       // vmv<nr>r.v and whole-register transfers are legal
       // even with vill set.
       (!ctrl_i.vset && vill_i &&
        (ctrl_i.bext_op != VOP_MVR) &&
        (ctrl_i.bext_op != VLS_WHOLE)) ||
       (!ctrl_i.vset && vec_align_bad) ||
       (!ctrl_i.vset && ex_vec_bad) ||
       (!ctrl_i.vset && ex_fp_bad) ||
       (!ctrl_i.vset && ex_iota_overlap) ||
       (!ctrl_i.vset && vstart0_o && (vstart_i != 64'd0)) ||
       ((ctrl_i.mem_read || ctrl_i.mem_write) && ex_vls_bad));
endmodule
`default_nettype wire
