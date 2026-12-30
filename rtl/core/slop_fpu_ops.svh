// Slopcore in-house core: IEEE-754 stage functions shared by the
// scalar FPU and the vector FP path. Single source of truth for
// the arithmetic: `included both inside package slop_fpu_pkg
// (where fp_eval chains them combinationally for the vector unit)
// and inside module slop_fpu (which registers between them).
// The module copy also gives Verilator line coverage of the
// arithmetic, which it does not collect for package functions.
// Types and op codes come from slop_fpu_pkg.
  // ---------------------------------------------------------
  // The zeros in front of the first one, and normalising with their
  // number. It comes from the input alone, two bits at a time, the
  // highest first (four groups, then the four parts of the first
  // group that is not zero), and each pair shifts as soon as it is
  // known. The lower pairs of every group are ready before the group
  // is known, so nothing is counted behind a shift. Of zero it is
  // the width less one.
  // ---------------------------------------------------------
  // The first of four parts that is not zero; 3 if there is none.
  function automatic logic [1:0] first4(input logic [3:0] some);
    return some[3] ? 2'd0 : some[2] ? 2'd1 : some[1] ? 2'd2 : 2'd3;
  endfunction

  function automatic logic [5:0] zeros64(input logic [63:0] v);
    logic [3:0]       s16;             // which 16 bits, 4 bits have a one
    logic [15:0]      s4;
    logic [31:0]      n4;              // zeros in front, in every 4 bits,
    logic [15:0]      n16;             // in every 16 bits
    logic [1:0]       n;
    for (int i = 0; i < 16; i++) begin
      s4[i] = |v[4*i +: 4];
      n4[2*i +: 2] = first4(v[4*i +: 4]);
    end
    for (int i = 0; i < 4; i++) begin
      s16[i] = |v[16*i +: 16];
      n = first4(s4[4*i +: 4]);
      n16[4*i +: 4] = {n, 2'(n4[8*i +: 8] >> {~n, 1'b0})};
    end
    n = first4(s16);
    return {n, 4'(n16 >> {~n, 2'd0})};
  endfunction

  // Shifts, too. low: is there a one in the lower half of the result? One of its two bits says
  // so: whoever takes it can put them together one cycle later.
  function automatic fp_norm128_t norm128(input logic [127:0] v);
    fp_norm128_t r;
    logic [31:0]  s4;                  // which 4 bits, 16 bits have a one
    logic [7:0]   s16;
    logic [63:0]  n4;                  // zeros in front, in every 4 bits,
    logic [31:0]  n16;                 // in every 16 bits,
    logic [31:0]  n32;                 // in every 32 bits
    logic [1:0]   n;
    logic [4:0]   m;
    logic [7:0]   below;               // ones below a shift by 0, 8, ... 56
    logic [127:0] x;
    for (int i = 0; i < 32; i++) begin
      s4[i] = |v[4*i +: 4];
      n4[2*i +: 2] = first4(v[4*i +: 4]);
    end
    for (int i = 0; i < 8; i++) begin
      s16[i] = |v[16*i +: 16];
      n = first4(s4[4*i +: 4]);
      n16[4*i +: 4] = {n, 2'(n4[8*i +: 8] >> {~n, 1'b0})};
      below[i] = |(v[55:0] & (56'hff_ffff_ffff_ffff >> (8*i)));
    end
    for (int i = 0; i < 4; i++)
      n32[8*i +: 8] = s16[2*i + 1] ? {4'd0, n16[8*i + 4 +: 4]} : {4'd1, n16[8*i +: 4]};
    n = first4({|s16[7:6], |s16[5:4], |s16[3:2], |s16[1:0]});
    unique case (n)
      2'd0:    m = n32[28:24];
      2'd1:    m = n32[20:16];
      2'd2:    m = n32[12:8];
      default: m = n32[4:0];
    endcase
    r.lz = {n, m};
    x = v << {n, 5'd0};
    x = x << {m[4:3], 3'd0};
    // At most 7 bits still move into the upper half.
    r.low = {!n[1] && 1'(below >> {n[0], m[4:3]}), |(x[63:56] & (8'hff >> m[2:0]))};
    x = x << {m[2:1], 1'b0};
    r.v = x << m[0];
    return r;
  endfunction

  // ---------------------------------------------------------
  // Unpack (NaN-box check, classification, subnormal
  // normalisation).
  // ---------------------------------------------------------
  function automatic logic [63:0] fp_box_check(input logic [63:0] v,
                                               input logic d);
    return (!d && (v[63:32] != 32'hFFFF_FFFF))
               ? 64'hFFFF_FFFF_7FC0_0000 : v;
  endfunction

  // emin - lz, without a carry chain: emin is -1024 + 2, or -128 + 2,
  // and below that only the seven bits of t = 2 - lz = ~lz + 3 count.
  function automatic logic signed [15:0] exp_sub(input logic [5:0] lz,
                                                 input logic d);
    logic [6:0] t;
    logic       c;                      // carry into bit 2
    c = !(lz[1] && lz[0]);
    t = {!(c && (lz[5:2] == '0)),       // the sign
         ~lz[5:2] ^ {c && (lz[4:2] == '0), c && (lz[3:2] == '0), c && !lz[2], c},
         !(lz[1] ^ lz[0]), lz[0]};
    return d ? {5'h1F, !t[6], {3{t[6]}}, t} : {8'hFF, !t[6], t};
  endfunction

  function automatic unpacked_t unpack(input logic [63:0] v,
                                       input logic d);
    unpacked_t u;
    logic [10:0] efield;
    logic [51:0] frac;
    logic        boxed, emax_f, e_zero, f_zero;
    logic signed [15:0] normal;
    logic        sub_d, sub_s;         // the exponent is 0, as a double, as a single
    logic [5:0]  lz;
    logic [63:0] x;
    boxed = d || (&v[63:32]);
    u.raw = fp_box_check(v, d);
    if (d) begin
      u.sign = v[63]; efield = v[62:52]; frac = v[51:0];
    end else begin
      u.sign = v[31]; efield = {3'b0, v[30:23]};
      frac = {v[22:0], 29'b0};
    end
    emax_f = d ? (&v[62:52]) : (&v[30:23]);
    sub_d = d && !(|v[62:52]);
    sub_s = !d && !(|v[30:23]);
    e_zero = sub_d || sub_s;
    f_zero = !(|v[22:0]) && (!d || !(|v[51:23]));
    u.is_zero = e_zero && f_zero;
    u.is_sub  = e_zero && !f_zero;
    u.is_inf  = emax_f && f_zero;
    u.is_nan  = emax_f && !f_zero;
    u.is_snan = emax_f && !f_zero && !frac[51];
    // Subnormal: value = {0,frac} * 2^(emin-52); shift the
    // leading one up to bit 52 and lower the exponent to match.
    // A normal number has its one there, so it does not move, and
    // of a zero nothing is left. The zeros are counted before it is
    // known which of these it is, in both formats.
    lz = (zeros64({1'b0, v[51:0], 11'b0}) & {6{sub_d}}) |
         (zeros64({1'b0, v[22:0], 40'b0}) & {6{sub_s}});
    x = {!e_zero, frac, 11'b0} << {lz[5:4], 4'd0};
    x = x << {lz[3:2], 2'd0};
    x = x << lz[1:0];
    u.sig = x[63:11];
    normal = ({5'b0, efield}) - (d ? 16'sd1023 : 16'sd127);
    u.exp = u.is_sub ? exp_sub(lz, d) : u.is_zero ? FPU_ZERO_EXP : normal;
    // A single that is not NaN-boxed counts as the canonical NaN.
    if (!boxed) begin
      {u.sign, u.is_zero, u.is_sub, u.is_inf, u.is_snan} = 5'd0;
      u.is_nan = 1'b1;
      u.sig = {2'b11, 51'd0};
      u.exp = 16'sd128;
    end
    return u;
  endfunction

  // ---------------------------------------------------------
  // Constants
  // ---------------------------------------------------------
  function automatic logic [63:0] fp_canon(input logic d);
    return d ? 64'h7FF8_0000_0000_0000 : 64'hFFFF_FFFF_7FC0_0000;
  endfunction

  function automatic logic [63:0] fp_inf(input logic d, input logic s);
    return d ? {s, 11'h7FF, 52'd0} : {32'hFFFF_FFFF, s, 8'hFF, 23'd0};
  endfunction

  function automatic logic [63:0] fp_zero(input logic d, input logic s);
    return d ? {s, 63'd0} : {32'hFFFF_FFFF, s, 31'd0};
  endfunction

  function automatic logic [63:0] fp_maxfin(input logic d, input logic s);
    return d ? {s, 11'h7FE, 52'hF_FFFF_FFFF_FFFF}
             : {32'hFFFF_FFFF, s, 8'hFE, 23'h7F_FFFF};
  endfunction

  // ---------------------------------------------------------
  // Fast ops: sign injection and raw moves. They need only
  // the NaN-box check, so the FPU completes them in the issue
  // cycle.
  // ---------------------------------------------------------
  function automatic logic fp_is_fast(input logic [4:0] op);
    return (op == FPU_SGNJ) || (op == FPU_MVXF) || (op == FPU_MVFX);
  endfunction

  function automatic logic [63:0] fp_fastop(
      input logic [4:0] op, input logic d, input logic [63:0] a,
      input logic [63:0] b, input logic [1:0] aux);
    logic [63:0] ea, eb, r;
    logic sa, sb, s;
    ea = fp_box_check(a, d);
    eb = fp_box_check(b, d);
    sa = d ? ea[63] : ea[31];
    sb = d ? eb[63] : eb[31];
    s = (aux == 2'd0) ? sb : (aux == 2'd1) ? ~sb : (sa ^ sb);
    if (op == FPU_MVXF)      r = d ? a : {32'hFFFF_FFFF, a[31:0]};
    else if (op == FPU_MVFX) r = d ? a : {{32{a[31]}}, a[31:0]};
    else                     r = d ? {s, ea[62:0]}
                                   : {32'hFFFF_FFFF, s, ea[30:0]};
    return r;
  endfunction

  // Two operands without their signs: a is smaller, they are equal.
  // Not for NaNs. The bits as they come have the order of the numbers,
  // so this does not wait for unpack. Above the sign of a single
  // there are only ones.
  function automatic logic [1:0] fp_order(input logic [63:0] a, input logic [63:0] b,
                                          input logic d);
    logic [62:0] x, y;
    x = {a[62:32], a[31] && d, a[30:0]};
    y = {b[62:32], b[31] && d, b[30:0]};
    return {x < y, x == y};
  endfunction

  // Is there a special result? One LUT for each kind of operation, so that this is
  // known early.
  function automatic logic fp_hits(input logic [4:0] op, input unpacked_t ua,
                                   input unpacked_t ub, input unpacked_t uc);
    logic a, b, c;
    a = ua.is_nan || ua.is_inf;
    b = ub.is_nan || ub.is_inf;
    c = uc.is_nan || uc.is_inf;
    unique case (op)
      FPU_ADD, FPU_SUB, FPU_MUL:            return a || b;
      FPU_DIV:                              return a || b || ua.is_zero || ub.is_zero;
      FPU_SQRT:                             return a || ua.is_zero || ua.sign;
      FPU_FMA, FPU_FMS, FPU_FNMS, FPU_FNMA: return a || b || c;
      FPU_F2F:                              return a;
      FPU_F2I, FPU_I2F:                     return 1'b0;
      default:                              return 1'b1;
    endcase
  endfunction

  // ---------------------------------------------------------
  // Special cases and the compare-class ops, from unpacked
  // operands. For FPU_F2F, ua is the operand unpacked in the
  // source format. F2I/I2F never hit (own datapath); fast ops
  // are handled before this function is consulted. order comes
  // from fp_order.
  // ---------------------------------------------------------
  function automatic fp_special_t fp_special(
      input logic [4:0] op, input logic d,
      input unpacked_t ua, input unpacked_t ub, input unpacked_t uc,
      input logic [1:0] aux, input logic [1:0] order);
    fp_special_t s;
    logic sb, sp, sc, blt, beq, anan, a0inf;
    logic [9:0] cls;
    s.hit = fp_hits(op, ua, ub, uc);
    s.result = fp_canon(d);
    s.flags = 5'd0;
    sb = ub.sign ^ (op == FPU_SUB);
    sp = ua.sign ^ ub.sign ^ ((op == FPU_FNMS) || (op == FPU_FNMA));
    sc = uc.sign ^ ((op == FPU_FMS) || (op == FPU_FNMA));
    anan = ua.is_nan || ub.is_nan;
    a0inf = (ua.is_zero && ub.is_inf) || (ua.is_inf && ub.is_zero);
    // ordered comparison of two non-NaN operands
    if (ua.is_zero && ub.is_zero) begin
      blt = 1'b0; beq = 1'b1;
    end else if (ua.sign != ub.sign) begin
      blt = ua.sign; beq = 1'b0;
    end else begin
      blt = ua.sign ? (order == 2'b00) : order[1];
      beq = order[0];
    end
    // (whole-vector assignments: Verilator 5.020 rejects a
    // variable-index write to a local of a non-inlined function)
    if (ua.is_inf)       cls = ua.sign ? 10'h001 : 10'h080;
    else if (ua.is_nan)  cls = ua.is_snan ? 10'h100 : 10'h200;
    else if (ua.is_zero) cls = ua.sign ? 10'h008 : 10'h010;
    else if (ua.is_sub)  cls = ua.sign ? 10'h004 : 10'h020;
    else                 cls = ua.sign ? 10'h002 : 10'h040;

    unique case (op)
      FPU_ADD, FPU_SUB: begin
        if (anan)
          s.flags[4] = ua.is_snan | ub.is_snan;
        else if (ua.is_inf && ub.is_inf && (ua.sign != sb))
          s.flags[4] = 1'b1;
        else if (ua.is_inf || ub.is_inf)
          s.result = fp_inf(d, ua.is_inf ? ua.sign : sb);
      end
      FPU_MUL: begin
        if (anan)
          s.flags[4] = ua.is_snan | ub.is_snan;
        else if (a0inf)
          s.flags[4] = 1'b1;
        else if (ua.is_inf || ub.is_inf)
          s.result = fp_inf(d, ua.sign ^ ub.sign);
      end
      FPU_DIV: begin
        if (anan) begin
          s.flags[4] = ua.is_snan | ub.is_snan;
        end else if ((ua.is_zero && ub.is_zero) ||
                     (ua.is_inf && ub.is_inf)) begin
          s.flags[4] = 1'b1;
        end else if (ua.is_inf || ub.is_zero) begin
          s.result = fp_inf(d, ua.sign ^ ub.sign);
          s.flags[3] = ub.is_zero && !ua.is_inf;   // DZ
        end else if (ub.is_inf || ua.is_zero) begin
          s.result = fp_zero(d, ua.sign ^ ub.sign);
        end
      end
      FPU_SQRT: begin
        if (ua.is_nan)
          s.flags[4] = ua.is_snan;
        else if (ua.sign && !ua.is_zero)
          s.flags[4] = 1'b1;
        else if (ua.is_inf)
          s.result = fp_inf(d, 1'b0);
        else if (ua.is_zero)
          s.result = fp_zero(d, ua.sign);
      end
      FPU_FMA, FPU_FMS, FPU_FNMS, FPU_FNMA: begin
        if (anan || uc.is_nan || a0inf)
          s.flags[4] = ua.is_snan | ub.is_snan | uc.is_snan | a0inf;
        else if ((ua.is_inf || ub.is_inf) && uc.is_inf && (sp != sc))
          s.flags[4] = 1'b1;
        else if (ua.is_inf || ub.is_inf)
          s.result = fp_inf(d, sp);
        else if (uc.is_inf)
          s.result = fp_inf(d, sc);
      end
      FPU_F2F: begin
        if (ua.is_nan)
          s.flags[4] = ua.is_snan;
        else if (ua.is_inf)
          s.result = fp_inf(d, ua.sign);
      end
      FPU_MINMAX: begin
        s.flags[4] = ua.is_snan | ub.is_snan;
        if (ua.is_nan && ub.is_nan)    s.result = fp_canon(d);
        else if (ua.is_nan)            s.result = ub.raw;
        else if (ub.is_nan)            s.result = ua.raw;
        else if (ua.is_zero && ub.is_zero)
          s.result = fp_zero(d, (aux == 2'd0) ? (ua.sign | ub.sign)
                                              : (ua.sign & ub.sign));
        else
          s.result = ((aux == 2'd0) == blt) ? ua.raw : ub.raw;
      end
      FPU_CMP: begin
        s.result = 64'd0;
        if (anan)
          s.flags[4] = (aux == 2'd2) ? (ua.is_snan | ub.is_snan) : 1'b1;
        else
          s.result[0] = (aux == 2'd2) ? beq :
                        (aux == 2'd1) ? blt : (blt | beq);
      end
      FPU_CLASS: s.result = {54'd0, cls};
      FPU_F2I, FPU_I2F: ;
      // Undefined op codes (the decoder emits none; fast ops
      // never get here): zero result, no flags.
      default: s.result = 64'd0;
    endcase
    return s;
  endfunction

  // ---------------------------------------------------------
  // Add / multiply / FMA datapath
  // ---------------------------------------------------------
  function automatic fp_op_t fop_unp(input unpacked_t u, input logic neg);
    fp_op_t o;
    o.sign = u.sign ^ neg;
    o.exp = u.exp;
    o.sig = {u.sig, 53'd0};
    return o;
  endfunction


  function automatic fp_pp_t fp_mul_pp(input logic [52:0] a, input logic [52:0] b);
    fp_pp_t r;
    r.hi = 79'(a) * 79'(b[52:27]);
    r.lo = 80'(a) * 80'(b[26:0]);
    return r;
  endfunction

  function automatic logic [105:0] fp_mul_sum(input fp_pp_t pp);
    return 106'(pp.lo) + {pp.hi, 27'd0};
  endfunction

  // Product operand: sig = a.sig*b.sig (MSB at 104 or 105),
  // bit 105 weight 2^(ea+eb+1).
  function automatic fp_op_t fop_prod(input logic [4:0] op, input unpacked_t ua,
                                      input unpacked_t ub, input logic [105:0] p);
    fp_op_t o;
    o.sign = ua.sign ^ ub.sign ^ ((op == FPU_FNMS) || (op == FPU_FNMA));
    o.exp = ua.exp + ub.exp + 16'sd1;
    o.sig = p;
    return o;
  endfunction

  function automatic logic fma_neg_c(input logic [4:0] op);
    return (op == FPU_FMS) || (op == FPU_FNMA);
  endfunction

  function automatic fp_sum_t fop_sum(input fp_op_t x, input logic d);
    fp_sum_t s;
    s.sign = x.sign;
    s.exp = x.exp + 16'sd2;
    s.below = (d ? -16'sd1025 : -16'sd129) - x.exp;
    s.mag = {2'b0, x.sig, 20'd0};
    return s;
  endfunction

  // Exponent compare, swap, and right shift of the smaller
  // operand with a jam bit. Cancellation is only possible for
  // exponent distances <= 1, where nothing is shifted out, so
  // the 128-bit window keeps every add/FMA result exact up to
  // the jam bit (2 bits of headroom above bit 125).
  function automatic fp_align_t fp_align(input fp_op_t x, input fp_op_t y);
    fp_align_t r;
    logic x_big;
    logic signed [16:0] dxy;
    logic [15:0] dsh;
    logic [127:0] wx, wy, sm, lost;
    wx = {2'b0, x.sig, 20'd0};
    wy = {2'b0, y.sig, 20'd0};
    dxy = 17'(x.exp) - 17'(y.exp);
    x_big = !dxy[16];
    dsh = x_big ? dxy[15:0] : 16'(y.exp - x.exp);
    r.big = x_big ? wx : wy;
    sm = x_big ? wy : wx;
    r.exp = x_big ? x.exp : y.exp;
    r.sign_big = x_big ? x.sign : y.sign;
    r.sign_small = x_big ? y.sign : x.sign;
    r.eff_sub = x.sign ^ y.sign;
    if (dsh >= 16'd128) begin
      r.sml = {127'd0, (sm != 128'd0)};
    end else begin
      lost = sm & ~(~128'd0 << dsh[6:0]);
      r.sml = sm >> dsh[6:0];
      r.sml[0] = r.sml[0] | (lost != 128'd0);
    end
    return r;
  endfunction

  // Signed-magnitude add. An effective subtraction computes
  // big-sml; a borrow (possible only for exponent distance
  // <= 1, so exact) selects sml-big. Exact zero takes +0,
  // or -0 under RDN.
  function automatic fp_sum_t fp_addsub(input fp_align_t a, input logic d,
                                        input logic [2:0] rm);
    fp_sum_t s;
    logic [128:0] df;
    s.exp = a.exp + 16'sd2;
    s.below = (d ? -16'sd1025 : -16'sd129) - a.exp;
    df = {1'b0, a.big} - {1'b0, a.sml};
    if (!a.eff_sub) begin
      s.mag = a.big + a.sml;
      s.sign = a.sign_big;
    end else if (df[128]) begin
      s.mag = a.sml - a.big;
      s.sign = a.sign_small;
    end else begin
      s.mag = df[127:0];
      s.sign = (df == 129'd0) ? (rm == 3'b010) : a.sign_big;
    end
    return s;
  endfunction

  // How far exp is under the smallest normal one, less one (fp_rnd_t).
  function automatic logic signed [15:0] fp_below(input logic signed [15:0] exp,
                                                  input logic d);
    return (d ? -16'sd1023 : -16'sd127) - exp;
  endfunction

  // Leading-zero normalise a sum into round-and-pack form.
  function automatic fp_rnd_t fp_norm(input fp_sum_t s);
    fp_rnd_t r;
    fp_norm128_t n;
    n = norm128(s.mag);
    r.sign = s.sign;
    r.zero = (s.mag == 128'd0);
    r.exp = s.exp - $signed({9'd0, n.lz});
    r.below = s.below + $signed({9'd0, n.lz});
    r.sig = n.v[127:64];
    r.sticky = n.low;
    return r;
  endfunction

  // ---------------------------------------------------------
  // Conversions
  // ---------------------------------------------------------
  // Integer -> float: magnitude placed at the window top
  // (bit 127 = 2^63), then fp_norm.
  function automatic fp_sum_t i2f_sum(input logic [63:0] a, input logic d,
                                      input logic [1:0] aux);
    fp_sum_t s;
    logic [63:0] iv, m;
    logic neg;
    unique case (aux)
      2'd0:    iv = {{32{a[31]}}, a[31:0]};
      2'd1:    iv = {32'd0, a[31:0]};
      default: iv = a;
    endcase
    neg = !aux[0] && iv[63];
    m = neg ? (64'd0 - iv) : iv;
    s.sign = neg;
    s.exp = 16'sd63;
    s.below = d ? -16'sd1086 : -16'sd190;
    s.mag = {m, 64'd0};
    return s;
  endfunction

  // Float -> float: the source operand (already unpacked in
  // the source format) goes straight to round-and-pack.
  function automatic fp_rnd_t f2f_rnd(input unpacked_t u, input logic d);
    fp_rnd_t r;
    r.sign = u.sign;
    r.exp = u.exp;
    r.below = fp_below(u.exp, d);
    r.sig = {u.sig, 11'd0};
    r.sticky = 2'b00;
    r.zero = u.is_zero;
    return r;
  endfunction

  // Float -> integer, stage 1: align the significand to the
  // integer and guard bit (bit 1 = 2^0) and apply the rounding
  // increment. aux: 0=W 1=WU 2=L 3=LU. The largest magnitude the
  // integer may have and the result beyond it are chosen here, too.
  function automatic fp_f2i_t f2i_s1(input unpacked_t u, input logic [2:0] rm,
                                     input logic [1:0] aux);
    fp_f2i_t r;
    logic [64:0]  w;
    logic [63:0]  lost, ip;
    logic [6:0]   sh;
    logic g, st, up;
    logic [3:0] lim, sat;
    unique case (aux)
      2'd0: begin
        lim = u.sign ? 4'b0010 : 4'b0001;
        sat = (u.sign && !u.is_nan) ? 4'b1110 : 4'b0001;
      end
      2'd2: begin
        lim = u.sign ? 4'b1000 : 4'b0111;
        sat = (u.sign && !u.is_nan) ? 4'b1000 : 4'b0111;
      end
      default: begin
        lim = u.sign ? 4'b0000 : {{2{aux[1]}}, 2'b11};
        sat = (u.sign && !u.is_nan) ? 4'b0000 : 4'b1111;
      end
    endcase
    r.lim = lim;
    r.sat = sat;
    r.sign = u.sign;
    r.nan = u.is_nan;
    r.big = 1'b0;
    ip = 64'd0; g = 1'b0; st = 1'b0;
    // Only exponents -1 through 63 use the shift. For 0..63 the
    // distance is 63-exp. At -1 it is 64, leaving just the guard.
    sh = {u.exp[15], ~u.exp[5:0]};
    w = {u.sig, 12'd0} >> sh;
    // Form sticky in parallel. Bit i of sig falls below the guard
    // exactly when i+12 < sh. The hidden bit can never fall below it.
    lost = ~(64'hFFFF_FFFF_FFFF_FFFF << sh);
    if (!u.exp[15] && (|u.exp[14:6])) begin
      r.big = 1'b1;             // also Inf and NaN
    end else if (!u.exp[15] || (&u.exp)) begin
      {ip, g} = w;
      st = |(u.sig[51:0] & lost[63:12]);
    end else begin
      st = !u.is_zero;          // 0 < |x| < 0.5
    end
    unique case (rm)
      3'b000:  up = g & (st | ip[0]);        // RNE
      3'b010:  up = u.sign & (g | st);       // RDN
      3'b011:  up = !u.sign & (g | st);      // RUP
      3'b100:  up = g;                       // RMM
      default: up = 1'b0;                    // RTZ
    endcase
    r.ip = {1'b0, ip} + {64'd0, up};
    r.inexact = g | st;
    return r;
  endfunction

  // Float -> integer, stage 2: range check, saturation and
  // sign. NaN saturates like +big.
  function automatic fp_eval_result_t f2i_s2(input fp_f2i_t s, input logic [1:0] aux);
    fp_eval_result_t r;
    logic [64:0] lim;
    logic [63:0] m;
    lim = {1'b0, s.lim[3], {31{s.lim[2]}}, s.lim[1], {31{s.lim[0]}}};
    m = s.sign ? (64'd0 - s.ip[63:0]) : s.ip[63:0];
    r.flags = 5'd0;
    if (s.nan || s.big || (s.ip > lim)) begin
      r.flags[4] = 1'b1;
      r.result = {s.sat[3], {31{s.sat[2]}}, s.sat[1], {31{s.sat[0]}}};
    end else begin
      r.flags[0] = s.inexact;
      r.result = aux[1] ? m : {{32{m[31]}}, m[31:0]};
    end
    return r;
  endfunction

  // ---------------------------------------------------------
  // Divide / square root: radix-2 restoring digit recurrence,
  // one shared subtractor per step.
  // ---------------------------------------------------------
  function automatic fp_ds_t ds_init(input logic is_sqrt, input unpacked_t ua,
                                     input unpacked_t ub);
    fp_ds_t s;
    logic signed [15:0] e2;
    s = '0;
    s.is_sqrt = is_sqrt;
    e2 = ua.exp - (ua.exp[0] ? 16'sd1 : 16'sd0);
    if (is_sqrt) begin
      // Even exponent; radicand m in [1,4) placed so that the
      // FPU_DS_N_D-bit root has its MSB at bit N-1 and weight
      // 2^(e/2). Binary32 consumes only the top 2*N_S bits.
      s.rad = {(ua.exp[0] ? {ua.sig, 1'b0} : {1'b0, ua.sig}), 58'd0};
      s.exp = {e2[15], e2[15:1]};
      s.sign = ua.sign;
    end else begin
      s.rem = {11'd0, ua.sig};
      s.dvs = ub.sig;
      s.exp = ua.exp - ub.exp;
      s.sign = ua.sign ^ ub.sign;
    end
    return s;
  endfunction

  function automatic fp_ds_t ds_step(input fp_ds_t s);
    fp_ds_t r;
    logic [63:0] a, b, keep;
    logic [64:0] t;
    logic ok;
    r = s;
    a = s.is_sqrt ? {s.rem[61:0], s.rad[111:110]} : s.rem;
    b = s.is_sqrt ? {s.q[61:0], 2'b01} : {11'd0, s.dvs};
    t = {1'b0, a} - {1'b0, b};
    ok = !t[64];
    keep = ok ? t[63:0] : a;
    r.rem = s.is_sqrt ? keep : {keep[62:0], 1'b0};
    r.q = {s.q[62:0], ok};
    r.rad = {s.rad[109:0], 2'b00};
    return r;
  endfunction

  function automatic fp_rnd_t ds_fin(input fp_ds_t s, input logic d);
    fp_rnd_t r;
    logic [63:0] sig;
    sig = d ? (s.q << (64 - FPU_DS_N_D)) : (s.q << (64 - FPU_DS_N_S));
    r.sign = s.sign;
    r.zero = 1'b0;
    r.sticky = {s.rem != 64'd0, s.rad != 112'd0};
    if (sig[63]) begin
      r.sig = sig;
      r.exp = s.exp;
    end else begin
      r.sig = {sig[62:0], 1'b0};   // quotient < 1
      r.exp = s.exp - 16'sd1;
    end
    // Not in the branches above: Verilator 5.020 makes it 0 there.
    r.below = (d ? -16'sd1023 : -16'sd127) - s.exp + $signed({15'd0, !sig[63]});
    return r;
  endfunction

  // ---------------------------------------------------------
  // Round and pack. rm: 0 RNE, 1 RTZ, 2 RDN, 3 RUP, 4 RMM,
  // 5 ROD (vfncvt.rod); 6/7 never reach here from the core
  // and behave as RTZ.
  // Whether a result is rounded up is known last. So there are both, and who
  // takes them can choose one cycle later.
  // ---------------------------------------------------------
  function automatic fp_rounded_t fp_round(input fp_rnd_t ri, input logic d,
                                           input logic [2:0] rm);
    fp_rounded_t r;
    logic signed [15:0] emax;
    logic [63:0] x, big;
    logic [63:0] moves;
    logic [62:0] f, up;
    logic sub, far, lost, guard, rest, lsb, inexact, round_up;
    logic near, away, over, ovf, ones, guard0, rest0, up0;
    emax = d ? 16'sd1023 : 16'sd127;
    near = (rm == 3'b000) || (rm == 3'b100);
    away = ((rm == 3'b010) && ri.sign) || ((rm == 3'b011) && !ri.sign);
    // Below emin the significand moves right until its exponent is emin: by one
    // more than ri.below.
    sub = !ri.below[15];
    far = |ri.below[14:6];
    x = !sub ? ri.sig : far ? 64'd0 : {1'b0, ri.sig[63:1]} >> ri.below[5:0];
    // The bits that are below the guard bit already, and those that move there. This
    // does not wait for the shift.
    rest0 = (|ri.sticky) | (d ? (|ri.sig[9:0]) : (|ri.sig[38:0]));
    for (int i = 0; i < 64; i++) moves[i] = (i == 0) || (ri.below[5:0] >= 6'(i));
    lost = sub && (far || (d ? (|(ri.sig[63:10] & moves[53:0])) : (|(ri.sig[63:39] & moves[24:0]))));
    rest = rest0 | lost;
    guard0 = d ? ri.sig[10] : ri.sig[39];
    inexact = rest0 | guard0 | (sub && (far || (d ? (|(ri.sig[63:11] & moves[52:0]))
                                                  : (|(ri.sig[63:40] & moves[23:0])))));
    // Exponent field and fraction in one number: a carry out of the fraction
    // makes the next binade, also the first normal one from a subnormal, and
    // infinity from the largest one. A single lies at the top, and the ones below
    // it take the carry up to it.
    guard = d ? x[10] : x[39];
    lsb = d ? x[11] : x[40];
    f = {sub ? 11'd0 : 11'(ri.exp + emax), x[62:40], d ? x[39:11] : {29{1'b1}}};
    up = f + 63'd1;
    round_up = away ? inexact :
               (rm == 3'b000) ? guard & (rest | lsb) :      // RNE
               (rm == 3'b100) ? guard :                     // RMM
               (rm == 3'b101) && inexact && !lsb;           // ROD, else RTZ
    // Too large for the format before rounding, or then: with only ones, where
    // nothing has moved. up0: such a number is rounded up.
    over = ri.exp > emax;
    ones = (&ri.sig[63:40]) && (!d || (&ri.sig[39:11]));
    up0 = (near && guard0) || (away && (guard0 || rest0));
    ovf = over || ((ri.exp == emax) && ones && up0);
    // Tininess, Berkeley-style "after rounding" (matches Sail): only
    // values headed subnormal can be tiny, and one binade below emin only
    // those that do not reach 2^emin when they are rounded there as if the
    // exponent had no limit.
    big = ri.zero ? fp_zero(d, ri.sign) :
          (near || away) ? fp_inf(d, ri.sign) : fp_maxfin(d, ri.sign);
    r.up = round_up && !ri.zero && !over;
    r.high = d ? {ri.sign, up} : {32'hFFFF_FFFF, ri.sign, up[59:29]};
    r.low = (ri.zero || over) ? big : d ? {ri.sign, f} : {32'hFFFF_FFFF, ri.sign, f[59:29]};
    r.flags = 5'd0;
    if (!ri.zero) begin
      r.flags[0] = inexact || ovf;                          // NX
      r.flags[1] = inexact && sub && !((ri.below == 16'sd0) && ones && up0);  // UF
      r.flags[2] = ovf;                                     // OF
    end
    return r;
  endfunction

