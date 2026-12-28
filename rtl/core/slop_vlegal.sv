// Which vector instructions are legal (RVV 1.0). The decoder has accepted
// the encoding; whether the instruction may run also depends on vtype,
// vstart, frm and mstatus, and on the numbers of its registers. An illegal
// one traps, writes nothing and does not reach the vector unit.
//
// slop_vrule looks at the instruction and says for each LMUL, each SEW and each
// LMUL/SEW whether it is illegal there. slop_vjudge chooses, when vtype is known: that can
// be late, behind a vset*. slop_vlegal is both in one.
`default_nettype none
module slop_vrule import slop_pkg::*, slop_vec_pkg::vrule_t; (
    // The instruction as decoded, and its bits.
    /* verilator lint_off UNUSEDSIGNAL */ // only the fields of vector instructions
    input  wire ctrl_t       ctrl_i,
    input  wire [31:0]       instr_i,
    input  wire [7:0]        imm_i,       // sub-operation
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [4:0]        rd_i,
    output vrule_t           rule_o,
    output wire              vstart0_o    // as in slop_vlegal
);
  // ---- Classes ----
  // vmv.s.x / vmv.x.s / vcpop / vfirst touch one register or
  // a scalar, so group rules do not apply; vmv<nr>r.v copies
  // whole registers independent of vtype (legal even with
  // vill set) and is handled by its own alignment rule.
  logic [6:0] op;
  logic       is_wide, is_narrow, is_mask_dest, is_red, is_ls, ruled;
  assign op = ctrl_i.bext_op;
  assign ruled = ctrl_i.vec && !ctrl_i.vset;
  assign is_ls = ctrl_i.mem_read || ctrl_i.mem_write;
  assign is_wide = ((op >= VOP_WADD) && (op <= VOP_WMACCUS)) || (op == VOP_FBINW) || (op == VOP_FMACCW) ||
                   ((op == VOP_FCVT) && (imm_i[4:3] == 2'b01));
  assign is_narrow = ((op >= VOP_NSRL) && (op <= VOP_NCLIPU)) || ((op == VOP_FCVT) && imm_i[4]);
  assign is_mask_dest = ((op >= VOP_CMPEQ) && (op <= VOP_CMPGT)) ||
                        (op inside {VOP_MADC, VOP_MSBC, VOP_MLOG, VOP_MSBIT, VOP_FCMP});
  assign is_red = op inside {VOP_RED, VOP_WRED, VOP_FRED, VOP_FWRED};
  // What a register is not good for. [n] is about a group of 2^n registers: the register does not
  // begin one, or v0 is in the one that it begins. No adder and no shifter, only a choice is
  // left when the size is known: the rule has to be ready when the instruction goes into a queue.
  typedef logic [1:0] size_t;             // log2 of the registers. Less than one counts as one
  function automatic logic [3:0] no_group(input logic [2:0] regno);
    return {|regno, |regno[1:0], regno[0], 1'b0};
  endfunction
  logic [3:0] vd_bad, vs1_bad, vs2_bad, vd_has_v0;
  assign vd_bad = no_group(rd_i[2:0]);
  assign vs1_bad = no_group(instr_i[17:15]);
  assign vs2_bad = no_group(instr_i[22:20]);
  assign vd_has_v0 = {rd_i[4:3] == '0, rd_i[4:2] == '0, rd_i[4:1] == '0, rd_i == '0};
  // Registers of vmv<nr>r.v, and of whole-register loads and stores
  size_t mvr_size, whole_size;
  assign mvr_size = (instr_i[19:15] == 5'd1) ? 2'd1 : (instr_i[19:15] == 5'd3) ? 2'd2
                  : (instr_i[19:15] == 5'd7) ? 2'd3 : 2'd0;
  assign whole_size = (instr_i[31:29] == 3'd1) ? 2'd1 : (instr_i[31:29] == 3'd3) ? 2'd2
                    : (instr_i[31:29] == 3'd7) ? 2'd3 : 2'd0;

  // ---- Arithmetic: groups ----
  logic grouped, vs1_group, no_v0;
  assign grouped = !is_ls && !(op inside {VOP_MVSX, VOP_MVXS, VOP_FMVFS, VOP_CPOP, VOP_FIRST});
  // vs1 is a group only in the VV form, and not if its field says more about the operation
  // or if it is a mask or a single element.
  assign vs1_group = grouped && (ctrl_i.fpu_aux == VFORM_VV) && !is_red &&
                     !(op inside {VOP_EXT, VOP_MSBIT, VOP_MLOG, VOP_COMPRESS, VOP_IOTA, VOP_FCVT, VOP_FUNARY,
                                  VOP_ID, VOP_MVR});
  // A masked destination may not overlap v0, except mask-register destinations (compares and
  // friends), which may write v0 under its own mask, and reductions, which write a single
  // element.
  assign no_v0 = grouped && ctrl_i.vec_rd && !instr_i[25] && !is_mask_dest && !is_red &&
                 !(op inside {VOP_ADC, VOP_SBC, VOP_MERGE});

  // ---- Loads and stores ----
  // By class (bext_op = VLS_*): data EMUL in [1/8, 8] with group alignment; masked loads
  // may not overwrite v0. For indexed forms funct3 is the
  // index EEW and the data EEW is SEW; whole-register forms
  // align to the register count and must be unmasked.
  logic       ls_groups, ls_indexed, ls_bad;
  size_t      eew;
  logic [3:0] data_bad;                   // with a group of 1 (or less), 2, 4, 8 registers
  assign ls_groups = is_ls && !(op inside {VLS_MASK, VLS_WHOLE});
  assign ls_indexed = op == VLS_INDEXED;
  assign ls_bad = is_ls && ((op == VLS_MASK) ? !instr_i[25]
                          : (op == VLS_WHOLE) && (!instr_i[25] || vd_bad[whole_size]));
  assign eew = (ctrl_i.funct3 == 3'b000) ? 2'd0 : (ctrl_i.funct3 == 3'b101) ? 2'd1
             : (ctrl_i.funct3 == 3'b110) ? 2'd2 : 2'd3;
  // NFIELDS groups have at most 8 registers, and none is past v31. nf is one less than NFIELDS, so
  // what counts is the carry of the first group's number in v24 to v31 and nf.
  logic [2:0] nf, last;
  logic [3:0] past;
  assign nf = instr_i[31:29];
  assign last = {3{&rd_i[4:3]}} & rd_i[2:0];
  assign past[0] = (last[2] && nf[2]) || ((last[2] || nf[2]) &&
                   ((last[1] && nf[1]) || ((last[1] || nf[1]) && last[0] && nf[0])));
  assign past[1] = nf[2] || (last[2] && nf[1]) || ((last[2] || nf[1]) && last[1] && nf[0]);
  assign past[2] = nf[2] || nf[1] || (last[2] && nf[0]);
  assign past[3] = nf != 3'd0;
  assign data_bad = past | vd_bad | (vd_has_v0 & {4{ctrl_i.mem_read && !instr_i[25]}});

  // ---- By LMUL ----
  // Classes of vd and vs2: a single register or a mask, or twice as wide as LMUL.
  logic vd_one, vs2_one, vs2_wide;
  assign vd_one = is_mask_dest || is_red;
  assign vs2_one = op inside {VOP_MLOG, VOP_MSBIT, VOP_IOTA};     // a mask
  assign vs2_wide = is_narrow || (op inside {VOP_WADDW, VOP_WADDUW, VOP_WSUBW, VOP_WSUBUW}) ||
                    ((op == VOP_FBINW) && imm_i[7]);
  for (genvar k = 0; k < 8; k++) begin : g_lmul
    localparam size_t ONE = (k > 3) ? 2'd0 : 2'(k);               // LMUL,
    localparam size_t TWO = (k > 3) ? 2'd0 : (k == 3) ? 2'd3 : 2'(k + 1);   // 2*LMUL (not with 8),
    localparam size_t HALF = (k > 3) ? 2'd0 : (k == 0) ? 2'd0 : 2'(k - 1);  // LMUL/2
    localparam size_t QUARTER = (k == 3) ? 2'd1 : 2'd0;           // and LMUL/4. LMUL/8 is one register
    size_t vd, vs2;
    always_comb begin
      vd = (op == VOP_MVR) ? mvr_size : vd_one ? 2'd0 : is_wide ? TWO : ONE;
      vs2 = (op == VOP_MVR) ? mvr_size : vs2_one ? 2'd0 : vs2_wide ? TWO : ONE;
      if (op == VOP_EXT)                  // imm[2:1]: 01=/8, 10=/4, 11=/2
        vs2 = (imm_i[2:1] == 2'd3) ? HALF : (imm_i[2:1] == 2'd2) ? QUARTER : 2'd0;
    end
    assign rule_o.lmul[k] = ruled &&
        (ls_bad || (ls_groups && ls_indexed && data_bad[ONE]) ||
         (grouped && (vd_bad[vd] || vs2_bad[vs2])) ||
         (vs1_group && (op != VOP_GATHEREI16) && vs1_bad[ONE]) ||
         (no_v0 && vd_has_v0[vd]) ||
         // Widening and narrowing need 2*LMUL <= 8.
         ((is_wide || is_narrow) && (k == 3)) ||
         // viota.m: vs2 inside the vd group breaks the overlap rule
         // (RVV 1.0 sec. 15.8 / 5.2: reserved); trapped, as Spike does.
         // vd is LMUL-aligned here (else illegal anyway), so vs2 is in
         // the group iff it equals vd above the in-group bits.
         ((op == VOP_IOTA) && (((instr_i[24:20] ^ rd_i) & (5'h1F << ONE)) == 5'd0)));
  end

  // ---- By SEW ----
  // FP vector legality (stage 9): FS must be enabled, SEW
  // must name a supported FP width (32/64; no Zvfh/Zvfhmin),
  // and rounding forms need a legal dynamic frm. FPU op codes
  // ride in imm[4:0]: ADD/SUB/MUL/DIV are 0..3. At SEW=16 the
  // int16 <-> f32 conversions are defined by Zve32f/Zve64d
  // (their FP operand is EEW=32): vfwcvt.f.xu.v / f.x.v (sub-op
  // 10/11) and vfncvt.xu.f.w / x.f.w / rtz.xu.f.w / rtz.x.f.w
  // (16/17/22/23).
  logic fp, cvt16;
  assign cvt16 = (op == VOP_FCVT) && (imm_i[4:1] inside {4'b0101, 4'b1000, 4'b1011});
  assign fp = ((op >= VOP_FBIN) && (op <= VOP_FMVFS)) || (ctrl_i.fp_rs1 && !is_ls);
  for (genvar s = 0; s < 4; s++) begin : g_sew
    // Widening and narrowing need SEW < ELEN, also reductions (2*SEW dest, any LMUL);
    // extends need SEW >= 8*ratio.
    assign rule_o.sew[s] = ruled &&
        (((is_wide || is_narrow || (op inside {VOP_WRED, VOP_FWRED})) && (s == 3)) ||
         ((op == VOP_EXT) && (3'(s) + {1'b0, imm_i[2:1]} < 3'd4)) ||
         (fp && (s < 2) && !(cvt16 && (s == 1))));
  end

  // ---- By LMUL/SEW: EMUL = EEW/SEW * LMUL ----
  for (genvar r = 0; r < 16; r++) begin : g_ratio
    logic [3:0] bad;                      // of the data or the indices, for each EEW
    for (genvar e = 0; e < 4; e++) begin : g_eew
      localparam int EMUL = r - 6 + e;    // log2
      if ((EMUL < -3) || (EMUL > 3)) begin : g_none
        assign bad[e] = 1'b1;
      end else begin : g_some
        assign bad[e] = ls_indexed ? vs2_bad[(EMUL < 0) ? 0 : EMUL] : data_bad[(EMUL < 0) ? 0 : EMUL];
      end
    end
    // The indices of vrgatherei16 have 16 bits: EMUL = 2*LMUL/SEW.
    localparam size_t INDEX = (r < 5) ? 2'd0 : (r > 8) ? 2'd3 : 2'(r - 5);
    assign rule_o.ratio[r] = ruled && (r < 10) &&
        ((ls_groups && bad[eew]) || (vs1_group && (op == VOP_GATHEREI16) && vs1_bad[INDEX]));
  end

  // ---- The rest ----
  assign rule_o.vec = ctrl_i.vec;
  // vmv<nr>r.v and whole-register transfers are legal even with vill set.
  assign rule_o.typed = ruled && !(op inside {VOP_MVR, VLS_WHOLE});
  assign rule_o.fp = ruled && fp;
  assign rule_o.rounds = ruled &&
      (((op inside {VOP_FBIN, VOP_FBINW}) && (imm_i[4:0] <= 5'd3)) || (op inside {VOP_FMACC, VOP_FMACCW}) ||
       ((op == VOP_FUNARY) && (imm_i[1:0] != 2'd1)) || ((op inside {VOP_FRED, VOP_FWRED}) && !imm_i[1]) ||
       ((op == VOP_FCVT) && (imm_i[2:0] < 3'd6)));
  // Instructions that raise illegal-instruction when vstart != 0
  // (RVV 1.0): reductions (sec. 14), vcpop.m, vfirst.m, vmsbf.m,
  // vmsif.m, vmsof.m (15.2-15.6), viota.m (15.8), vcompress.vm
  // (16.5).
  assign vstart0_o = is_red || (op inside {VOP_CPOP, VOP_FIRST, VOP_MSBIT, VOP_IOTA, VOP_COMPRESS});
  assign rule_o.vstart0 = ruled && vstart0_o;
endmodule

// Is it illegal in the state it would run with?
module slop_vjudge import slop_vec_pkg::*; (
    input  wire vrule_t      rule_i,
    input  wire              vill_i,      // vtype
    input  wire [2:0]        sew_i,
    input  wire [2:0]        lmul_i,
    input  wire [63:0]       vstart_i,
    input  wire [1:0]        vs_i,        // mstatus.VS, mstatus.FS: 0 is off
    input  wire [1:0]        fs_i,
    input  wire [2:0]        frm_i,
    output wire              illegal_o
);
  // LMUL/SEW is not calculated: the table is chosen from by vtype, which can come late.
  logic [63:0] by_type;
  for (genvar t = 0; t < 64; t++) begin : g_type
    assign by_type[t] = rule_i.ratio[vls_ratio(3'(t / 8), 3'(t % 8))];
  end
  // With vill the tables do not matter: an instruction that is legal then has no 1 in them, or all.
  assign illegal_o = (rule_i.vec && (vs_i == 2'b00)) || (rule_i.typed && vill_i) ||
                     rule_i.lmul[lmul_i] || rule_i.sew[sew_i[1:0]] || by_type[{sew_i, lmul_i}] ||
                     (rule_i.fp && (fs_i == 2'b00)) || (rule_i.rounds && (frm_i > 3'd4)) ||
                     (rule_i.vstart0 && (vstart_i != 64'd0));
endmodule

module slop_vlegal import slop_pkg::*; (
    // The instruction as decoded, and its bits.
    input  wire ctrl_t       ctrl_i,
    input  wire [31:0]       instr_i,
    input  wire [7:0]        imm_i,       // sub-operation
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
  slop_vec_pkg::vrule_t rule;
  slop_vrule u_rule (.ctrl_i, .instr_i, .imm_i, .rd_i, .rule_o(rule), .vstart0_o);
  slop_vjudge u_judge (.rule_i(rule), .vill_i, .sew_i, .lmul_i, .vstart_i, .vs_i, .fs_i, .frm_i, .illegal_o);
endmodule
`default_nettype wire
