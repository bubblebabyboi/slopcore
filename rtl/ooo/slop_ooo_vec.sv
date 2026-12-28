// Vectors in the out-of-order core (#192; docs/OOO_DESIGN.md, "Floating point
// and vector"): the vector unit, the sequencer of vector loads and stores, the
// vector registers and the rule what is legal, as in the in-order core. The head
// runs one vector instruction at a time, when nothing older can fail. So
// nothing here is ever undone, and only the head knows about the window.
//
//   vset_i     vsetvl with its type in rs2: vl and vtype change in this cycle
//   set_i      any other vset* that is in front of the next instruction. For that one its vl
//              and vtype count, not the CSRs. With set_goes_i they become the CSRs
//   start_i    arithmetic: the unit takes the operands. done_o, some cycles
//              later, comes together with what changes beside the registers
//   access_i   a load or store. It stays until access_done_o or access_fault_o; its
//              accesses go out one after the other, through the MMU and the
//              port of the head
`default_nettype none
module slop_ooo_vec
  import slop_pkg::*, slop_ooo_pkg::vec_access_t, slop_ooo_pkg::vset_t, slop_cache_pkg::VRF_OREG;
#(
    // Cacheable windows, as in the caches
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0
) (
    input  wire          clk_i,
    input  wire          rst_ni,
    input  wire          cache_en_i,
    // The instruction at the head
    input  wire ctrl_t   ctrl_i,
    input  wire [31:0]   insn_i,
    input  wire [63:0]   imm_i,
    input  wire [63:0]   scalar_i,       // rs1, or f register rs1: with start_i,
    input  wire          held_i,         // but with held_i it is opnd_i[0]
    input  wire [1:0][63:0] opnd_i,      // rs1, rs2: with vset_i, and as long as access_i
    output logic         illegal_o,
    // The one behind it. With next_i none is left that changes vtype before that starts, but set_i;
    // vl can still change: a fault-only-first load does it in its last cycle (vl_o)
    input  wire          next_i,
    input  wire ctrl_t   next_ctrl_i,
    input  wire [31:0]   next_insn_i,
    input  wire slop_vec_pkg::vrule_t next_rule_i, // slop_vrule of it
    input  wire          next_starts_i,  // it is the one at the head from the next cycle on
    input  wire          next_loads_i,   // it is a load that may start now,
    input  wire [11:3]   next_addr_i,    // and this is its first doubleword
    input  wire          vset_i,
    input  wire vset_t   set_i,
    input  wire          set_goes_i,
    input  wire          start_i,
    input  wire          access_i,
    // Arithmetic
    output wire          busy_o,         // from the cycle after start_i on
    input  wire          wait_i,         // nobody can take the result yet
    output wire          done_o,         // its last cycle
    output wire [63:0]   scalar_o,       // for an x or f register
    // CSRs
    /* verilator lint_off UNUSEDSIGNAL */ // vtype[62:8] are 0
    input  wire [63:0]   vtype_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [63:0]   vl_i,
    input  wire [63:0]   vstart_i,
    input  wire [1:0]    vxrm_i,
    input  wire [1:0]    vs_i,
    input  wire [1:0]    fs_i,
    input  wire [2:0]    frm_i,
    output wire          vset_o,
    output wire [63:0]   vset_avl_o,
    output wire [63:0]   vset_vtype_o,
    output wire          vset_keep_o,    // vl stays, as far as it fits
    output wire          vset_max_o,     // vl becomes VLMAX
    output wire          dirty_o,        // VS
    output wire          vstart_we_o,
    output wire [8:0]    vstart_o,
    output wire          vl_we_o,        // a fault-only-first load got shorter
    output wire [9:0]    vl_o,
    output wire          sat_o,
    output wire          fflags_we_o,    // also: FS
    output wire [4:0]    fflags_o,
    // FPU, as in slop_vec: it belongs to this block while busy_o
    output wire          fpu_req_o,
    output wire          fpu_strm_o,
    input  wire          fpu_sdone_i,
    output wire [4:0]    fpu_op_o,
    output wire          fpu_fmt_d_o,
    output wire [2:0]    fpu_rm_o,
    output wire [2:0][63:0] fpu_opnd_o,
    output wire [1:0]    fpu_aux_o,
    input  wire          fpu_done_i,
    input  wire [63:0]   fpu_result_i,
    input  wire [4:0]    fpu_flags_i,
    // Multiplier of the slow units
    output wire          mul_req_o,
    output wire [1:0]    mul_sgn_o,
    output wire [63:0]   mul_a_o,
    output wire [63:0]   mul_b_o,
    input  wire [127:0]  mul_prod_i,
    // Loads and stores
    output vec_access_t  access_o,       // what it asks for
    output wire          access_req_o,   // it has its translation, and goes to memory
    output wire          access_done_o,  // the instruction is over, without a trap
    output wire          access_fault_o, // or it traps, at access_o.va with the bits .low
    output wire          then_o,         // access_o.next may come in the next cycle, for this
    output wire [11:3]   then_addr_o,    // doubleword. It may be wrong
    input  wire          pa_ok_i,        // translated, and the PMP has its verdict
    input  wire [63:0]   pa_i,
    input  wire          pa_allow_i,
    input  wire          pa_fault_i,
    input  wire          rsp_i,
    input  wire [63:0]   rsp_data_i
);
  // ---- What it is ----
  logic [2:0] sew, lmul;
  assign sew = vtype_i[5:3];
  assign lmul = vtype_i[2:0];
  /* verilator lint_off UNUSEDSIGNAL */  // only what vls_ctl looks at
  ctrl_t       begins;                   // the load or store that may begin in the next cycle
  logic [31:0] begins_insn;
  /* verilator lint_on UNUSEDSIGNAL */
  assign begins = next_i ? next_ctrl_i : ctrl_i;
  assign begins_insn = next_i ? next_insn_i : insn_i;
  // The state that this one, or the next one, runs with
  logic       behind_set;                // a vset* is in front of it
  logic [2:0] begins_sew, begins_lmul;
  logic [9:0] begins_vl;
  logic [8:0] begins_vstart;             // every vector instruction leaves it 0
  assign behind_set = next_i && set_i.valid;
  assign begins_sew = behind_set ? set_i.vtype[5:3] : sew;
  assign begins_lmul = behind_set ? set_i.vtype[2:0] : lmul;
  assign begins_vl = behind_set ? set_i.vl : vl_i[9:0];
  assign begins_vstart = (behind_set || access_i || busy_o) ? 9'd0 : vstart_i[8:0];
  // Whether an instruction is legal is known when it starts, one cycle before it can do
  // anything. next_rule_i has the answer for each vtype.
  logic next_illegal;
  slop_vjudge u_vjudge (
      .rule_i(next_rule_i), .vill_i(behind_set ? set_i.vill : vtype_i[63]), .sew_i(begins_sew), .lmul_i(begins_lmul),
      .vstart_i({55'd0, begins_vstart}), .vs_i, .fs_i, .frm_i, .illegal_o(next_illegal));

  always_ff @(posedge clk_i) if (next_starts_i) illegal_o <= next_illegal;

  // ---- vset* ----
  logic has_x0;                          // vsetvl with x0 as rs1
  assign vset_o = vset_i || set_goes_i;
  assign has_x0 = vset_i && (insn_i[19:15] == 5'd0);
  assign vset_keep_o = has_x0 && (insn_i[11:7] == 5'd0);
  assign vset_max_o = has_x0 && (insn_i[11:7] != 5'd0);
  assign vset_avl_o = vset_i ? opnd_i[0] : {54'd0, set_i.vl};
  assign vset_vtype_o = vset_i ? opnd_i[1] : {set_i.vill, 55'd0, set_i.vtype};

  // ---- Vector registers ----
  // They belong to the load or store at the head, else to the vector unit.
  logic         vec_done, vec_sat, runs_fp_q, writes_q;
  logic         vu_ld_a, vu_ld_b, vu_ld_c, vu_re_a, vu_re_b, vu_re_c, vu_we;
  logic [2:0]   vu_same;
  logic         ls_re_a, ls_re_c, ls_we, ls_we_q, ls_hold;
  logic         vrf_we;
  logic [7:0]   vu_ra_a, vu_ra_b, vu_ra_c, vu_wa, vu_wbe, ls_ra_a, ls_ra_c, ls_wa, ls_wbe, ls_wa_q, ls_wbe_q;
  logic [7:0]   vrf_wa, vrf_wbe;
  logic [63:0]  vu_wd, ls_wd, ls_wd_q, vrf_wd;
  logic [2:0][63:0] word;
  logic [63:0]  index_word;              // word[0], with VRF_OREG one cycle earlier
  logic [511:0] v0;
  // What a load reads is written one cycle later: the answer of the cache comes late in
  // its cycle. The load is over in the cycle after its last word at the earliest, so the next
  // instruction does not notice. Only the next index may lie in the word that is written.
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) ls_we_q <= 1'b0;
    else         ls_we_q <= ls_we;
  always_ff @(posedge clk_i) begin
    ls_wa_q  <= ls_wa;
    ls_wbe_q <= ls_wbe;
    ls_wd_q  <= ls_wd;
  end
  assign ls_hold = ls_we_q && (ls_wa_q == ls_ra_a);
  assign vrf_we = access_i ? ls_we_q : vu_we;
  assign vrf_wa = access_i ? ls_wa_q : vu_wa;
  assign vrf_wbe = access_i ? ls_wbe_q : vu_wbe;
  assign vrf_wd = access_i ? ls_wd_q : vu_wd;
  // The output register of port A is here: an index goes into its sum from in front of it.
  if (VRF_OREG) begin : g_word_a
    logic [63:0] word_q;
    always_ff @(posedge clk_i) if (access_i || vu_ld_a) word_q <= index_word;
    assign word[0] = word_q;
  end else begin : g_word_a_off
    assign word[0] = index_word;
  end
  slop_vregfile #(.A_OREG(1'b0)) u_vregfile (
      .clk_i,
      .re_a_i(access_i ? ls_re_a && !ls_hold : vu_re_a), .raddr_a_i(access_i ? ls_ra_a : vu_ra_a), .rdata_a_o(index_word),
      .re_b_i(!access_i && vu_re_b), .raddr_b_i(vu_ra_b), .rdata_b_o(word[1]),
      .re_c_i(access_i ? ls_re_c : vu_re_c), .raddr_c_i(access_i ? ls_ra_c : vu_ra_c), .rdata_c_o(word[2]),
      // A load or store never makes a word wait that is on its way.
      .ld_a_i(access_i || vu_ld_a), .ld_b_i(access_i || vu_ld_b), .ld_c_i(access_i || vu_ld_c),
      // Nor does it read the word that is written: ls_hold.
      .same_i(access_i ? 3'd0 : vu_same),
      .v0_o(v0), .we_i(vrf_we), .waddr_i(vrf_wa), .wbe_i(vrf_wbe), .wdata_i(vrf_wd));

  // ---- Arithmetic ----
  logic [63:0] vlmax, scalar;
  logic        single;                   // the scalar is an f register with a single
  logic [2:0]  copies;                   // log2 of the registers of vmv<n>r
  always_comb begin
    logic [63:0] group;
    unique case (lmul)
      3'd1:    group = 64'd1024;
      3'd2:    group = 64'd2048;
      3'd3:    group = 64'd4096;
      3'd5:    group = 64'd64;
      3'd6:    group = 64'd128;
      3'd7:    group = 64'd256;
      default: group = 64'd512;
    endcase
    vlmax = group >> (sew + 3'd3);
    copies = (insn_i[19:15] == 5'd1) ? 3'd1 : (insn_i[19:15] == 5'd3) ? 3'd2
           : (insn_i[19:15] == 5'd7) ? 3'd3 : 3'd0;
  end
  // An f register that holds no single counts as the canonical NaN, also in
  // the moves, merges and slides that do not calculate. Both places are looked at before
  // one is chosen: that comes late.
  function automatic logic [63:0] unboxed(input logic [63:0] v, input logic is_single);
    return (is_single && (v[63:32] != 32'hFFFF_FFFF)) ? 64'hFFFF_FFFF_7FC0_0000 : v;
  endfunction
  assign single = ctrl_i.fp_rs1 && (sew == 3'd2);
  assign scalar = held_i ? unboxed(opnd_i[0], single) : unboxed(scalar_i, single);
  slop_vec u_vec (
      .clk_i, .rst_ni, .kill_i(1'b0), .start_i, .ack_i(!wait_i),
      .op_i(ctrl_i.bext_op), .form_i(ctrl_i.fpu_aux), .sew_i(sew), .vl_i, .vstart_i, .vlmax_i(vlmax),
      .vta_i(vtype_i[6]), .vma_i(vtype_i[7]), .vm_i(insn_i[25]), .vs2_i(insn_i[24:20]),
      .vs1_i(insn_i[19:15]), .vd_i(insn_i[11:7]), .nreg_i(4'd1 << copies), .scalar_i(scalar), .imm_i,
      .vxrm_i, .frm_i,
      .ld_a_o(vu_ld_a), .ld_b_o(vu_ld_b), .ld_c_o(vu_ld_c),
      .re_a_o(vu_re_a), .raddr_a_o(vu_ra_a), .rdata_a_i(word[0]),
      .re_b_o(vu_re_b), .raddr_b_o(vu_ra_b), .rdata_b_i(word[1]),
      .re_c_o(vu_re_c), .raddr_c_o(vu_ra_c), .rdata_c_i(word[2]),
      .same_o(vu_same), .v0_i(v0), .we_o(vu_we), .waddr_o(vu_wa), .wbe_o(vu_wbe), .wdata_o(vu_wd),
      .busy_o, .done_o(vec_done), .scalar_o, .sat_o(vec_sat), .fflags_o,
      .fpu_req_o, .fpu_strm_o, .fpu_sdone_i, .mul_req_o, .mul_sgn_o, .mul_a_o, .mul_b_o, .mul_prod_i,
      .fpu_op_o, .fpu_fmt_d_o, .fpu_rm_o, .fpu_a_o(fpu_opnd_o[0]), .fpu_b_o(fpu_opnd_o[1]),
      .fpu_c_o(fpu_opnd_o[2]), .fpu_aux_o, .fpu_done_i, .fpu_result_i, .fpu_flags_i);
  assign done_o = busy_o && vec_done && !wait_i;

  // ---- Loads and stores ----
  logic trim, acc, packs, unpack, refused, misalign, xlate, next, late, wide, ls_over;
  logic [11:3] then_addr;
  logic [7:0]  bytes;
  logic [2:0]  low;
  logic [63:0] va, data;
  assign access_o = '{misalign: misalign, xlate: xlate, next: next && !late, wide: wide,
                      bytes: bytes, va: va, low: low, data: data};
  assign access_req_o = xlate && pa_ok_i && !refused && !unpack;
  // The table of the head's pages is read one cycle before the access, so the address has
  // to be known by then. What the instruction does with each element is decoded one cycle
  // before it begins. What runs leaves vstart 0, but a fault-only-first load may leave a
  // shorter vl. That is known late, so both are decoded.
  slop_vec_pkg::vls_ctl_t ls_ctl, ls_ctl_trim, ls_ctl_q;
  assign ls_ctl = slop_vec_pkg::vls_ctl(begins.mem_read, begins.bext_op, begins.funct3, begins_insn[25],
                                        begins_insn[31:29], begins_sew, begins_lmul, begins_vl, begins_vstart);
  assign ls_ctl_trim = slop_vec_pkg::vls_ctl(begins.mem_read, begins.bext_op, begins.funct3, begins_insn[25],
                                             begins_insn[31:29], sew, lmul, vl_o, 9'd0);
  always_ff @(posedge clk_i) if (!access_i || ls_over) ls_ctl_q <= (trim && !behind_set) ? ls_ctl_trim : ls_ctl;
  slop_vls #(.C0_BASE(C0_BASE), .C0_SIZE(C0_SIZE), .C1_BASE(C1_BASE), .C1_SIZE(C1_SIZE),
             .ADDR_REG(1'b1), .INDEX_EARLY(VRF_OREG)) u_vls (
      .clk_i, .rst_ni, .cache_en_i, .valid_i(access_i), .kill_i(1'b0), .ctl_i(ls_ctl_q),
      .vs2_i(insn_i[24:20]), .vd_i(insn_i[11:7]), .base_i(opnd_i[0]), .stride_i(opnd_i[1]), .v0_i(v0),
      .done_o(access_done_o), .trim_o(trim), .fault_o(access_fault_o), .elem_o(vl_o), .low_o(low), .vstart_o,
      .re_a_o(ls_re_a), .raddr_a_o(ls_ra_a), .rdata_a_i(index_word),
      .hold_i(ls_hold), .re_c_o(ls_re_c), .raddr_c_o(ls_ra_c), .rdata_c_i(word[2]),
      .we_o(ls_we), .waddr_o(ls_wa), .wbe_o(ls_wbe), .wdata_o(ls_wd),
      .acc_o(acc), .addr_o(va), .wide_o(wide), .mem_be_o(bytes), .mem_wdata_o(data),
      .misalign_o(misalign), .packed_o(packs), .unpack_o(unpack), .next_o(next), .late_o(late),
      .then_o(then_addr),
      .wait_i(xlate && !pa_ok_i && !pa_fault_i), .pa_ok_i, .pa_i, .allow_i(pa_allow_i),
      .fault_i(acc && (pa_fault_i || refused)), .mem_done_i(rsp_i), .mem_rdata_i(rsp_data_i));
  // In the last cycle of a load or store, and between two, that is the first word of the next one. (That
  // a fault-only-first load ends is known late.)
  assign then_o = access_i ? !next : next_loads_i;
  assign then_addr_o = (access_i && !(access_done_o && !ls_ctl_q.ff)) ? then_addr : next_addr_i;
  // A misaligned element traps, whatever its page: it does not ask for one.
  assign xlate = acc && !misalign;
  // Several elements at once are never refused: they come again one by one (unpack). That does not
  // have to wait until it is known whether the address is cacheable.
  assign refused = pa_ok_i && (!pa_allow_i || (|pa_i[63:56])) && !packs;

  // ---- What changes in the CSRs ----
  // With the last cycle of an instruction: it can neither fail nor be removed.
  assign ls_over = access_done_o || access_fault_o;
  assign dirty_o = (done_o && (writes_q || (vstart_i != 64'd0))) ||
                   access_fault_o || (access_done_o && (ctrl_i.mem_read || (vstart_i != 64'd0)));
  assign vstart_we_o = done_o || ls_over;
  assign vl_we_o = trim;
  assign sat_o = done_o && vec_sat;
  assign fflags_we_o = done_o && runs_fp_q;
  always_ff @(posedge clk_i)
    if (start_i) begin
      writes_q  <= ctrl_i.vec_rd;
      runs_fp_q <= (ctrl_i.bext_op >= VOP_FBIN) && (ctrl_i.bext_op <= VOP_FMVFS);
    end

`ifndef SYNTHESIS
  // What this block relies on.
  logic chk_live_q;
  logic chk_new_q;                       // the one at the head has just started
  logic chk_illegal;                     // judged now
  slop_vlegal u_chk_vlegal (
      .ctrl_i, .instr_i(insn_i), .imm_i(imm_i[7:0]), .rd_i(insn_i[11:7]), .vill_i(vtype_i[63]),
      .sew_i(sew), .lmul_i(lmul), .vstart_i, .vs_i, .fs_i, .frm_i, .illegal_o(chk_illegal),
      /* verilator lint_off PINCONNECTEMPTY */
      .vstart0_o());
      /* verilator lint_on PINCONNECTEMPTY */
  // The bytes of the group, with shifters
  logic [9:0]  chk_len, chk_first;
  logic [63:0] chk_at;
  assign chk_len = ls_ctl_q.whole ? 10'((64'(insn_i[31:29]) + 64'd1) << 6)
                 : (ctrl_i.bext_op == VLS_MASK) ? 10'((vl_i + 64'd7) >> 3) : 10'(vl_i << ls_ctl_q.eew);
  assign chk_at = vstart_i << (ls_ctl_q.whole ? ls_ctl_q.idx_eew : ls_ctl_q.eew);
  assign chk_first = (chk_at > 64'd512) ? 10'd512 : chk_at[9:0];
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) chk_new_q <= 1'b0;
    else chk_new_q <= next_starts_i;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) chk_live_q <= 1'b1;
    else if (chk_live_q) begin
      if (access_i && vrf_we && ((ls_re_a && !ls_hold && (ls_ra_a == vrf_wa)) || (ls_re_c && (ls_ra_c == vrf_wa))))
        $error("slop_ooo_vec: a load or store reads word %0d while it is written", vrf_wa);
      if ((vset_i && (start_i || busy_o || access_i)) || (start_i && (busy_o || access_i)) || (busy_o && access_i) ||
          (set_goes_i && (vset_i || start_i || (busy_o && !done_o) || (access_i && !access_done_o))))
        $error("slop_ooo_vec: two vector instructions at a time");
      if ((vset_i || start_i || access_i) && chk_illegal)
        $error("slop_ooo_vec: an illegal instruction runs");
      if (chk_new_q && (illegal_o != chk_illegal))
        $error("slop_ooo_vec: judged with another vtype or vstart");
      if (access_i && ((vl_i > 64'd512) || (vstart_i > 64'd511) || (ls_ctl_q.len != chk_len) || (ls_ctl_q.first != chk_first)))
        $error("slop_ooo_vec: a load or store of the bytes %0d to %0d, not %0d to %0d", ls_ctl_q.first, ls_ctl_q.len,
               chk_first, chk_len);
      if (access_i && (ls_ctl_q != slop_vec_pkg::vls_ctl(ctrl_i.mem_read, ctrl_i.bext_op, ctrl_i.funct3, insn_i[25],
                                                         insn_i[31:29], sew, lmul, vl_i[9:0], vstart_i[8:0])))
        $error("slop_ooo_vec: decoded for another instruction");
    end
`endif
endmodule
`default_nettype wire
