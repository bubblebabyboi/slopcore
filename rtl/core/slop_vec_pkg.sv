// Slopcore in-house core: element helpers for slop_vec
// (issue #27; rounding/saturation restructured for logic
// depth in the element-serial rework, same results).
`default_nettype none
package slop_vec_pkg;
  import slop_pkg::*;

  // Element extraction at width code w (width = 8<<w, w<=3).
  function automatic logic [63:0] get_el(
      input logic [4095:0] grp, input int idx, input logic [2:0] w);
    logic [11:0] base;
    base = 12'(idx << (w + 3));
    unique case (w)
      3'd0: get_el = {56'd0, grp[base +: 8]};
      3'd1: get_el = {48'd0, grp[base +: 16]};
      3'd2: get_el = {32'd0, grp[base +: 32]};
      default: get_el = grp[base +: 64];
    endcase
  endfunction

  function automatic logic [63:0] sext_el(
      input logic [63:0] v, input logic [2:0] w);
    unique case (w)
      3'd0: sext_el = {{56{v[7]}}, v[7:0]};
      3'd1: sext_el = {{48{v[15]}}, v[15:0]};
      3'd2: sext_el = {{32{v[31]}}, v[31:0]};
      default: sext_el = v;
    endcase
  endfunction

  function automatic logic [4095:0] put_el(
      input logic [4095:0] grp, input int idx, input logic [2:0] w,
      input logic [63:0] v);
    put_el = grp;
    unique case (w)
      3'd0: put_el[idx*8 +: 8] = v[7:0];
      3'd1: put_el[idx*16 +: 16] = v[15:0];
      3'd2: put_el[idx*32 +: 32] = v[31:0];
      default: put_el[idx*64 +: 64] = v;
    endcase
  endfunction

  // What the integer datapath of slop_vec does for one operation (VOP_*).
  typedef enum logic [3:0] {R_OTHER, R_SUM, R_LEFT, R_LESS, R_SHIFT, R_AVG, R_CLIP,
                            R_ACC, R_MASK, R_DIV, R_MUL, R_FP} int_res_t;   // these five by its class
  typedef enum logic [1:0] {B_DW, B_ALL, B_SEW} int_b_t;
  typedef enum logic [2:0] {M_FIRST, M_LOGIC, M_EQ, M_LESS, M_CARRY} int_bit_t;
  typedef struct packed {
    int_res_t res;       // where the result comes from
    logic     sgn;       // signed operands. Else a is cut to the width of vd,
    logic     a_all;     // or not at all,
    int_b_t   b_is;      // and b to that, not at all, or to SEW
    logic     swap;      // b - a, b < a
    logic     sub;
    logic     carry;     // the mask bit is a carry,
    logic     to_mask;   // if the instruction has a mask
    logic     narrow;    // the shift amount has one bit more
    logic     rnd;       // round as vxrm says
    logic     sat;
    int_bit_t bit_is;    // the bit for a mask,
    logic     bit_not;   // or its opposite
    logic     mul_vd;    // multiplies vs1 and vd, else vs2 and vs1.
    logic     mul_sx;    // The first one
    logic     mul_sy;    // and the second one have a sign
  } int_ctl_t;

  function automatic int_ctl_t int_ctl(input logic [6:0] op);
    int_ctl_t c;
    c = '0;
    unique case (op)
      VOP_ADD, VOP_ADC: begin c.res = R_SUM; c.a_all = 1'b1; c.b_is = B_ALL; end
      VOP_SUB, VOP_RSUB, VOP_SBC: begin
        c.res = R_SUM; c.a_all = 1'b1; c.b_is = B_ALL; c.sub = 1'b1;
      end
      VOP_WADD, VOP_WADDW: begin c.res = R_SUM; c.sgn = 1'b1; end
      VOP_WSUB, VOP_WSUBW: begin c.res = R_SUM; c.sgn = 1'b1; c.sub = 1'b1; end
      VOP_WADDU, VOP_WADDUW: begin c.res = R_SUM; c.a_all = 1'b1; c.b_is = B_SEW; end
      VOP_WSUBU, VOP_WSUBUW: begin
        c.res = R_SUM; c.a_all = 1'b1; c.b_is = B_SEW; c.sub = 1'b1;
      end
      VOP_SLL: c.res = R_LEFT;
      VOP_MIN, VOP_MAX: begin c.res = R_LESS; c.sgn = 1'b1; c.sub = 1'b1; end
      VOP_MINU, VOP_MAXU: begin c.res = R_LESS; c.sub = 1'b1; end
      VOP_CMPLT, VOP_CMPLE, VOP_CMPGT: begin c.sgn = 1'b1; c.sub = 1'b1; end
      VOP_CMPLTU, VOP_CMPLEU, VOP_CMPGTU: c.sub = 1'b1;
      VOP_MADC: c.to_mask = 1'b1;
      VOP_MSBC: begin c.to_mask = 1'b1; c.sub = 1'b1; end
      VOP_SRL: c.res = R_SHIFT;
      VOP_SRA: begin c.res = R_SHIFT; c.sgn = 1'b1; end
      VOP_SSRL: begin c.res = R_SHIFT; c.rnd = 1'b1; end
      VOP_SSRA: begin c.res = R_SHIFT; c.rnd = 1'b1; c.sgn = 1'b1; end
      VOP_NSRL: begin c.res = R_SHIFT; c.narrow = 1'b1; c.a_all = 1'b1; end
      VOP_NSRA: begin c.res = R_SHIFT; c.narrow = 1'b1; c.sgn = 1'b1; end
      VOP_NCLIP: begin
        c.res = R_SHIFT; c.narrow = 1'b1; c.sgn = 1'b1; c.rnd = 1'b1; c.sat = 1'b1;
      end
      VOP_NCLIPU: begin
        c.res = R_SHIFT; c.narrow = 1'b1; c.a_all = 1'b1; c.rnd = 1'b1; c.sat = 1'b1;
      end
      VOP_AADD, VOP_AADDU, VOP_ASUB, VOP_ASUBU: begin
        c.res = R_AVG; c.rnd = 1'b1;
        c.sgn = (op == VOP_AADD) || (op == VOP_ASUB);
        c.sub = (op == VOP_ASUB) || (op == VOP_ASUBU);
      end
      VOP_SADD, VOP_SADDU, VOP_SSUB, VOP_SSUBU: begin
        c.res = R_CLIP; c.sat = 1'b1;
        c.sgn = (op == VOP_SADD) || (op == VOP_SSUB);
        c.sub = (op == VOP_SSUB) || (op == VOP_SSUBU);
      end
      VOP_SMUL: begin c.sat = 1'b1; c.sgn = 1'b1; end
      default: ;
    endcase
    c.swap = op inside {VOP_RSUB, VOP_MAX, VOP_MAXU, VOP_CMPLE, VOP_CMPLEU,
                        VOP_CMPGT, VOP_CMPGTU};
    unique case (op)
      VOP_CMPEQ, VOP_CMPNE: c.bit_is = M_EQ;
      VOP_CMPLTU, VOP_CMPLT, VOP_CMPGTU, VOP_CMPGT, VOP_MSBC, VOP_CMPLEU, VOP_CMPLE: c.bit_is = M_LESS;
      VOP_MADC: c.bit_is = M_CARRY;
      VOP_MLOG: c.bit_is = M_LOGIC;
      default:  c.bit_is = M_FIRST;        // vmsbf, vmsof, vmsif
    endcase
    c.bit_not = op inside {VOP_CMPNE, VOP_CMPLEU, VOP_CMPLE};
    c.carry = op inside {VOP_ADC, VOP_SBC, VOP_MADC, VOP_MSBC};
    c.mul_vd = op inside {VOP_MADD, VOP_NMSUB};
    c.mul_sx = op inside {VOP_MULH, VOP_SMUL, VOP_WMUL, VOP_WMACC, VOP_MULHSU, VOP_WMULSU, VOP_WMACCUS};
    c.mul_sy = op inside {VOP_MULH, VOP_SMUL, VOP_WMUL, VOP_WMACC, VOP_WMACCSU};
    return c;
  endfunction

  // Fixed-point rounding (vxrm): add one to what is left? guard is the
  // highest bit that fell out, rest says if there is a one below it. Round
  // to odd (3) changes the lowest bit instead.
  function automatic logic rnd_up(input logic [1:0] rm, input logic lsb,
                                  input logic guard, input logic rest);
    return (rm == 2'b00) ? guard : (rm == 2'b01) && guard && (rest || lsb);
  endfunction

  // Does v (65 bits with its sign) not fit into an element, whose bits are
  // ones? Signed: all bits from its sign on have to be the same.
  function automatic logic too_big(input logic [64:0] v, input logic sgn, input logic [63:0] ones);
    logic [64:0] value;
    value = {2'b0, ones[63:1]};
    return sgn ? (|(v & ~value)) && !(&(v | value)) : |(v & ~{1'b0, ones});
  endfunction
  // The same for v + 1 (bit 1) and for v (bit 0), before it is known which one is needed.
  // One below the smallest value rounds into the range.
  function automatic logic [1:0] too_big_up(input logic [64:0] v, input logic sgn, input logic [63:0] ones);
    logic [64:0] value, sign;
    logic        zeros, all;               // the bits from the sign on
    value = {2'b0, ones[63:1]};
    sign = {1'b0, ones} & ~value;
    zeros = !(|(v & ~value));
    all = &(v | value);
    if (sgn) return {zeros ? &(v | ~value) : !all && !(&(v | sign)), !zeros && !all};
    return {(&(v[63:0] | ~ones)) || (|(v & ~{1'b0, ones})), |(v & ~{1'b0, ones})};
  endfunction
  // Then it becomes the largest or the smallest one.
  function automatic logic [63:0] clip(input logic neg, input logic sgn, input logic [63:0] ones);
    return sgn ? {1'b0, ones[63:1]} ^ {64{neg}} : ones;
  endfunction

  // What a vector load or store does with each element (slop_vls). Element i lies at byte
  // i << eew of its group of registers.
  typedef struct packed {
    logic       load, whole, strided, indexed;
    logic       ff;                    // fault-only-first
    logic       unmasked, seg;
    logic       packs;                 // several elements may share an access
    logic [2:0] eew;                   // log2 of the bytes of an element,
    logic [2:0] idx_eew;               // and of an index
    logic [2:0] last_field;
    logic [3:0] field_stride;          // the next field is so many registers further
    logic [6:0] step;                  // bytes of memory from one element to the next, if not strided
    logic [9:0] len, first;            // bytes of the group: where it ends, and where it begins
    logic       some;                  // len is not 0
  } vls_ctl_t;
  // Elements to bytes. A choice, not a shifter: Yosys lets two shifters that are never used in the
  // same cycle share one, with the choice between them in front of it.
  function automatic logic [11:0] vls_scale(input logic [9:0] n, input logic [2:0] w);
    unique case (w)
      3'd0:    vls_scale = {2'b00, n};
      3'd1:    vls_scale = {1'b0, n, 1'b0};
      3'd2:    vls_scale = {n, 2'b00};
      default: vls_scale = {n[8:0], 3'b000};
    endcase
  endfunction
  // Only for loads and stores: then the lowest bits of op say which one it is (VLS_*).
  function automatic vls_ctl_t vls_ctl(
      input logic load,
      /* verilator lint_off UNUSEDSIGNAL */
      input logic [6:0] op,
      /* verilator lint_on UNUSEDSIGNAL */
      input logic [2:0] width, input logic vm, input logic [2:0] nf,
      input logic [2:0] sew, input logic [2:0] lmul, input logic [9:0] vl, input logic [8:0] vstart);
    vls_ctl_t d;
    logic mask;
    logic signed [3:0] lmul_log2, emul_log2;
    logic [11:0] first;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [11:0] len;
    /* verilator lint_on UNUSEDSIGNAL */
    mask = op[3:0] == VLS_MASK[3:0];
    d.load = load;
    d.whole = op[3:0] == VLS_WHOLE[3:0];
    d.strided = op[3:0] == VLS_STRIDED[3:0];
    d.indexed = op[3:0] == VLS_INDEXED[3:0];
    d.ff = op[3:0] == VLS_FF[3:0];
    d.unmasked = d.whole || mask || vm;
    d.seg = !d.whole && (nf != 3'd0);
    d.last_field = d.seg ? nf : 3'd0;
    d.idx_eew = (width == 3'b000) ? 3'd0 : (width == 3'b101) ? 3'd1 : (width == 3'b110) ? 3'd2 : 3'd3;
    // Whole registers go byte by byte, indexed elements have SEW.
    d.eew = d.whole ? 3'd0 : d.indexed ? sew : d.idx_eew;
    d.packs = !d.seg && !d.strided && !d.indexed && (d.eew != 3'd3);
    d.step = (7'(d.last_field) + 7'd1) << d.eew;
    // EMUL = (EEW/SEW)*LMUL
    lmul_log2 = {lmul[2], lmul};
    emul_log2 = mask ? 4'sd0 : 4'(signed'({1'b0, d.eew})) - 4'(signed'({1'b0, sew})) + lmul_log2;
    d.field_stride = 4'd1 << ((emul_log2 < 0) ? 3'd0 : emul_log2[2:0]);
    // A legal group has at most 512 bytes, but vstart may be any number. That of whole
    // registers counts elements of the width in the instruction.
    len = vls_scale(vl, d.eew);
    d.some = d.whole || (vl != 10'd0);
    d.len = d.whole ? {{1'b0, nf} + 4'd1, 6'd0} : mask ? {3'd0, vl[9:3]} + {9'd0, |vl[2:0]} : len[9:0];
    first = vls_scale({1'b0, vstart}, d.whole ? d.idx_eew : d.eew);
    d.first = (first[11:9] != 3'd0) ? 10'd512 : first[9:0];
    return d;
  endfunction

  // What an instruction asks of vtype, vstart, frm and mstatus (slop_vrule). It is known long before
  // the instruction runs, and with it only a choice is left (slop_vjudge). A bit of a table says that
  // the instruction is illegal there. All 0 if it is no vector instruction; vset* only has vec.
  typedef struct packed {
    logic        vec;
    logic        typed;                // not with vill
    logic        fp, rounds;           // not without FS; not with a reserved frm
    logic        vstart0;              // not if vstart is not 0
    logic [7:0]  lmul;                 // by vlmul
    logic [3:0]  sew;                  // by vsew
    logic [15:0] ratio;                // by vls_ratio(): LMUL/SEW
  } vrule_t;
  // 0 is LMUL = 1/8 with SEW = 64, 9 is LMUL = 8 with SEW = 8.
  function automatic logic [3:0] vls_ratio(input logic [2:0] sew, input logic [2:0] lmul);
    vls_ratio = {lmul[2], lmul} - {1'b0, sew} + 4'd6;
  endfunction
endpackage
`default_nettype wire
