// Element-serial vector execution unit (issue #23; timing
// rework for #32). VLEN=512, ELEN=64, one element per cycle
// through a 64-bit datapath, reading and writing the banked
// synchronous-read VRF (slop_vregfile) one 64-bit word
// per port per cycle. See docs/CORE.md "Vector unit" for the
// microarchitecture and per-op cycle counts.
//
// Pipeline (all three stages advance together; S2 may hold
// for multi-cycle elements and then back-pressures S1/S0):
//   S0  slot sequencer: element index over [vstart, vl)
//       (plus a seed slot and a final-write slot for
//       reductions); issues the three VRF word reads (A =
//       vs2 element / mask word, B = vs1 element / mask word,
//       C = old vd element / mask word) and samples v0[i].
//   S1  operand extract: picks the element out of each read
//       word (byte shift + width mask). vrgather.vv /
//       vrgatherei16 take a second S1 cycle that turns the
//       vs1 element into a vs2 read address.
//   S2  execute + write-back: single-cycle integer ALU,
//       fixed-point (vxrm/vxsat), compare/mask-bit and
//       reduction accumulators, or a multi-cycle sub-unit:
//       radix-2 restoring divider (SEW steps), or the FP
//       element sub-step(s) (widening FP ops take 2-3:
//       source conversions, then the operation), each one
//       operation on the core's multi-cycle scalar FPU
//       through the fpu_* ports, or a two-cycle
//       vfrec7/vfrsqrt7 estimate here; every sub-step
//       result is registered before use. The element
//       result is written with byte enables.
// With slop_cache_pkg::VRF_OREG (registered VRF read outputs,
// always on sky130) VRF reads take two cycles, and a stage R sits
// between S0 and S1 holding the slot whose reads are in flight
// (S0 -> R -> S1 -> S2 -> S3). The VRF port output registers load
// only when S1 can take R's slot (ld_*_o), so R and S1 stall
// together without losing read data; a vrgather.vv vs2 read takes a
// wait phase in S1.
// Mask-destination ops accumulate 64 result bits in a word
// register (seeded from the old vd word) and write it once
// per 64 elements. Prestart, tail and inactive elements are
// never written: agnostic policies behave as undisturbed (a
// spec-legal choice matching the Sail reference config).
//
// Handshake with the core: start_i (one cycle, all operand
// inputs valid) latches the instruction; busy_o is high
// until done_o, which stays high (with scalar_o / sat_o /
// fflags_o stable) until ack_i. kill_i abandons the op.
`default_nettype none
module slop_vec
  import slop_pkg::*, slop_vec_pkg::*, slop_fpu_pkg::*;
  import slop_cache_pkg::VRF_OREG;
(
    input  wire          clk_i,
    input  wire          rst_ni,
    input  wire          kill_i,
    input  wire          start_i,
    input  wire          ack_i,
    input  wire [6:0]    op_i,       // VOP_*
    input  wire [1:0]    form_i,     // VFORM_* (VV/VX/VI)
    input  wire [2:0]    sew_i,      // vtype.vsew (SEW = 8<<sew)
    input  wire [63:0]   vl_i,
    input  wire [63:0]   vstart_i,
    input  wire [63:0]   vlmax_i,    // elements in a full group
    input  wire          vta_i,
    input  wire          vma_i,
    input  wire          vm_i,       // 1 = unmasked
    input  wire [4:0]    vs2_i,      // register fields
    input  wire [4:0]    vs1_i,
    input  wire [4:0]    vd_i,
    input  wire [3:0]    nreg_i,     // vmv<nr>r.v register count
    input  wire [63:0]   scalar_i,   // rs1 / frs1 value (VX/VF)
    input  wire [63:0]   imm_i,      // imm5 / sub-operation
    input  wire [1:0]    vxrm_i,
    input  wire [2:0]    frm_i,

    // VRF ports (synchronous read: data valid 1 + VRF_OREG
    // cycles after re; see slop_vregfile for ld_*_o).
    output logic         ld_a_o,
    output logic         ld_b_o,
    output logic         ld_c_o,
    output logic         re_a_o,
    output logic [7:0]   raddr_a_o,
    input  wire  [63:0]  rdata_a_i,
    output logic         re_b_o,
    output logic [7:0]   raddr_b_o,
    input  wire  [63:0]  rdata_b_i,
    output logic         re_c_o,
    output logic [7:0]   raddr_c_o,
    input  wire  [63:0]  rdata_c_i,
    output logic [2:0]   same_o,     // the address read by C, B, A is waddr_o
    input  wire  [511:0] v0_i,
    output logic         we_o,
    output logic [7:0]   waddr_o,
    output logic [7:0]   wbe_o,
    output logic [63:0]  wdata_o,

    output logic         busy_o,
    output logic         done_o,
    output logic [63:0]  scalar_o,   // vmv.x.s / vcpop / vfirst / vfmv.f.s
    output logic         sat_o,      // an active element saturated
    output logic [4:0]   fflags_o,   // accrued FP flags

    // Shared scalar FPU (slop_fpu EX handshake). The core
    // routes these to its FPU while the unit is busy (the FPU
    // is otherwise idle then: it only serves the instruction in
    // EX). req stays high until done; the result is taken (ack)
    // the cycle done is seen.
    output logic         fpu_req_o,
    output logic         fpu_strm_o,   // streamed op (#112), one per cycle
    input  wire          fpu_sdone_i,  // its result, in order
    // Shared multiplier (slop_mul_pipe), one element per cycle: the
    // product of the operands given two cycles ago.
    output logic         mul_req_o,
    output logic [1:0]   mul_sgn_o,    // funct3[1:0]: signedness
    output logic [63:0]  mul_a_o,
    output logic [63:0]  mul_b_o,
    input  wire  [127:0] mul_prod_i,
    output logic [4:0]   fpu_op_o,
    output logic         fpu_fmt_d_o,
    output logic [2:0]   fpu_rm_o,
    output logic [63:0]  fpu_a_o,
    output logic [63:0]  fpu_b_o,
    output logic [63:0]  fpu_c_o,
    output logic [1:0]   fpu_aux_o,
    input  wire          fpu_done_i,
    input  wire  [63:0]  fpu_result_i,     // one cycle after fpu_done_i or fpu_sdone_i
    input  wire  [4:0]   fpu_flags_i
);

  // Agnostic policies behave as undisturbed in this
  // implementation, so vta_i/vma_i do not change any result.
  wire unused_agnostic = vta_i ^ vma_i;

  // ------------------------------------------------------------
  // Helpers
  // ------------------------------------------------------------
  function automatic logic [63:0] ones_w(input logic [2:0] w);
    unique case (w)
      3'd0: ones_w = 64'h0000_0000_0000_00ff;
      3'd1: ones_w = 64'h0000_0000_0000_ffff;
      3'd2: ones_w = 64'h0000_0000_ffff_ffff;
      default: ones_w = 64'hffff_ffff_ffff_ffff;
    endcase
  endfunction
  /* verilator lint_off UNUSEDSIGNAL */
  // VRF word of element idx (width code w) in its group, and the address
  // if that starts at register r; groups wrap mod 32 regs.
  function automatic logic [7:0] el_row(input logic [9:0] idx, input logic [2:0] w);
    logic [12:0] bo;
    bo = 13'(idx) << w;
    el_row = bo[10:3];
  endfunction
  function automatic logic [7:0] el_addr(
      input logic [4:0] r, input logic [9:0] idx, input logic [2:0] w);
    el_addr = {r, 3'b000} + el_row(idx, w);
  endfunction
  // Byte offset of element idx inside its word.
  function automatic logic [2:0] el_off(
      input logic [9:0] idx, input logic [2:0] w);
    logic [12:0] bo;
    bo = 13'(idx) << w;
    el_off = bo[2:0];
  endfunction
  // Word that holds mask bit idx, and its address in register r.
  function automatic logic [7:0] bit_row(input logic [9:0] idx);
    bit_row = {5'd0, idx[8:6]};
  endfunction
  function automatic logic [7:0] bit_addr(
      input logic [4:0] r, input logic [9:0] idx);
    bit_addr = {r, 3'b000} + bit_row(idx);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  function automatic logic [63:0] ext_el(
      input logic [63:0] word, input logic [9:0] idx, input logic [2:0] w);
    ext_el = (word >> {el_off(idx, w), 3'b000}) & ones_w(w);
  endfunction
  function automatic logic [7:0] be_w(input logic [2:0] w);
    unique case (w)
      3'd0: be_w = 8'h01;
      3'd1: be_w = 8'h03;
      3'd2: be_w = 8'h0f;
      default: be_w = 8'hff;
    endcase
  endfunction

  // Op classification (shared by start-time and run-time).
  function automatic logic f_wide(input logic [6:0] op, input logic [4:0] imm);
    f_wide = ((op >= VOP_WADD) && (op <= VOP_WMACCUS)) ||
             (op == VOP_WRED) || (op == VOP_FBINW) || (op == VOP_FMACCW) ||
             ((op == VOP_FCVT) && (imm[4:0] >= 5'd8) && (imm[4:0] < 5'd16));
  endfunction
  function automatic logic f_narrow(input logic [6:0] op, input logic [4:0] imm);
    f_narrow = ((op >= VOP_NSRL) && (op <= VOP_NCLIPU)) ||
               ((op == VOP_FCVT) && (imm[4:0] >= 5'd16));
  endfunction
  // Classes of operations.
  typedef struct packed {
    logic mvr;        // vmv<nr>r.v
    logic mask_dest;  // writes a mask
    logic mask_src;   // vs2 is a mask (bit i)
    logic mask_b;     // vs1 is one
    logic red;        // reductions
    logic gvv;        // vrgather with indices from vs1
    logic mul;
    logic div;
    logic fp;
    logic strm;       // FP ops streamed through the FPU's stages (#112): element-wise,
                      // one step per element, on add, sub, mul or the FMA family
    logic unmasked;   // v0 is an operand, not a mask
    logic scalar;     // writes no vector register
  } vec_class_t;

  function automatic vec_class_t vec_class(input logic [6:0] op, input logic [1:0] form,
                                           input logic [4:0] fpu_op);
    vec_class_t k;
    k.mvr = op == VOP_MVR;
    k.mask_dest = (op == VOP_MADC) || (op == VOP_MSBC) ||
        ((op >= VOP_CMPEQ) && (op <= VOP_CMPGT)) ||
        (op == VOP_MLOG) || (op == VOP_MSBIT) || (op == VOP_FCMP);
    k.mask_src = (op == VOP_MLOG) || (op == VOP_MSBIT) ||
        (op == VOP_IOTA) || (op == VOP_CPOP) || (op == VOP_FIRST);
    k.mask_b = (op == VOP_COMPRESS) || (op == VOP_MLOG);
    k.red = (op == VOP_RED) || (op == VOP_WRED) || (op == VOP_FRED) || (op == VOP_FWRED);
    k.gvv = ((op == VOP_GATHER) && (form == VFORM_VV)) || (op == VOP_GATHEREI16);
    k.mul = ((op >= VOP_MUL) && (op <= VOP_NMSUB)) || (op == VOP_SMUL) ||
            ((op >= VOP_WMUL) && (op <= VOP_WMACCUS));
    k.div = (op >= VOP_DIV) && (op <= VOP_REMU);
    k.fp = (op >= VOP_FBIN) && (op <= VOP_FWRED);
    k.strm = (op == VOP_FMACC) ||
        ((op == VOP_FBIN) && ((fpu_op == FPU_ADD) || (fpu_op == FPU_SUB) ||
                              (fpu_op == FPU_MUL)));
    k.unmasked = (op == VOP_ADC) || (op == VOP_SBC) || (op == VOP_MERGE);
    k.scalar = (op == VOP_MVXS) || (op == VOP_FMVFS) || (op == VOP_CPOP) || (op == VOP_FIRST);
    return k;
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */ // only some classes have a result of their own
  function automatic int_ctl_t ctl_of(input logic [6:0] op, input vec_class_t k, input logic [2:0] imm);
  /* verilator lint_on UNUSEDSIGNAL */
    ctl_of = int_ctl(op);
    if (k.red) ctl_of.res = R_ACC;
    else if (k.mask_dest) ctl_of.res = R_MASK;
    else if (k.div) ctl_of.res = R_DIV;
    else if (k.fp) ctl_of.res = R_FP;
    else if (k.mul) ctl_of.res = R_MUL;
    if ((op == VOP_EXT) || (op == VOP_WRED)) ctl_of.sgn = imm[0];
    if (op == VOP_RED) ctl_of.sgn = imm[2] && imm[0];             // min, max
    if ((op == VOP_DIV) || (op == VOP_REM)) ctl_of.sgn = 1'b1;
  endfunction

  // One step of an element on the FPU: the operation, and where its operands come from.
  typedef enum logic [2:0] {A_VS2, A_VS1, A_OLD, A_FA, A_ACC} fp_a_t;
  typedef enum logic [1:0] {B_VS1, B_VS2, B_FA, B_FB} fp_b_t;
  typedef enum logic [1:0] {C_OLD, C_VS2, C_FA} fp_c_t;
  typedef struct packed {
    logic [4:0] op;
    logic       dbl;
    logic [2:0] rm;
    logic [1:0] aux;
    logic       est, rsqrt;                // vfrec7 and vfrsqrt7, not on the FPU
    fp_a_t      a;
    fp_b_t      b;
    fp_c_t      c;
    logic       a_box, b_box, c_box;       // a single, so the upper half is ones
    logic       a_ext;                     // a signed integer of 16 bits
  } fp_step_t;

  function automatic fp_step_t fp_step_of(input logic [6:0] op, input logic [1:0] form,
                                          input logic [7:0] imm, input logic [2:0] sew,
                                          input logic [2:0] aw, input logic [2:0] dw,
                                          input logic [2:0] frm, input logic [1:0] step);
    fp_step_t k;
    logic     single, single1, swap;
    single = sew == 3'd2;
    single1 = single && (form == VFORM_VV);  // a scalar is boxed already
    swap = 1'b0;
    k = '{op: FPU_F2F, dbl: 1'b1, rm: frm, aux: 2'd0, est: 1'b0, rsqrt: 1'b0,
          a: A_VS2, b: B_VS1, c: C_OLD, a_box: single, b_box: single1, c_box: single, a_ext: 1'b0};
    unique case (op)
      VOP_FBIN: begin
        k.op = imm[4:0];
        k.dbl = sew == 3'd3;
        swap = imm[7];                     // vfrsub, vfrdiv
        k.aux = imm[6:5];
      end
      VOP_FBINW: begin
        // Singles are first widened to double (exactly, except the signaling of an
        // sNaN). The .w forms (imm[7]) read vs2 as doubles and begin with vs1.
        if ((step == 2'd0) && !imm[7]) k.a_box = 1'b1;
        else if (step == (imm[7] ? 2'd0 : 2'd1)) begin
          k.a = A_VS1;
          k.a_box = form == VFORM_VV;
        end else begin
          k.op = imm[4:0];
          k.a = imm[7] ? A_VS2 : A_FA;
          k.b = B_FB;
          {k.a_box, k.b_box} = 2'b00;
          k.aux = imm[6:5];
        end
      end
      VOP_FMACC, VOP_FMACCW: begin
        // macc: vd = vs2*vs1 + vd; madd (imm[7]): vd = vs1*vd + vs2.
        // Vector funct6[1:0] (imm[6:5]): 00 macc (+p+c), 01 nmacc
        // (-p-c), 10 msac (+p-c), 11 nmsac (-p+c).
        if ((op == VOP_FMACCW) && (step == 2'd1)) begin
          k.a = A_VS1;
          k.a_box = single1;
        end else if ((op != VOP_FMACCW) || (step != 2'd0)) begin
          k.op = (imm[6] ^ imm[5]) ? (imm[5] ? FPU_FNMA : FPU_FMS)
                                   : (imm[5] ? FPU_FNMS : FPU_FMA);
          k.dbl = (op == VOP_FMACCW) || (sew == 3'd3);
          k.aux = imm[6:5];
          if (op == VOP_FMACCW) begin
            k.a = A_FA;
            k.b = B_FB;
            {k.a_box, k.b_box, k.c_box} = 3'b000;
          end
          if (imm[7]) begin
            k.a = A_OLD;
            k.c = (op == VOP_FMACCW) ? C_FA : C_VS2;
          end
        end
      end
      VOP_FCMP: begin
        // imm[2:0]: 0 eq, 1 ne, 2 lt, 3 le, 4 gt, 5 ge. gt/ge
        // swap operands; ne inverts eq. Scalar CMP aux: 0 le,
        // 1 lt, 2 eq (quiet for eq, signaling otherwise).
        k.op = FPU_CMP;
        k.dbl = sew == 3'd3;
        swap = imm[2:0] >= 3'd4;
        k.aux = ((imm[2:0] == 3'd3) || (imm[2:0] == 3'd5)) ? 2'd0 :
                ((imm[2:0] == 3'd2) || (imm[2:0] == 3'd4)) ? 2'd1 : 2'd2;
      end
      VOP_FUNARY: begin
        // imm[1:0]: 0 sqrt, 1 class, 2 rsqrt7, 3 rec7.
        k.op = (imm[1:0] == 2'd0) ? FPU_SQRT : FPU_CLASS;
        k.dbl = sew == 3'd3;
        k.est = imm[1:0] >= 2'd2;
        k.rsqrt = imm[1:0] == 2'd2;
      end
      VOP_FCVT: begin
        // Sub-op imm[4:0] (the vs1 field): 0..7 plain, 8..15
        // widening, 16..23 narrowing; low bits 0 xu.f, 1 x.f,
        // 2 f.xu, 3 f.x, 4 f.f, 5 rod, 6/7 rtz x(u).f.
        k.a_box = aw == 3'd2;
        unique case (imm[2:0])
          3'd0, 3'd1, 3'd6, 3'd7: begin  // float -> int
            k.op = FPU_F2I;
            k.dbl = aw == 3'd3;
            if (imm[2:0] >= 3'd6) k.rm = 3'b001;
            k.aux = {dw == 3'd3, (imm[2:0] == 3'd0) || (imm[2:0] == 3'd6)};
          end
          3'd2, 3'd3: begin  // int -> float
            k.op = FPU_I2F;
            k.dbl = dw == 3'd3;
            // vfwcvt.f.x.v at SEW=16: the FPU's W form reads a
            // 32-bit integer, so the int16 element is sign-extended.
            k.a_box = 1'b0;
            k.a_ext = (aw == 3'd1) && imm[0];
            k.aux = {aw == 3'd3, imm[2:0] == 3'd2};
          end
          default: begin  // float -> float (narrow/widen)
            k.dbl = dw == 3'd3;
            if (imm[2:0] == 3'd5) k.rm = 3'b101;
          end
        endcase
      end
      VOP_FRED, VOP_FWRED: begin
        // Fold into acc (seeded by vs1[0]); imm[1:0]: 0 usum,
        // 1 osum, 2 min, 3 max. Both sums fold sequentially.
        if ((op == VOP_FWRED) && (step == 2'd0)) k.a_box = 1'b1;
        else begin
          k.op = (imm[1:0] < 2'd2) ? FPU_ADD : FPU_MINMAX;
          k.dbl = (op == VOP_FWRED) || (sew == 3'd3);
          k.a = A_ACC;
          k.a_box = 1'b0;
          k.b = (op == VOP_FWRED) ? B_FA : B_VS2;
          k.b_box = (op != VOP_FWRED) && single;
          k.aux = {1'b0, imm[0]};
        end
      end
      default: ;
    endcase
    if (swap) begin
      k.a = A_VS1;
      k.b = B_VS2;
      k.a_box = single1;
      k.b_box = single;
    end
    return k;
  endfunction

  // The operands of a step: elements of vs2, vs1 and vd, what earlier steps left in fa
  // and fb, and the sum so far.
  typedef struct packed {
    logic [63:0] a, b, c;
  } fp_opnd_t;
  /* verilator lint_off UNUSEDSIGNAL */ // of k only the choice
  function automatic fp_opnd_t fp_opnd_of(input fp_step_t k, input logic [63:0] a,
                                          input logic [63:0] b, input logic [63:0] old,
                                          input logic [63:0] fa, input logic [63:0] fb,
                                          input logic [63:0] acc);
    fp_opnd_t o;
    unique case (k.a)
      A_VS1:   o.a = b;
      A_OLD:   o.a = old;
      A_FA:    o.a = fa;
      A_ACC:   o.a = acc;
      default: o.a = a;
    endcase
    unique case (k.b)
      B_VS2:   o.b = a;
      B_FA:    o.b = fa;
      B_FB:    o.b = fb;
      default: o.b = b;
    endcase
    unique case (k.c)
      C_VS2:   o.c = a;
      C_FA:    o.c = fa;
      default: o.c = old;
    endcase
    if (k.a_box) o.a[63:32] = '1;
    if (k.b_box) o.b[63:32] = '1;
    if (k.c_box) o.c[63:32] = '1;
    if (k.a_ext && a[15]) o.a[63:16] = '1;    // these bits of a are 0
    return o;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------------------
  // Instruction state (latched at start)
  // ------------------------------------------------------------
  logic        run_q;
  logic [6:0]  op_q;
  logic [1:0]  form_q;
  logic [2:0]  sew_q, dw_q, aw_q;
  logic [2:0]  bw_q;               // the width of the elements read from vs1
  logic        vm_q;
  logic [4:0]  vs2_q, vs1_q, vd_q;
  logic [63:0] scalar_q, imm_q;
  logic [1:0]  vxrm_q;
  logic [2:0]  frm_q;
  logic [9:0]  vl10_q, vlmax10_q, beg_q, end_q;
  logic [9:0]  off10_q, lim_q;     // slide offset / slidedown limit
  logic        off_ok_q;           // slideup offset < 512 / slidedown offset or gather index ok
  logic [9:0]  ai_q;               // the element of vs2 that S0 reads. It goes along with i0_q,
  logic        fixed_q;            // or stays: vrgather .vx/.vi

  // Start-time decode of the incoming instruction.
  logic [2:0]  dw_i, aw_i;
  logic [9:0]  vl10_i, vstart10_i, beg_i, end_i;
  logic        any_i;              // beg_i < end_i, but without waiting for them
  logic        wide_i, narrow_i;
  logic [63:0] off64_i;
  assign wide_i = f_wide(op_i, imm_i[4:0]);
  assign narrow_i = f_narrow(op_i, imm_i[4:0]);
  assign dw_i = wide_i ? ((sew_i >= 3'd3) ? 3'd3 : (sew_i + 3'd1)) : sew_i;
  always_comb begin
    if (narrow_i || (op_i == VOP_WADDW) || (op_i == VOP_WADDUW) ||
        (op_i == VOP_WSUBW) || (op_i == VOP_WSUBUW) ||
        ((op_i == VOP_FBINW) && imm_i[7])) begin
      aw_i = (sew_i >= 3'd3) ? 3'd3 : (sew_i + 3'd1);
    end else if (op_i == VOP_EXT) begin
      // imm[2:1]: 01=/8, 10=/4, 11=/2 (legality in the core).
      aw_i = sew_i - (3'd4 - {1'b0, imm_i[2:1]});
    end else begin
      aw_i = sew_i;
    end
  end
  assign vl10_i = (vl_i > 64'd512) ? 10'd512 : vl_i[9:0];
  // vmv<nr>r.v prestart byte offset (vstart in SEW elements).
  logic [12:0] mvr_boff_i;
  assign mvr_boff_i = 13'(vstart10_i) << sew_i;
  assign vstart10_i = (vstart_i > 64'd512) ? 10'd512 : vstart_i[9:0];
  always_comb begin
    if (op_i == VOP_MVR) begin
      // Whole-register move: EEW = SEW, elements [vstart, evl)
      // copied a word at a time; prestart bytes of the first
      // word are masked off (mvr_be0_q).
      end_i = {3'b000, nreg_i, 3'b000};          // words to copy
      beg_i = (mvr_boff_i >= {3'b000, nreg_i, 6'd0}) ? end_i
                                              : {3'b000, mvr_boff_i[9:3]};
    end else if ((op_i == VOP_MVXS) || (op_i == VOP_FMVFS)) begin
      beg_i = 10'd0;                     // element 0 regardless of vl
      end_i = 10'd1;
    end else if (op_i == VOP_MVSX) begin
      beg_i = 10'd0;
      end_i = ((vstart_i == 64'd0) && (vl_i != 64'd0)) ? 10'd1 : 10'd0;
    end else begin
      end_i = vl10_i;
      beg_i = (vstart10_i > vl10_i) ? vl10_i : vstart10_i;
    end
  end
  always_comb begin
    unique case (op_i)
      VOP_MVR:             any_i = vstart_i < ({54'd0, nreg_i, 6'd0} >> sew_i);
      VOP_MVXS, VOP_FMVFS: any_i = 1'b1;
      VOP_MVSX:            any_i = (vstart_i == 64'd0) && (vl_i != 64'd0);
      default:             any_i = (vstart_i < vl_i) && (vstart_i < 64'd512);
    endcase
  end
  assign off64_i = (form_i == VFORM_VX) ? scalar_i : {59'd0, imm_i[4:0]};
  // The first element of vs2: beg_i, moved by a slide, or the index of vrgather.vx/.vi. If there
  // are elements, beg_i is vstart, so nothing waits for it. An offset is subtracted as
  // its complement, with a carry from the lowest bit.
  logic [9:0] ai_from, ai_by, ai_i;
  logic       ai_carry;
  /* verilator lint_off UNUSEDSIGNAL */
  logic       ai_below;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
    ai_from = (op_i inside {VOP_GATHER, VOP_MVXS, VOP_FMVFS}) ? 10'd0 : vstart_i[9:0];
    ai_by = 10'd0;
    ai_carry = 1'b0;
    unique case (op_i)
      VOP_SLIDEUP:                {ai_by, ai_carry} = {~off64_i[9:0], 1'b1};
      VOP_SLIDEDOWN, VOP_GATHER:  ai_by = off64_i[9:0];
      VOP_SLIDE1UP:               ai_by = '1;
      VOP_SLIDE1DOWN:             ai_carry = 1'b1;
      default: ;
    endcase
  end
  assign {ai_i, ai_below} = {ai_from, 1'b1} + {ai_by, ai_carry};

  // ------------------------------------------------------------
  // Run-time classification (decoded at the start)
  // ------------------------------------------------------------
  logic is_mvr, is_mask_dest, is_mask_src, is_mask_b, is_red, is_gvv, is_mul, is_div;
  logic is_fp, is_strm, unmasked_op, is_scalar_op;
  vec_class_t class_i, k_q;
  assign class_i = vec_class(op_i, form_i, imm_i[4:0]);
  assign {is_mvr, is_mask_dest, is_mask_src, is_mask_b, is_red, is_gvv, is_mul, is_div, is_fp, is_strm,
          unmasked_op, is_scalar_op} = k_q;

  // ------------------------------------------------------------
  // Pipeline registers
  // ------------------------------------------------------------
  localparam logic [1:0] PH_SEED = 2'd0, PH_ELEM = 2'd1, PH_FIN = 2'd2,
                         PH_END = 2'd3;
  localparam logic [1:0] K_SEED = 2'd0, K_ELEM = 2'd1, K_FIN = 2'd2;

  logic [1:0] s0_ph_q;
  logic [9:0] i0_q;

  // R (VRF_OREG only): the slot whose VRF reads are in flight.
  logic       r_v_q;
  logic [1:0] r_kind_q;
  logic [9:0] r_i_q, r_ai_q;
  logic       r_m_q, r_first_q, r_last_q, r_skip_q;

  // s1_ph_q: vrgather.vv phase in S1 (0 = issue the vs2 read,
  // 1 = read latency wait (VRF_OREG), 2 = vs2 data valid).
  logic       s1_v_q;
  logic [1:0] s1_ph_q;
  logic [1:0] s1_kind_q;
  logic [9:0] s1_i_q, s1_ai_q;
  logic       s1_m_q, s1_first_q, s1_last_q;
  logic       s1_skip_q;
  logic [2:0] s1_boff_q;           // the byte at which the element of vs1 begins

  logic        s2_v_q;
  logic [1:0]  s2_kind_q;
  logic [9:0]  s2_i_q;
  logic [63:0] s2_a_q, s2_b_q, s2_old_q, s2_cw_q;
  logic        s2_abit_q, s2_bbit_q, s2_m_q, s2_first_q, s2_last_q;
  logic        s2_skip_q;
  logic [6:0]  s2_step_q;
  logic        s2_long_q, s2_end_q;      // it takes several steps, and this is the last one

  // Multi-cycle datapath registers.
  logic [127:0] mprod_q;            // signed product
  logic [63:0]  my_q;               // divisor magnitude
  logic         mneg_q, rneg_q;     // quotient and remainder signs
  logic         mzero_q;            // the divisor is 0
  logic [63:0]  drem_q;             // divider partial remainder
  logic [63:0]  dquo_q;             // dividend in / quotient out
  logic [63:0]  fa_q, fb_q;         // FP converted operands
  logic [4:0]   fl_q;               // FP flags of earlier sub-steps

  // Op-level accumulators.
  logic [63:0] acc_q;      // reduction accumulator / mask word
  logic [9:0]  cnt_q;      // viota / vcpop count, vcompress pointer
  logic        cnt_ok_q;   // vcompress pointer still inside the group
  logic        seen_q;     // vmsbf/vmsif/vmsof
  logic        sat_q;
  logic [4:0]  ff_q;
  logic [63:0] sres_q;     // scalar result

  // ------------------------------------------------------------
  // S2: execute
  // ------------------------------------------------------------
  logic        s2_done;    // element (slot) completes this cycle
  logic        s2_we, s2_wfull;
  logic [7:0]  s2_wfbe, w_fbe_q, mvr_be0_q;  // full-word byte mask
  logic [7:0]  s2_waddr;
  logic [2:0]  s2_ww, s2_woff;
  logic [63:0] s2_wdata;
  // S3 write-back register: the S2 result (raw element or whole
  // word) is placed into its word with byte enables one cycle
  // later, keeping the formatting shifter off the execute path.
  logic        w_v_q, w_full_q;
  logic [7:0]  w_addr_q;
  logic [2:0]  w_w_q, w_off_q;
  logic [63:0] w_d_q;
  logic        w_clip_q;                 // instead the largest or the smallest value:
  logic [4:0]  w_lim_q;                  // its bits 63, 31, 15 and 7 are 3 to 0, all others 4
  // Write combining. The port-C read of each element is the whole old
  // vd word; it travels with the element (row, "still current" flag
  // cleared by any write to that row while the element is in S1/S2).
  // comb_* is the last word S3 wrote, when that write was full-word.
  logic [7:0]  r_crow_q, s1_crow_q, s2_crow_q, w_crow_q;
  logic        r_cok_q, s1_cok_q, s2_cok_q, w_cok_q;
  logic [63:0] w_cw_q;
  logic        comb_v_q;
  logic [7:0]  comb_addr_q;
  logic [63:0] comb_q;

  logic s2_free, s1_ready, s1_adv, s1_free, s0_issue, s0_want, s1_gissue, s1_gwant;
  logic coll_g, coll_s0;     // that read would hit a partial write of S3
  logic r_adv, r_free, s1_load;
  assign s2_free = !s2_v_q || s2_done;
  assign s1_ready = !(is_gvv && (s1_kind_q == K_ELEM) && (s1_ph_q != 2'd2));
  assign s1_adv = s1_v_q && s1_ready && s2_free;
  assign s1_free = !s1_v_q || s1_adv;
  assign r_adv = r_v_q && s1_free;
  assign r_free = !r_v_q || r_adv;
  // S0 issues into R (VRF_OREG) or straight into S1.
  assign s0_want = run_q && (s0_ph_q != PH_END) &&
                   (VRF_OREG ? r_free : s1_free);
  assign s1_load = VRF_OREG ? r_adv : s0_issue;
  // VRF output registers (VRF_OREG): load R's read data as the slot
  // moves to S1 (any cycle S1 is free; with R empty the load is
  // unused), and the vrgather.vv vs2 read in its wait phase.
  assign ld_a_o = s1_free ||
                  (s1_v_q && is_gvv && (s1_kind_q == K_ELEM) && (s1_ph_q == 2'd1));
  assign ld_b_o = s1_free;
  assign ld_c_o = s1_free;
  // VRF read/write row collisions. SRAM macros (e.g. the sky130
  // OpenRAM 1rw1r) leave a read of the row written in the same cycle
  // undefined, so the VRF never relies on the array for it:
  //  * S3 turns element writes into full-word writes whenever it
  //    knows the whole word (write combining, below); a read that
  //    collides with a full-word write is served entirely from the
  //    write data by slop_vregfile, without reading the array;
  //  * a read that would collide with a partial write is not issued
  //    and retried the next cycle. The write is older and always
  //    proceeds, so the retry cannot deadlock (S3 drains).
  // A gather in S1 needs the ports for itself.
  assign s0_issue = s0_want && !s1_gwant && !coll_s0;

  // ---- Element operands in S2 ----
  logic [63:0] a, b, old_el, ones_s, ones_v;
  assign a = s2_a_q;
  assign b = s2_b_q;
  assign old_el = s2_old_q;
  assign ones_s = ones_w(sew_q);
  assign ones_v = ones_w(dw_q);

  // ---- Single-cycle integer / fixed-point element result ----
  // One adder for all that adds, subtracts or compares, one right shifter that
  // rounds, and one saturation. What they do is decoded once, at the start.
  int_ctl_t    c_q;
  // The operands are cut or extended to their width on the way into S2, and swapped and
  // inverted for a subtraction (op_x_q, op_y_q; bit 64 is the sign, or 0). So S2 does not
  // wait for the width.
  logic [63:0] x_a, x_b, x_old;          // the elements, still in S1
  logic [64:0] op_a, op_b, op_x_q, op_y_q, sum;
  logic [5:0]  shamt_all, shift_n_q;
  logic        cin_q, less;
  assign op_a = c_q.sgn ? 65'(signed'(sext_el(x_a, aw_q))) : {1'b0, c_q.a_all ? x_a : (x_a & ones_v)};
  always_comb begin
    unique case (c_q.b_is)
      B_ALL:   op_b = {1'b0, x_b};
      B_SEW:   op_b = {1'b0, x_b & ones_s};
      default: op_b = {1'b0, x_b & ones_v};
    endcase
    if (c_q.sgn) op_b = 65'(signed'(sext_el(x_b, sew_q)));
  end
  // The VI shift amount is the zero-extended 5-bit immediate. log2(SEW) bits of it count,
  // and one more if the operand is twice as wide.
  assign shamt_all = {(form_q != VFORM_VI) && x_b[5], x_b[4:0]};
  always_ff @(posedge clk_i)
    if (s1_adv) begin
      op_x_q <= c_q.swap ? op_b : op_a;
      op_y_q <= (c_q.swap ? op_a : op_b) ^ {65{c_q.sub}};
      cin_q <= (c_q.carry && s1_m_q && !(c_q.to_mask && vm_q)) ^ c_q.sub;
      shift_n_q <= shamt_all & 6'((7'd8 << (sew_q + 3'(c_q.narrow))) - 7'd1);
    end
  assign sum = op_x_q + op_y_q + {64'd0, cin_q};
  assign less = sum[64];                 // after a subtraction: op_x < op_y

  // Shifts to the right, averages and saturating additions. What falls out of a shift,
  // and whether the result is too big, is looked at beside the shift and the adder.
  logic [63:0] r_shift, r_avg, r_other;
  logic [64:0] shift_v;
  logic [61:0] below;                    // the bits below the highest one that falls out
  logic        guard, rest, odd, shift_up, shift_over, sum_over;
  assign odd = c_q.rnd && (vxrm_q == 2'b11);
  assign shift_v = 65'(signed'(op_x_q) >>> shift_n_q);   // no shift swaps or inverts
  for (genvar i = 0; i < 62; i++) begin : g_below
    assign below[i] = shift_n_q > 6'(i + 1);
  end
  assign guard = 1'({op_x_q[62:0], 1'b0} >> shift_n_q);
  assign rest = |(op_x_q[61:0] & below);
  assign shift_up = c_q.rnd && rnd_up(vxrm_q, shift_v[0], guard, rest);
  always_comb begin
    logic [1:0] over;
    over = too_big_up(shift_v, c_q.sgn, ones_s);
    shift_over = c_q.sat && (shift_up ? over[1] : over[0]);
    r_shift = {shift_v[63:1], shift_v[0] | (odd && (guard || rest))} + {63'd0, shift_up};
    r_avg = {sum[64:2], sum[1] | (odd && sum[0])} +
            {63'd0, rnd_up(vxrm_q, sum[1], sum[0], 1'b0)};
  end
  // The operands have SEW bits and are extended, so one or two bits of the sum say whether it fits:
  // the first one that an element does not have, and with a sign also the one below. An unsigned
  // difference below 0 becomes 0.
  logic [3:0] sum_top, sum_msb;          // for each SEW
  assign sum_top = {sum[64], sum[32], sum[16], sum[8]};
  assign sum_msb = {sum[63], sum[31], sum[15], sum[7]};
  assign sum_over = sum_top[sew_q[1:0] | {2{c_q.sub && !c_q.sgn}}] ^ (c_q.sgn && sum_msb[sew_q[1:0]]);

  always_comb begin
    r_other = a;       // vslideup, vcompress; permutations: S0 has selected a
    unique case (op_q)
      VOP_AND: r_other = a & b;
      VOP_OR: r_other = a | b;
      VOP_XOR: r_other = a ^ b;
      VOP_MV: r_other = b;
      VOP_MVSX: r_other = scalar_q;
      VOP_MERGE: r_other = s2_m_q ? b : a;
      VOP_EXT: r_other = op_x_q[63:0];
      VOP_ID: r_other = 64'(s2_i_q);
      VOP_IOTA: r_other = 64'(cnt_q);
      VOP_GATHER, VOP_GATHEREI16, VOP_SLIDEDOWN: r_other = s2_skip_q ? 64'd0 : a;
      VOP_SLIDE1UP, VOP_SLIDE1DOWN: r_other = s2_skip_q ? scalar_q : a;
      default: ;
    endcase
  end

  // Smallest and largest element: is what there is so far less than this one?
  logic acc_less;
  assign acc_less = signed'({c_q.sgn && acc_q[63], acc_q}) < signed'(op_x_q);

  // ---- Mask-destination bit ----
  logic mbit, sbit;  // sbit: with a sum it is one of its bits, and that comes in last
  logic src_act;     // in range (by construction) and mask-enabled
  assign src_act = vm_q || s2_m_q;
  assign sbit = sum_top[sew_q[1:0] | {2{c_q.bit_is == M_LESS}}] ^ c_q.bit_not;    // the sign, or a carry
  always_comb begin
    unique case (c_q.bit_is)
      M_EQ: mbit = (op_x_q == op_y_q) ^ c_q.bit_not;
      M_LOGIC: begin
        unique case (imm_q[2:0])
          3'd0: mbit = s2_abit_q & ~s2_bbit_q;     // vmandn
          3'd1: mbit = s2_abit_q & s2_bbit_q;      // vmand
          3'd2: mbit = s2_abit_q | s2_bbit_q;      // vmor
          3'd3: mbit = s2_abit_q ^ s2_bbit_q;      // vmxor
          3'd4: mbit = s2_abit_q | ~s2_bbit_q;     // vmorn
          3'd5: mbit = ~(s2_abit_q & s2_bbit_q);   // vmnand
          3'd6: mbit = ~(s2_abit_q | s2_bbit_q);   // vmnor
          default: mbit = ~(s2_abit_q ^ s2_bbit_q);// vmxnor
        endcase
      end
      default: begin
        unique case (imm_q[1:0])
          2'd1: mbit = !seen_q && !(src_act && s2_abit_q); // vmsbf
          2'd2: mbit = src_act && s2_abit_q && !seen_q;    // vmsof
          default: mbit = !seen_q;                         // vmsif
        endcase
        if (op_q == VOP_FCMP) mbit = fp_res.result[0] ^ (imm_q[2:0] == 3'd1);
      end
    endcase
    if (c_q.bit_is inside {M_LESS, M_CARRY}) mbit = sbit;
  end

  // ---- Multiplier operand selection (prep step) ----
  logic [63:0] mul_x, mul_y;
  logic        mul_sx, mul_sy;
  always_comb begin
    mul_x = a;
    mul_y = b;
    mul_sx = 1'b0;
    mul_sy = 1'b0;
    unique case (op_q)
      VOP_MADD, VOP_NMSUB: begin mul_x = b; mul_y = old_el; end
      VOP_MULH, VOP_SMUL, VOP_WMUL, VOP_WMACC: begin
        mul_sx = 1'b1; mul_sy = 1'b1;
      end
      VOP_MULHSU, VOP_WMULSU, VOP_WMACCUS: mul_sx = 1'b1;
      VOP_WMACCSU: mul_sy = 1'b1;
      default: ;
    endcase
  end
  // The operands go to the shared multiplier extended to 64 bits, so
  // up to SEW=32 the product is exact however the top half is signed.
  // Its signed/unsigned code has the signed operand first.
  logic [63:0] mxv, myv;
  logic        mul_swap;
  assign mxv = mul_sx ? sext_el(mul_x & ones_s, sew_q) : (mul_x & ones_s);
  assign myv = mul_sy ? sext_el(mul_y & ones_s, sew_q) : (mul_y & ones_s);
  assign mul_swap = mul_sy && !mul_sx;
  assign mul_a_o = mul_swap ? myv : mxv;
  assign mul_b_o = mul_swap ? mxv : myv;
  assign mul_sgn_o = (mul_sx && mul_sy) ? 2'b01 : (mul_sx || mul_sy) ? 2'b10 : 2'b11;
  assign mul_req_o = s2_v_q && (s2_kind_q == K_ELEM) && src_act && is_mul;
  // Stages: operands, partial products, product (mprod_q). The last
  // one is post-processed with the element's addend and written.
  logic [2:0]  mv_q;
  logic        mul_out;
  logic [63:0] mul_add;       // vd (macc, nmsac) or vs2 (madd, nmsub)
  assign mul_out = mv_q[2];
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)     mv_q <= 3'b000;
    else if (kill_i) mv_q <= 3'b000;
    else             mv_q <= {mv_q[1:0], mul_req_o};
  end
  always_ff @(posedge clk_i) mprod_q <= mul_prod_i;
  // Post-processing of the signed 128-bit product.
  logic [63:0] r_mul;
  logic        sat_mul;
  always_comb begin
    logic signed [127:0] p;
    logic signed [127:0] p_rnd;
    logic guard_m, rest_m;
    p = signed'(mprod_q);
    // Rounded to SEW-1 bits less (vsmul).
    unique case (sew_q)
      3'd0: begin p_rnd = p >>> 7; {guard_m, rest_m} = {p[6], |p[5:0]}; end
      3'd1: begin p_rnd = p >>> 15; {guard_m, rest_m} = {p[14], |p[13:0]}; end
      3'd2: begin p_rnd = p >>> 31; {guard_m, rest_m} = {p[30], |p[29:0]}; end
      default: begin p_rnd = p >>> 63; {guard_m, rest_m} = {p[62], |p[61:0]}; end
    endcase
    if (vxrm_q == 2'b11) p_rnd[0] = p_rnd[0] | guard_m | rest_m;
    p_rnd = p_rnd + {127'd0, rnd_up(vxrm_q, p_rnd[0], guard_m, rest_m)};
    // Only the smallest value times itself does not fit into vsmul's result.
    unique case (sew_q)
      3'd0: sat_mul = p[15:14] == 2'b01;
      3'd1: sat_mul = p[31:30] == 2'b01;
      3'd2: sat_mul = p[63:62] == 2'b01;
      default: sat_mul = p[127:126] == 2'b01;
    endcase
    unique case (op_q)
      VOP_MULH, VOP_MULHU, VOP_MULHSU: r_mul = 64'(p >>> (7'd8 << sew_q));
      VOP_MACC, VOP_WMACC, VOP_WMACCU, VOP_WMACCSU, VOP_WMACCUS:
        r_mul = mul_add + p[63:0];
      VOP_NMSAC: r_mul = mul_add - p[63:0];
      VOP_MADD: r_mul = p[63:0] + mul_add;
      VOP_NMSUB: r_mul = mul_add - p[63:0];
      VOP_SMUL: r_mul = p_rnd[63:0];
      default: r_mul = p[63:0];  // vmul, vwmul*
    endcase
  end

  // ---- Divider ----
  logic [6:0]  div_n;        // SEW bits = iterations
  logic [63:0] dvd_v, dvs_v;
  assign div_n = 7'd8 << sew_q;
  assign dvd_v = op_x_q[63:0];
  assign dvs_v = op_y_q[63:0];
  logic        dvd_n, dvs_n;  // operand signs (signed forms only)
  assign dvd_n = op_x_q[64];
  assign dvs_n = op_y_q[64];
  logic [64:0] div_t;
  logic        div_ge;
  assign div_t = {drem_q[63:0], dquo_q[63]};
  assign div_ge = div_t >= {1'b0, my_q};
  logic [63:0] r_div;
  always_comb begin
    if (mzero_q) begin
      r_div = ((op_q == VOP_DIV) || (op_q == VOP_DIVU)) ? ones_v : a;
    end else if ((op_q == VOP_DIV) || (op_q == VOP_DIVU)) begin
      r_div = mneg_q ? (64'd0 - dquo_q) : dquo_q;
    end else begin
      r_div = rneg_q ? (64'd0 - drem_q[63:0]) : drem_q[63:0];
    end
  end

  // ---- FP element sub-steps (shared multi-cycle FPU) ----
  // Each FP sub-step is one operation on the core's scalar FPU
  // (fpu_* ports), or for vfrec7/vfrsqrt7 a two-cycle estimate
  // here (unpack, then table and pack). Vector elements are raw
  // SEW-bit values; SEW=32 operands are presented NaN-boxed
  // (the scalar convention).
  logic [1:0]  fp_end_q;     // the last sub-step of an element
  logic [63:0] fp_a, fp_b, fp_c;
  fp_eval_result_t fp_res;   // registered sub-step result (fr)
  // The at most three steps are decoded in the first cycle of the instruction. An
  // element comes here two cycles later at the earliest.
  fp_step_t [2:0] steps_q;
  /* verilator lint_off UNUSEDSIGNAL */
  fp_step_t       fp, fp_q;              // what it says of the operands is only for the check
  /* verilator lint_on UNUSEDSIGNAL */
  always_ff @(posedge clk_i)
    for (int i = 0; i < 3; i++)
      steps_q[i] <= fp_step_of(op_q, form_q, imm_q[7:0], sew_q, aw_q, dw_q, frm_q, 2'(i));
  assign fp = fp_q;
  // Sub-step sequencing. An active FP element (fp_need) waits
  // (fp_wait) until its sub-step result is in a register: fr
  // (fr_v_q); that result is consumed the next cycle, either by
  // an intermediate step (fa_q/fb_q, step + 1) or by the element
  // completion (s2_done). Operands come from S2 registers only and
  // stay stable while the FPU works (it samples them at issue).
  logic            fp_need, fp_wait;
  logic            fr_v_q, est_v_q;
  fp_eval_result_t fr;
  logic            fr_est_q;  // it is an estimate, not a result of the FPU
  logic [63:0]     est_q;
  logic [4:0]      fr_flags_q;
  assign fr = '{result: fr_est_q ? est_q : fpu_result_i, flags: fr_flags_q};
  unpacked_t       eu_q;      // estimate operand, unpacked
  assign fp_need = s2_v_q && s2_long_q && is_fp;
  // A streamed element leaves S2 in one cycle. Its write address waits
  // in sf_* (at most six are in flight) and its result is written when
  // it comes out of the FPU. Integer multiplies do the same through the
  // multiplier, with their addend in sa_q. An element's sources never depend on an
  // earlier element's result: RVV only allows overlaps in which a result
  // lands on sources of its own or earlier elements.
  logic [2:0]  sf_wp_q, sf_rp_q;
  logic [10:0] sf_q [8];
  logic [63:0] sa_q [8];
  logic        sf_push, sf_pop;
  assign sf_push = fpu_strm_o || mul_req_o;
  assign sf_pop = fpu_sdone_i || mul_out;
  assign mul_add = sa_q[sf_rp_q];
  assign fpu_strm_o = s2_v_q && (s2_kind_q == K_ELEM) && src_act && is_strm;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sf_wp_q <= 3'd0;
      sf_rp_q <= 3'd0;
    end else if (kill_i) begin
      sf_wp_q <= 3'd0;
      sf_rp_q <= 3'd0;
    end else begin
      if (sf_push) sf_wp_q <= sf_wp_q + 3'd1;
      if (sf_pop) sf_rp_q <= sf_rp_q + 3'd1;
    end
  end
  always_ff @(posedge clk_i) begin
    if (sf_push) sf_q[sf_wp_q] <= {s2_crow_q, el_off(s2_i_q, dw_q)};
    if (mul_req_o) sa_q[sf_wp_q] <= ((op_q == VOP_MADD) || (op_q == VOP_NMSUB)) ? a : old_el;
  end
  assign fp_wait = fp_need && !fr_v_q;
  // The step of s2_step_q, chosen one cycle ahead: the first one for whatever comes
  // into S2, the next one when s2_step_q goes on.
  always_ff @(posedge clk_i)
    if (s2_free) fp_q <= steps_q[0];
    else if (!fp_wait) fp_q <= steps_q[s2_step_q[0] ? 2 : 1];
  // So are its operands, because the FPU has enough to do with them. Those of the first
  // step come from S1, with the sum that the element in front leaves in acc_q in this
  // cycle. The next steps begin when the result of the last one goes into fa_q or fb_q.
  fp_opnd_t    fp_opnd_q;
  logic [63:0] fp_acc;
  fp_eval_result_t est;
  assign est = fp_est_fin(fp.rsqrt, fp.dbl, fp.rm, eu_q);
  always_comb begin
    fp_acc = acc_q;
    if (s2_v_q && (s2_kind_q == K_SEED)) fp_acc = (sew_q == 3'd2) ? {32'hffff_ffff, a[31:0]} : a;
    else if (s2_v_q && src_act) fp_acc = fr.result;
  end
  always_ff @(posedge clk_i)
    if (s1_adv) fp_opnd_q <= fp_opnd_of(steps_q[0], x_a, x_b, x_old, fa_q, fb_q, fp_acc);
    else if (fr_v_q && !s2_end_q)
      fp_opnd_q <= fp_opnd_of(steps_q[s2_step_q[0] ? 2 : 1], a, b, old_el,
                              (fp.a == A_VS2) ? fr.result : fa_q,
                              (fp.a == A_VS2) ? fb_q : fr.result, acc_q);
  assign {fp_a, fp_b, fp_c} = fp_opnd_q;
  // vfncvt.(rtz.)x(u).f.w at SEW=16 (the only FCVT with a 16-bit
  // destination that reaches the unit): the FPU converts the f32
  // element to a 32-bit integer; outside the int16/uint16 range
  // the element saturates and raises NV alone, as an f32 -> 16-bit
  // integer conversion does (any NX of the 32-bit step dropped).
  always_comb begin
    logic [16:0] ih;  // bits 31:15 of the 32-bit integer
    logic        cvt16, pos_ovf, neg_ovf;
    ih = fr.result[31:15];
    cvt16 = (op_q == VOP_FCVT) && (dw_q == 3'd1) &&
            ((imm_q[2:1] == 2'b00) || (imm_q[2:1] == 2'b11));
    // imm[0]: 1 = signed (x.f), 0 = unsigned (xu.f)
    pos_ovf = imm_q[0] ? (!ih[16] && (ih[15:0] != 16'h0000))
                       : (ih[16:1] != 16'h0000);
    neg_ovf = imm_q[0] && ih[16] && (ih[15:0] != 16'hffff);
    fp_res = fr;
    if (cvt16 && (pos_ovf || neg_ovf)) begin
      fp_res.result = neg_ovf ? 64'h0000_0000_0000_8000 :
                      imm_q[0] ? 64'h0000_0000_0000_7fff
                               : 64'h0000_0000_0000_ffff;
      fp_res.flags = 5'b10000;
    end
  end
  assign fpu_req_o = fp_wait && !fp.est;
  assign fpu_op_o = fp.op;
  assign fpu_fmt_d_o = fp.dbl;
  assign fpu_rm_o = fp.rm;
  assign fpu_a_o = fp_a;
  assign fpu_b_o = fp_b;
  assign fpu_c_o = fp_c;
  assign fpu_aux_o = fp.aux;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      fr_v_q <= 1'b0;
      est_v_q <= 1'b0;
    end else if (kill_i) begin
      fr_v_q <= 1'b0;
      est_v_q <= 1'b0;
    end else begin
      // A registered result is always consumed the next cycle.
      fr_v_q <= (fpu_req_o && fpu_done_i) || est_v_q;
      est_v_q <= fp_wait && fp.est && !est_v_q;
    end
  end
  always_ff @(posedge clk_i) begin
    fr_est_q <= est_v_q;
    fr_flags_q <= est_v_q ? est.flags : fpu_flags_i;
    est_q <= est.result;
    if (fp_wait && fp.est && !est_v_q) eu_q <= unpack(fp_a, fp.dbl);
  end
`ifndef SYNTHESIS
  // Simulation cross-check: every FP sub-step result equals the
  // combinational reference (fp_eval / fp_estimate) on the
  // operands it was issued with. Armed by the first reset edge:
  // before reset the state is arbitrary (e.g. under
  // +verilator+rand+reset+2) and must not be checked.
  logic chk_armed;
  initial chk_armed = 1'b0;
  always @(posedge clk_i or negedge rst_ni) if (!rst_ni) chk_armed <= 1'b1;
  always_ff @(posedge clk_i)
    if (chk_armed && start_i && !run_q && (any_i != (beg_i < end_i)))
      $error("slop_vec: op %0d has elements %0d to %0d, and any_i is %0d", op_i, beg_i, end_i, any_i);
  always_ff @(posedge clk_i)
    if (chk_armed && start_i && !run_q && (sew_i[2] || dw_i[2] || aw_i[2]))
      $error("slop_vec: op %0d has elements of width %0d, %0d and %0d", op_i, sew_i, dw_i, aw_i);
  // What was decoded belongs to the instruction that runs.
  always_ff @(posedge clk_i)
    if (chk_armed && run_q && ((c_q != ctl_of(op_q, k_q, imm_q[2:0])) || (k_q != vec_class(op_q, form_q, imm_q[4:0]))))
      $error("slop_vec: decoded for another instruction than op %0d", op_q);
  for (genvar i = 0; i < 3; i++) begin : g_chk_step
    always_ff @(posedge clk_i)
      if (chk_armed && s2_v_q && is_fp && (steps_q[i] != fp_step_of(op_q, form_q, imm_q[7:0], sew_q, aw_q, dw_q, frm_q, 2'(i))))
        $error("slop_vec: step %0d is one of another instruction than op %0d", i, op_q);
  end
  always_ff @(posedge clk_i)
    if (chk_armed && s2_v_q && is_fp && (fp_q != steps_q[s2_step_q[1:0]]))
      $error("slop_vec: not step %0d of op %0d", s2_step_q, op_q);
  always_ff @(posedge clk_i)
    if (chk_armed && s2_v_q && (s2_kind_q == K_ELEM) && src_act && is_fp &&
        (fp_opnd_q != fp_opnd_of(fp_q, a, b, old_el, fa_q, fb_q, acc_q)))
      $error("slop_vec: step %0d of op %0d has operands %h %h %h", s2_step_q, op_q, fp_a, fp_b, fp_c);
  logic        chk_came_q;
  logic [63:0] chk_fpu_q;
  initial chk_came_q = 1'b0;
  always @(posedge clk_i) begin
    fp_eval_result_t chk;
    if (chk_armed && !kill_i && fpu_req_o && fpu_done_i) begin
      chk = fp_eval(fp.op, fp.dbl, fp.rm, fp_a, fp_b, fp_c, fp.aux);
      if (chk.flags != fpu_flags_i)
        $error("slop_vec: FPU op %0d d=%0d rm=%0d a=%h b=%h c=%h aux=%0d: flags %h, fp_eval %h",
               fp.op, fp.dbl, fp.rm, fp_a, fp_b, fp_c, fp.aux, fpu_flags_i, chk.flags);
      chk_fpu_q <= chk.result;
    end
    chk_came_q <= chk_armed && !kill_i && fpu_req_o && fpu_done_i;
    if (chk_came_q && !kill_i && (chk_fpu_q != fr.result))
      $error("slop_vec: the FPU gives %h, fp_eval %h", fr.result, chk_fpu_q);
    if (chk_armed && !kill_i && est_v_q) begin
      chk = fp_estimate(fp.rsqrt, fp.dbl, fp.rm, fp_a);
      if (chk != est)
        $error("slop_vec: estimate rsqrt=%0d d=%0d a=%h mismatch",
               fp.rsqrt, fp.dbl, fp_a);
    end
  end
`endif

`ifndef SYNTHESIS
  // The operands and the reduction as they are defined, from the elements in S2.
  logic [63:0] chk_as, chk_bs, chk_acc_q;
  logic [64:0] chk_a, chk_b;
  logic [5:0]  chk_n;
  logic        chk_sgn;
  assign chk_as = sext_el(a, aw_q);
  assign chk_bs = sext_el(b, sew_q);
  assign chk_sgn = (op_q == VOP_RED) ? (imm_q[2:0] inside {3'd5, 3'd7}) :
                   (op_q inside {VOP_EXT, VOP_WRED}) ? imm_q[0] : ((op_q inside {VOP_DIV, VOP_REM}) || c_q.sgn);
  assign chk_a = chk_sgn ? {chk_as[63], chk_as} : {1'b0, c_q.a_all ? a : (a & ones_v)};
  assign chk_b = chk_sgn ? {chk_bs[63], chk_bs} :
                 {1'b0, (c_q.b_is == B_ALL) ? b : (c_q.b_is == B_SEW) ? (b & ones_s) : (b & ones_v)};
  assign chk_n = ((form_q == VFORM_VI) ? {1'b0, b[4:0]} : b[5:0]) &
                 6'((7'd1 << (3 + int'(sew_q) + int'(c_q.narrow))) - 7'd1);
  always_ff @(posedge clk_i) begin
    if (chk_armed && s2_v_q && (s2_kind_q == K_ELEM) &&
        ((op_x_q != (c_q.swap ? chk_b : chk_a)) || (shift_n_q != chk_n) ||
         (op_y_q != ((c_q.swap ? chk_a : chk_b) ^ {65{c_q.sub}})) ||
         (cin_q != ((c_q.carry && s2_m_q && !(c_q.to_mask && vm_q)) ^ c_q.sub))))
      $error("slop_vec: operands %h %h %0d, shift by %0d of op %0d, elements %h %h", op_x_q, op_y_q,
             cin_q, shift_n_q, op_q, a, b);
    // The bits of the sum that say something, and the divisor.
    if (chk_armed && s2_v_q && (s2_kind_q == K_ELEM) &&
        (((c_q.res == R_CLIP) && (sum_over != ((c_q.sub && !c_q.sgn) ? sum[64] : too_big(sum, c_q.sgn, ones_s)))) ||
         ((c_q.bit_is == M_LESS) && (mbit != (less ^ c_q.bit_not))) ||
         ((c_q.bit_is == M_CARRY) && (mbit != sum[7'd8 << sew_q])) ||
         (is_div && (s2_step_q != 7'd0) && (mzero_q != (dvs_v == 64'd0)))))
      $error("slop_vec: element %0d of op %0d: sum %h, too big %0d, bit %0d, division by 0 %0d", s2_i_q, op_q, sum,
             sum_over, mbit, mzero_q);
    if (run_q && s2_v_q && (op_q == VOP_RED)) begin
      if (s2_kind_q == K_SEED) chk_acc_q <= a;
      else if ((s2_kind_q == K_ELEM) && src_act)
        unique case (imm_q[2:0])
          3'd0: chk_acc_q <= (chk_acc_q + a) & ones_v;
          3'd1: chk_acc_q <= chk_acc_q & a;
          3'd2: chk_acc_q <= chk_acc_q | a;
          3'd3: chk_acc_q <= chk_acc_q ^ a;
          3'd4: if (a < chk_acc_q) chk_acc_q <= a;
          3'd5: if (signed'(chk_as) < signed'(sext_el(chk_acc_q, sew_q))) chk_acc_q <= a;
          3'd6: if (a > chk_acc_q) chk_acc_q <= a;
          default: if (signed'(chk_as) > signed'(sext_el(chk_acc_q, sew_q))) chk_acc_q <= a;
        endcase
      else if (chk_armed && (s2_kind_q == K_FIN) && ((acc_q & ones_v) != (chk_acc_q & ones_v)))
        $error("slop_vec: reduction %0d gives %h, not %h", imm_q[2:0], acc_q, chk_acc_q);
    end
  end
`endif

  // ---- S2 control / write-back ----
  logic active;       // element-wise op: element written
  logic [9:0] wi;     // destination element index
  logic [63:0] mword; // mask word incl. this element's bit
  logic        bit_wr;// this element updates its mask bit
  // An active element stays in S2 until its last FP step is done, or its division has all
  // its bits. All others need one cycle; streamed ones are written later. Whether the next
  // element may be read hangs on this, so the last step is known when it begins.
  assign s2_done = s2_v_q && (!s2_long_q || (s2_end_q && (is_div || fr_v_q)));
`ifndef SYNTHESIS
  always @(posedge clk_i)
    if (chk_armed && s2_v_q &&
        ((s2_long_q != ((s2_kind_q == K_ELEM) && src_act && ((is_fp && !is_strm) || is_div))) ||
         (s2_long_q && (s2_end_q != (s2_step_q == (is_div ? div_n + 7'd1 : {5'd0, fp_end_q}))))))
      $error("slop_vec: op %0d step %0d is long %0d, last %0d", op_q, s2_step_q, s2_long_q, s2_end_q);
`endif
  always_comb begin
    s2_we = 1'b0;
    s2_wfull = 1'b0;
    s2_wfbe = 8'hff;
    s2_ww = dw_q;
    s2_woff = 3'd0;
    active = 1'b0;
    wi = s2_i_q;
    bit_wr = 1'b0;
    mword = (s2_first_q || (s2_i_q[5:0] == 6'd0)) ? s2_cw_q : acc_q;
    if (s2_v_q) begin
      unique case (s2_kind_q)
        K_SEED: ;
        K_FIN: begin
          if (vl10_q != 10'd0) begin
            s2_we = 1'b1;
            s2_ww = (op_q == VOP_FWRED) ? 3'd3 : dw_q;
          end
        end
        default: begin  // K_ELEM
          if (is_mvr) begin
            s2_we = 1'b1;
            s2_wfull = 1'b1;
            s2_wfbe = s2_first_q ? mvr_be0_q : 8'hff;
          end else if (is_scalar_op || is_red) begin
            // Scalar results and reduction folds write nothing per element.
          end else if (is_mask_dest) begin
            if ((op_q == VOP_MADC) || (op_q == VOP_MSBC) || (op_q == VOP_MLOG)) begin
              bit_wr = 1'b1;  // no element masking
            end else begin
              bit_wr = src_act;  // compares and vmsbf family
            end
            if (bit_wr) mword[s2_i_q[5:0]] = mbit;
            if (s2_done && (s2_last_q || (s2_i_q[5:0] == 6'd63))) begin
              s2_we = 1'b1;
              s2_wfull = 1'b1;
            end
          end else begin
            // Element-wise classes.
            active = (unmasked_op || vm_q || s2_m_q) &&
                     !((op_q == VOP_SLIDEUP) && s2_skip_q);
            if (op_q == VOP_COMPRESS) begin
              active = s2_bbit_q && cnt_ok_q;
              wi = cnt_q;
            end
            if (active && s2_done && !is_strm && !is_mul) begin
              s2_we = 1'b1;
              s2_woff = el_off(wi, dw_q);
            end
          end
        end
      endcase
    end
    // A streamed result (nothing else in the instruction writes).
    if (sf_pop) begin
      s2_we = 1'b1;
      s2_woff = sf_q[sf_rp_q][2:0];
    end
  end
  // The word an element goes to is the one that S0 read the old vd from, and its address
  // came along. Only whole registers and vcompress count in another way. It does not
  // matter here whether anything is written.
  logic [7:0] count_addr;
  assign count_addr = {vd_q, 3'b000} + (is_mvr ? s2_i_q[7:0] : el_row(cnt_q, dw_q));
  assign s2_waddr = sf_pop ? sf_q[sf_rp_q][10:3]
                  : (s2_kind_q == K_FIN) ? {vd_q, 3'b000}
                  : (is_mvr || (op_q == VOP_COMPRESS)) ? count_addr : s2_crow_q;
`ifndef SYNTHESIS
  logic [7:0] chk_waddr;
  assign chk_waddr = sf_pop ? sf_q[sf_rp_q][10:3]
                   : (s2_kind_q == K_FIN) ? {vd_q, 3'b000}
                   : is_mvr ? {vd_q, 3'b000} + 8'(s2_i_q)
                   : is_mask_dest ? bit_addr(vd_q, s2_i_q) : el_addr(vd_q, wi, dw_q);
  always @(posedge clk_i)
    if (chk_armed && !kill_i && ((s2_we && (s2_waddr != chk_waddr)) ||
                                 (sf_push && (s2_crow_q != el_addr(vd_q, s2_i_q, dw_q)))))
      $error("slop_vec: element %0d of op %0d goes to word %0d or %0d, not to %0d", s2_i_q, op_q,
             s2_waddr, s2_crow_q, chk_waddr);
`endif
  // Where the result comes from is the same for all elements of an instruction. One that
  // does not fit is replaced in S3.
  logic s2_clip, s2_neg;
  always_comb begin
    s2_clip = 1'b0;
    s2_neg = 1'b0;
    s2_wdata = r_other;
    unique case (c_q.res)
      R_SUM:   s2_wdata = sum[63:0];
      R_CLIP: begin
        s2_wdata = sum[63:0];
        {s2_clip, s2_neg} = {sum_over, sum[64]};
      end
      R_SHIFT: {s2_clip, s2_neg} = {shift_over, op_x_q[64]};
      R_AVG:   s2_wdata = r_avg;
      R_LEFT:  s2_wdata = a << shift_n_q;
      R_LESS:  s2_wdata = less ? a : b;  // min, max
      R_ACC:   s2_wdata = acc_q;
      R_MASK:  s2_wdata = mword;
      R_DIV:   s2_wdata = r_div;
      R_MUL:   s2_clip = c_q.sat && sat_mul;
      R_FP:    s2_wdata = fp_res.result;
      default: ;
    endcase
    // The two that take the longest come in last.
    if (c_q.res == R_SHIFT) s2_wdata = r_shift;
    if (c_q.res == R_MUL) s2_wdata = r_mul;
  end
  // The largest and the smallest value have a sign, and below it only the opposite; without
  // a sign they are all ones or 0. What is above SEW does not matter: S3 cuts it off. So S3
  // only has to choose, and does not wait for SEW.
  logic [4:0] s2_lim;
  for (genvar s = 0; s < 4; s++) begin : g_lim
    assign s2_lim[s] = c_q.sgn ? (s2_neg == (sew_q[1:0] == 2'(s))) : !c_q.sub;
  end
  assign s2_lim[4] = c_q.sgn ? !s2_neg : !c_q.sub;

  // ------------------------------------------------------------
  // S0 slot generation and VRF read addressing
  // ------------------------------------------------------------
  logic [1:0]  s0_kind;
  logic        s0_scal, s0_skip, s0_last;
  always_comb begin
    s0_kind = (s0_ph_q == PH_SEED) ? K_SEED :
              (s0_ph_q == PH_FIN) ? K_FIN : K_ELEM;
    s0_last = (i0_q == (end_q - 10'd1));
    s0_scal = 1'b0;
    s0_skip = 1'b0;
    unique case (op_q)
      VOP_SLIDEUP: begin
        // Elements below the offset keep the old vd.
        s0_skip = !off_ok_q || (i0_q < off10_q);
      end
      VOP_SLIDEDOWN: begin
        s0_skip = !off_ok_q || (i0_q >= lim_q);  // reads zero
      end
      VOP_SLIDE1UP: s0_scal = (i0_q == 10'd0);
      VOP_SLIDE1DOWN: s0_scal = ((i0_q + 10'd1) >= vl10_q);
      VOP_GATHER: s0_skip = !off_ok_q;    // .vx/.vi; .vv resolves in S1
      default: ;
    endcase
    s0_skip = s0_skip || s0_scal;
  end

  // S1 gather resolution (second S1 cycle issues the vs2 read).
  logic [63:0] g_idx;
  logic        g_ok;
  assign g_idx = (rdata_b_i >> {s1_boff_q, 3'b000}) & ones_w(bw_q);
  assign g_ok = g_idx < {54'd0, vlmax10_q};
  assign s1_gwant = s1_v_q && is_gvv && (s1_kind_q == K_ELEM) && (s1_ph_q == 2'd0);
  assign s1_gissue = s1_gwant && !coll_g;

  // Candidate reads (what S1 gather / S0 would read this cycle); they
  // are driven to the VRF only when issued, i.e. without a collision.
  // Each of the two is compared with the write by itself: whether S0 wants to
  // read at all is known late.
  // An address is the first word of a group and a row. The rows are compared: the group
  // is taken off the address of the write, which is in a register. So nothing waits for
  // the addresses to be ready, and the VRF does not compare them again.
  logic       s0_re_a, s0_re_b, s0_re_c, w_part;
  logic [7:0] s0_row_a, s0_row_b, s0_row_c, g_row;
  logic       hit_a, hit_b, hit_c, hit_g;
  function automatic logic same_row(input logic [7:0] row, input logic [4:0] r, input logic [7:0] addr);
    same_row = row == {addr[7:3] - r, addr[2:0]};
  endfunction
  assign g_row = el_row(g_idx[9:0], sew_q);
  always_comb begin
    s0_re_a = (s0_kind == K_ELEM) && !is_gvv;
    s0_re_b = (s0_kind == K_ELEM) || (s0_kind == K_SEED);
    s0_re_c = s0_kind == K_ELEM;
    s0_row_a = is_mvr ? i0_q[7:0] : is_mask_src ? bit_row(i0_q) : el_row(ai_q, aw_q);
    s0_row_b = (s0_kind == K_SEED) ? 8'd0
             : is_mask_b ? bit_row(i0_q) : el_row(i0_q, bw_q);
    s0_row_c = is_mask_dest ? bit_row(i0_q) : el_row(i0_q, dw_q);
  end
  assign hit_g = same_row(g_row, vs2_q, w_addr_q);
  assign hit_a = same_row(s0_row_a, vs2_q, w_addr_q);
  assign hit_b = same_row(s0_row_b, vs1_q, w_addr_q);
  assign hit_c = same_row(s0_row_c, vd_q, w_addr_q);
  assign w_part = w_v_q && (wbe_o != 8'hff);
  assign coll_g = w_part && hit_g;
  assign coll_s0 = w_part && ((s0_re_a && hit_a) || (s0_re_b && hit_b) || (s0_re_c && hit_c));
  assign re_a_o = s1_gissue || (s0_issue && s0_re_a);
  assign re_b_o = s0_issue && s0_re_b;
  assign re_c_o = s0_issue && s0_re_c;
  assign raddr_a_o = {vs2_q, 3'b000} + (s1_gwant ? g_row : s0_row_a);
  assign raddr_b_o = {vs1_q, 3'b000} + s0_row_b;
  assign raddr_c_o = {vd_q, 3'b000} + s0_row_c;
  assign same_o = {hit_c, hit_b, s1_gwant ? hit_g : hit_a};
`ifndef SYNTHESIS
  // The index of a gather, from the number of its element.
  always @(posedge clk_i)
    if (chk_armed && s1_gwant &&
        (g_idx != ext_el(rdata_b_i, s1_i_q, (op_q == VOP_GATHEREI16) ? 3'd1 : sew_q)))
      $error("slop_vec: element %0d of op %0d has the index %0d", s1_i_q, op_q, g_idx);
  // The element of vs2, from that of vd.
  logic [9:0] chk_step_q;
  always @(posedge clk_i) begin
    if (start_i && !run_q)
      chk_step_q <= (op_i == VOP_SLIDEUP) ? 10'd0 - off64_i[9:0]
                  : (op_i inside {VOP_SLIDEDOWN, VOP_GATHER}) ? off64_i[9:0]
                  : (op_i == VOP_SLIDE1UP) ? -10'd1 : (op_i == VOP_SLIDE1DOWN) ? 10'd1 : 10'd0;
    if (chk_armed && run_q && (s0_ph_q == PH_ELEM) && !is_mvr && (ai_q != (fixed_q ? 10'd0 : i0_q) + chk_step_q))
      $error("slop_vec: reads source element %0d for element %0d of op %0d", ai_q, i0_q, op_q);
  end
  // same_o is what a comparison of the addresses gives.
  always @(posedge clk_i)
    if (chk_armed && run_q && w_v_q) begin
      if ((re_a_o && (same_o[0] != (raddr_a_o == w_addr_q))) ||
          (re_b_o && (same_o[1] != (raddr_b_o == w_addr_q))) ||
          (re_c_o && (same_o[2] != (raddr_c_o == w_addr_q))))
        $error("slop_vec: same_o is %b, reads %0d %0d %0d, writes %0d (op %0d)",
               same_o, raddr_c_o, raddr_b_o, raddr_a_o, w_addr_q, op_q);
    end
`endif

  // S1 operand extraction.
  logic [63:0] x_seed;
  logic [2:0]  seed_w;
  assign seed_w = (op_q == VOP_FWRED) ? 3'd3 :
                  ((op_q == VOP_RED) || (op_q == VOP_FRED)) ? sew_q : dw_q;
  assign x_a = is_mvr ? rdata_a_i : ext_el(rdata_a_i, s1_ai_q, aw_q);
  assign x_b = (form_q == VFORM_VV) ? ext_el(rdata_b_i, s1_i_q, sew_q) :
               (form_q == VFORM_VX) ? scalar_q : imm_q;
  assign x_old = ext_el(rdata_c_i, s1_i_q, dw_q);
  assign x_seed = ext_el(rdata_b_i, 10'd0, seed_w);

  // ------------------------------------------------------------
  // Sequential state
  // ------------------------------------------------------------
  assign busy_o = run_q;
  assign done_o = run_q && (s0_ph_q == PH_END) && !r_v_q && !s1_v_q && !s2_v_q &&
                  !w_v_q && (sf_wp_q == sf_rp_q);
  assign we_o = w_v_q;
  assign waddr_o = w_addr_q;
  logic [7:0]  w_pbe;    // element byte enables
  logic [63:0] w_el, w_lim, w_pdata, w_pmask, w_base;
  logic        w_comb_hit, w_cw_hit;
  assign w_pbe = be_w(w_w_q) << w_off_q;
  assign w_lim = {w_lim_q[3], {31{w_lim_q[4]}}, w_lim_q[2], {15{w_lim_q[4]}}, w_lim_q[1], {7{w_lim_q[4]}},
                  w_lim_q[0], {7{w_lim_q[4]}}};
  assign w_el = is_strm ? fr.result
              : w_clip_q ? w_lim : w_d_q;
  assign w_pdata = (w_el & ones_w(w_w_q)) << {w_off_q, 3'b000};
`ifndef SYNTHESIS
  logic chk_neg_q;
  always_ff @(posedge clk_i) begin
    if (s2_we) chk_neg_q <= s2_neg;
    if (chk_armed && w_v_q && w_clip_q &&
        (((w_lim ^ ((c_q.sub && !c_q.sgn) ? 64'd0 : clip(chk_neg_q, c_q.sgn, ones_s))) & ones_w(w_w_q)) != 64'd0))
      $error("slop_vec: op %0d saturates to %h", op_q, w_lim);
  end
`endif
  for (genvar wb = 0; wb < 8; wb++) begin : g_wmask
    assign w_pmask[wb*8 +: 8] = {8{w_pbe[wb]}};
  end
  // The whole current word is known if the previous S3 write was a
  // full-word write of this row, or if the element's own old-vd read
  // was of this row and no write touched the row since.
  assign w_comb_hit = comb_v_q && (comb_addr_q == w_addr_q);
  assign w_cw_hit = w_cok_q && (w_crow_q == w_addr_q);
  assign w_base = w_comb_hit ? comb_q : w_cw_q;
  always_comb begin
    if (w_full_q) begin
      wbe_o = w_fbe_q;
      wdata_o = w_d_q;
    end else if (w_comb_hit || w_cw_hit) begin
      wbe_o = 8'hff;
      wdata_o = (w_base & ~w_pmask) | w_pdata;
    end else begin
      wbe_o = w_pbe;
      wdata_o = w_pdata;
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      w_v_q <= 1'b0;
      comb_v_q <= 1'b0;
    end else begin
      w_v_q <= s2_we && !kill_i;
      // Only vector-unit writes reach the VRF while it runs; anything
      // else (vector loads) happens between instructions.
      if (start_i && !run_q) comb_v_q <= 1'b0;
      else if (w_v_q) comb_v_q <= (wbe_o == 8'hff);
    end
  end
  always_ff @(posedge clk_i) begin
    if (w_v_q) begin
      comb_addr_q <= w_addr_q;
      comb_q <= wdata_o;
    end
  end
  // Old-vd word currency: cleared by any write to its row while the
  // element sits in R, S1 or S2 (a write in the read's own cycle is
  // either full-word, which the VRF forwards, or stalls the read).
  logic r_crow_hit, s1_crow_hit, s2_crow_hit;
  assign r_crow_hit = w_v_q && (w_addr_q == r_crow_q);
  assign s1_crow_hit = w_v_q && (w_addr_q == s1_crow_q);
  assign s2_crow_hit = w_v_q && (w_addr_q == s2_crow_q);
  always_ff @(posedge clk_i) begin
    if (s0_issue) begin
      r_crow_q <= raddr_c_o;
      r_cok_q <= s0_re_c;
    end else if (r_crow_hit) begin
      r_cok_q <= 1'b0;
    end
    if (s1_load) begin
      s1_crow_q <= VRF_OREG ? r_crow_q : raddr_c_o;
      s1_cok_q <= VRF_OREG ? (r_cok_q && !r_crow_hit) : s0_re_c;
    end else if (s1_crow_hit) begin
      s1_cok_q <= 1'b0;
    end
    if (s1_adv) begin
      s2_crow_q <= s1_crow_q;
      s2_cok_q <= s1_cok_q && !s1_crow_hit;
    end else if (s2_crow_hit) begin
      s2_cok_q <= 1'b0;
    end
    if (s2_we) begin
      w_crow_q <= s2_crow_q;
      w_cok_q <= s2_cok_q && !s2_crow_hit && !is_strm && !is_mul;
      w_cw_q <= s2_cw_q;
    end
  end
`ifndef SYNTHESIS
  // Invariant (simulation check): within one instruction the S3 write
  // rows never decrease (elementwise ops, compress's cnt, whole-register
  // word moves, one mask word per 64 elements, the reduction's single
  // final write). Consequently a write that lands on an element's old-vd
  // row after its port-C read is always the immediately preceding S3
  // write (a full-word comb hit, which takes priority) or a partial
  // write followed by a row change, so the write-invalidation clauses
  // above (r/s1/s2_crow_hit) never decide anything today. They are kept
  // as protection for a future non-monotonic writer; if this check
  // fires, review that the clauses (and their tests) still cover it.
  logic       chk_wv_q;
  logic [7:0] chk_wrow_q;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      chk_wv_q <= 1'b0;
    end else begin
      if (start_i && !run_q) chk_wv_q <= 1'b0;
      else if (w_v_q) begin
        if (chk_wv_q && (w_addr_q < chk_wrow_q))
          $error("slop_vec: S3 write row %0d after row %0d in one instruction (op %0d): old-vd write invalidation is now live",
                 w_addr_q, chk_wrow_q, op_q);
        chk_wv_q <= 1'b1;
        chk_wrow_q <= w_addr_q;
      end
    end
  end
`endif
  always_ff @(posedge clk_i) begin
    if (s2_we) begin
      w_addr_q <= s2_waddr;
      w_full_q <= s2_wfull;
      w_fbe_q <= s2_wfbe;
      w_w_q <= s2_ww;
      w_off_q <= s2_woff;
      w_d_q <= s2_wdata;
      w_clip_q <= s2_clip;
      w_lim_q <= s2_lim;
    end
  end
  assign scalar_o = sres_q;
  assign sat_o = sat_q;
  assign fflags_o = ff_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      run_q <= 1'b0;
      s0_ph_q <= PH_END;
      r_v_q <= 1'b0;
      s1_v_q <= 1'b0;
      s2_v_q <= 1'b0;
    end else if (kill_i) begin
      run_q <= 1'b0;
      s0_ph_q <= PH_END;
      r_v_q <= 1'b0;
      s1_v_q <= 1'b0;
      s2_v_q <= 1'b0;
    end else if (!run_q) begin
      if (start_i) begin
        run_q <= 1'b1;
        if (class_i.red) s0_ph_q <= PH_SEED;
        else s0_ph_q <= any_i ? PH_ELEM : PH_END;
      end
    end else begin
      if (done_o && ack_i) run_q <= 1'b0;
      if (s0_issue) begin
        unique case (s0_ph_q)
          PH_SEED: s0_ph_q <= (beg_q < end_q) ? PH_ELEM : PH_FIN;
          PH_ELEM: if (s0_last) s0_ph_q <= is_red ? PH_FIN : PH_END;
          default: s0_ph_q <= PH_END;
        endcase
      end
      if (VRF_OREG) begin
        if (s0_issue) r_v_q <= 1'b1;
        else if (r_adv) r_v_q <= 1'b0;
      end
      if (s1_load) s1_v_q <= 1'b1;
      else if (s1_adv) s1_v_q <= 1'b0;
      if (s1_adv) s2_v_q <= 1'b1;
      else if (s2_done) s2_v_q <= 1'b0;
    end
  end

  always_ff @(posedge clk_i) begin
    if (start_i && !run_q) begin
      op_q <= op_i;
      c_q <= ctl_of(op_i, class_i, imm_i[2:0]);
      k_q <= class_i;
      fp_end_q <= (op_i == VOP_FMACCW) ? 2'd2 : (op_i == VOP_FBINW) ? (imm_i[7] ? 2'd1 : 2'd2)
                : (op_i == VOP_FWRED) ? 2'd1 : 2'd0;
      form_q <= form_i;
      // A width is at most 3 (64 bits): vtype with a larger one is not supported. If its
      // highest bit is 0 for sure, a choice by width is one of four, not a comparison.
      sew_q <= {1'b0, sew_i[1:0]};
      dw_q <= {1'b0, dw_i[1:0]};
      aw_q <= {1'b0, aw_i[1:0]};
      bw_q <= {1'b0, (op_i == VOP_GATHEREI16) ? 2'd1 : sew_i[1:0]};
      vm_q <= vm_i;
      vs2_q <= vs2_i;
      vs1_q <= vs1_i;
      vd_q <= vd_i;
      scalar_q <= scalar_i;
      imm_q <= imm_i;
      vxrm_q <= vxrm_i;
      frm_q <= frm_i;
      vl10_q <= vl10_i;
      vlmax10_q <= (vlmax_i > 64'd512) ? 10'd512 : vlmax_i[9:0];
      beg_q <= beg_i;
      mvr_be0_q <= 8'hff << mvr_boff_i[2:0];
      end_q <= end_i;
      i0_q <= beg_i;
      // Slides: vslideup needs offset < 512 to place anything;
      // vslidedown reads vs2[i+off] while i+off < VLMAX.
      // So does an index of vrgather.vx/.vi. VLMAX is at most 512.
      off_ok_q <= (off64_i[63:10] == '0) &&
                  ((op_i == VOP_SLIDEUP) ? !off64_i[9] : (off64_i[9:0] < vlmax_i[9:0]));
      lim_q <= vlmax_i[9:0] - off64_i[9:0];
      off10_q <= off64_i[9:0];
      ai_q <= ai_i;
      fixed_q <= op_i == VOP_GATHER;
      // Op-level accumulators.
      cnt_q <= (op_i == VOP_COMPRESS) ? vstart10_i : 10'd0;
      cnt_ok_q <= vstart_i < (64'd512 >> sew_i);
      seen_q <= 1'b0;
      sat_q <= 1'b0;
      ff_q <= 5'd0;
      // vfirst with no set active bit returns -1.
      sres_q <= (op_i == VOP_FIRST) ? 64'hffff_ffff_ffff_ffff : 64'd0;
    end else if (run_q) begin
      if (s0_issue && (s0_ph_q == PH_ELEM)) begin
        i0_q <= i0_q + 10'd1;
        if (!fixed_q) ai_q <= ai_q + 10'd1;
      end

      // ---- S0 -> R (VRF_OREG) ----
      if (s0_issue) begin
        r_kind_q <= s0_kind;
        r_i_q <= i0_q;
        r_ai_q <= ai_q;
        r_m_q <= v0_i[i0_q[8:0]];
        r_first_q <= (i0_q == beg_q);
        r_last_q <= s0_last;
        r_skip_q <= s0_skip;
      end

      // ---- S0 / R -> S1 ----
      if (s1_load) begin
        if (VRF_OREG) begin
          s1_kind_q <= r_kind_q;
          s1_i_q <= r_i_q;
          s1_ai_q <= r_ai_q;
          s1_m_q <= r_m_q;
          s1_first_q <= r_first_q;
          s1_last_q <= r_last_q;
          s1_skip_q <= r_skip_q;
        end else begin
          s1_kind_q <= s0_kind;
          s1_i_q <= i0_q;
          s1_ai_q <= ai_q;
          s1_m_q <= v0_i[i0_q[8:0]];
          s1_first_q <= (i0_q == beg_q);
          s1_last_q <= s0_last;
          s1_skip_q <= s0_skip;
        end
        s1_ph_q <= 2'd0;
        s1_boff_q <= el_off(VRF_OREG ? r_i_q : i0_q, bw_q);
      end else if (s1_gissue) begin
        s1_ph_q <= VRF_OREG ? 2'd1 : 2'd2;
        s1_skip_q <= !g_ok;
        s1_ai_q <= g_idx[9:0];
      end else if (s1_v_q && (s1_ph_q == 2'd1)) begin
        s1_ph_q <= 2'd2;
      end

      // ---- S1 -> S2 ----
      if (s1_adv) begin
        s2_kind_q <= s1_kind_q;
        s2_i_q <= s1_i_q;
        s2_a_q <= (s1_kind_q == K_SEED) ? x_seed : x_a;
        s2_b_q <= x_b;
        s2_old_q <= x_old;
        s2_cw_q <= rdata_c_i;
        s2_abit_q <= rdata_a_i[s1_i_q[5:0]];
        s2_bbit_q <= rdata_b_i[s1_i_q[5:0]];
        s2_m_q <= s1_m_q;
        s2_first_q <= s1_first_q;
        s2_last_q <= s1_last_q;
        s2_skip_q <= s1_skip_q;
        s2_step_q <= 7'd0;
        s2_long_q <= (s1_kind_q == K_ELEM) && (vm_q || s1_m_q) && ((is_fp && !is_strm) || is_div);
        s2_end_q <= !is_div && (fp_end_q == 2'd0);
      end else if (s2_v_q && !s2_done && !fp_wait) begin
        s2_step_q <= s2_step_q + 7'd1;
        s2_end_q <= s2_step_q == (is_div ? div_n : {5'd0, fp_end_q - 2'd1});
      end

      // ---- S2 multi-cycle datapaths ----
      if (s2_v_q && (s2_kind_q == K_ELEM)) begin
        if (is_div) begin
          if (s2_step_q == 7'd0) begin
            mneg_q <= dvd_n ^ dvs_n;
            rneg_q <= dvd_n;
            mzero_q <= dvs_v == 64'd0;
            my_q <= (dvs_v ^ {64{dvs_n}}) + 64'(dvs_n);
            dquo_q <= ((dvd_v ^ {64{dvd_n}}) + 64'(dvd_n)) << (7'd64 - div_n);
            drem_q <= '0;
          end else if (s2_step_q <= div_n) begin
            drem_q <= 64'(div_ge ? (div_t - {1'b0, my_q}) : div_t);
            dquo_q <= {dquo_q[62:0], div_ge};
          end
        end
        if (is_fp && fr_v_q && !s2_end_q) begin
          // Intermediate conversion results: of vs2 or of vs1.
          if (fp.a == A_VS2) begin
            fa_q <= fp_res.result;
          end else begin
            fb_q <= fp_res.result;
          end
          fl_q <= ((s2_step_q == 7'd0) ? 5'd0 : fl_q) | fp_res.flags;
        end
      end

      if (w_v_q && is_strm) ff_q <= ff_q | fr.flags;
      if (w_v_q && w_clip_q) sat_q <= 1'b1;

      // ---- Op-level accumulators (on element completion) ----
      if (s2_v_q && s2_done) begin
        if (s2_kind_q == K_SEED) begin
          if (op_q == VOP_FRED) begin
            acc_q <= (sew_q == 3'd2) ? {32'hffff_ffff, a[31:0]} : a;
          end else begin
            // As wide as the elements that it is compared with. Of the result nobody
            // sees more than its width.
            acc_q <= ((op_q == VOP_RED) && c_q.sgn) ? sext_el(a, sew_q) : a;
          end
        end else if (s2_kind_q == K_ELEM) begin
          if (is_mask_dest) begin
            acc_q <= mword;
            if ((op_q == VOP_MSBIT) && src_act && s2_abit_q) seen_q <= 1'b1;
            if ((op_q == VOP_FCMP) && src_act) ff_q <= ff_q | fp_res.flags;
          end
          if (is_red && src_act) begin
            unique case (op_q)
              VOP_WRED: acc_q <= acc_q + op_x_q[63:0];
              VOP_FRED, VOP_FWRED: begin
                acc_q <= fp_res.result;
                ff_q <= ff_q | fp_res.flags |
                        ((op_q == VOP_FWRED) ? fl_q : 5'd0);
              end
              default: begin  // VOP_RED, imm[2:0] selects
                unique case (imm_q[2:0])
                  3'd0: acc_q <= (acc_q + a) & ones_v;
                  3'd1: acc_q <= acc_q & a;
                  3'd2: acc_q <= acc_q | a;
                  3'd3: acc_q <= acc_q ^ a;
                  default: if (acc_less == imm_q[1]) acc_q <= op_x_q[63:0];  // min, max
                endcase
              end
            endcase
          end
          if (active) begin
            if (is_fp && !is_strm) ff_q <= ff_q | fp_res.flags | ((fp_end_q != 2'd0) ? fl_q : 5'd0);
          end
          if ((op_q == VOP_IOTA) && src_act && s2_abit_q) cnt_q <= cnt_q + 10'd1;
          if ((op_q == VOP_COMPRESS) && s2_bbit_q) begin
            if (cnt_q == ((10'd512 >> sew_q) - 10'd1)) cnt_ok_q <= 1'b0;
            cnt_q <= cnt_q + 10'd1;
          end
          if ((op_q == VOP_CPOP) && src_act && s2_abit_q) begin
            sres_q <= sres_q + 64'd1;
          end
          if ((op_q == VOP_FIRST) && src_act && s2_abit_q &&
              (sres_q == 64'hffff_ffff_ffff_ffff)) begin
            sres_q <= 64'(s2_i_q);
          end
          if (op_q == VOP_MVXS) sres_q <= sext_el(a, sew_q);
          if (op_q == VOP_FMVFS) begin
            sres_q <= (sew_q == 3'd2) ? {32'hffff_ffff, a[31:0]} : a;
          end
        end
      end
    end
  end

  // Unused-by-design bits (lint).
  logic unused;
  assign unused = s2_cw_q[0];

endmodule
`default_nettype wire
