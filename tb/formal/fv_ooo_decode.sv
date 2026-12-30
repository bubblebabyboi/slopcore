// Routing of one expanded instruction (#192, #193). No assumptions. The
// reference takes the operation from slop_decoder, which both cores use.
// This checks the fast choice of unit and ordering flags against that
// operation. Legality checks in the head and scheduling are downstream.
// The registers give the search for planted bugs a state.
`default_nettype none
module fv_ooo_decode import slop_ooo_pkg::*; (
    input wire                     clk_i,
    input wire slop_pkg::fetched_t in_i,
    input wire branch_t            branch_i,
    input wire                     fault_i,
    input wire                     fault_page_i,
    input wire [1:0]               fs_i,
    input wire [1:0]               vs_i,
    input wire slower_t            slower_i
);
  slop_pkg::fetched_t insn;
  branch_t            branch;
  logic               fault, page;
  logic [1:0]         fs, vs;
  slower_t            slower;
  always_ff @(posedge clk_i)
    {insn, branch, fault, page, fs, vs, slower} <=
        {in_i, branch_i, fault_i, fault_page_i, fs_i, vs_i, slower_i};

  dec_t            d;
  slop_pkg::ctrl_t got, c;
  stop_e           stop;
  logic            alone;
  slop_ooo_decode_one dut (
      .in_i(insn), .branch_i(branch), .fault_i(fault), .fault_page_i(page),
      .fs_i(fs), .vs_i(vs), .slower_i(slower), .dec_o(d), .ctrl_o(got),
      .stop_o(stop), .alone_o(alone));

  logic [4:0] rs1, rd;
  slop_decoder reference (
      .instr_i(insn.instr), .ctrl_o(c), .imm_o(), .rs1_o(rs1), .rs2_o(), .rd_o(rd));

  // Vector FP arithmetic needs FS too. Vector loads and stores use the
  // vector register file regardless of element width.
  wire vfp = c.vec && !c.mem_read && !c.mem_write && (c.funct3 inside {3'd1, 3'd5});
  wire legal = c.valid && !fault && (!(c.fp || vfp) || (fs != 0)) &&
               (!c.vec || (slop_pkg::HAS_V && (vs != 0)));

  // The trap handler's CSRs and time keep rename open. A register mask
  // can change the translation mode. The five-bit immediate mask cannot.
  wire [11:0] csr = insn.instr[31:20];
  wire open_csr = csr inside {12'h100, 12'h104, 12'h105, 12'h140, 12'h141, 12'h142, 12'h143, 12'h144,
                              12'h300, 12'h304, 12'h305, 12'h340, 12'h341, 12'h342, 12'h343, 12'h344,
                              12'hc01};
  wire mode = c.csr && (csr inside {12'h100, 12'h300}) &&
              ((c.funct3 inside {3'd1, 3'd5}) || (!c.csr_imm && (rs1 != 0)));

  // Only a FENCE that orders writes before reads and names a device
  // waits for stores on this single hart. FENCE.I always closes rename.
  wire fence = insn.instr[6:0] == 7'h0f;
  wire [3:0] pred = insn.instr[27:24], succ = insn.instr[23:20];
  wire orders = pred[0] && succ[1] && (|(pred[3:2] | succ[3:2]));

  unit_e want;
  always_comb begin
    if (!legal || c.ecall || c.ebreak || c.mret || c.sret || c.wfi || c.sfence)
      want = U_STOP;
    else if (c.csr)
      want = open_csr ? U_HEAD : U_STOP;
    else if (fence)
      want = (c.funct3 == 1) ? U_STOP : orders ? U_HEAD : U_NONE;
    else if (c.fp_op || c.vec || c.lr || c.sc || c.amo)
      want = U_HEAD;
    else if (c.mem_read)
      want = (c.fp ? slower.fp : slower.load) ? U_HEAD : U_LOAD;
    else if (c.mem_write)
      want = (c.fp ? slower.fp : slower.store) ? U_HEAD : U_STORE;
    else if (c.branch || c.jalr)
      want = U_BRANCH;
    else if (rd == 0)
      want = U_NONE;
    else if (c.muldiv || (c.bext && slop_bext_pkg::bop_pipe(c.bext_op[5:0])))
      want = U_SLOW;
    else
      want = U_ALU;
  end

  wire bars = (want == U_HEAD) && (mode || fence || c.mem_write || (c.mem_read && !c.lr && !c.vec));
  wire isolate = (slower.head && (want == U_HEAD)) || (slower.slow && (want == U_SLOW)) ||
                 (slower.branch && (want == U_BRANCH)) || (slower.alu && (want inside {U_NONE, U_ALU}));
  always_comb begin
    a_legal:  assert ((got.valid == legal) && (!legal || (got == c)));
    a_route:  assert (d.unit == want);
    a_bars:   assert (d.bars == bars);
    a_stores: assert (bars_stores(d) == (legal && mode));
    a_safe:   assert (d.safe == (legal && c.vset));
    a_alone:  assert (alone == isolate);
    a_fault:  assert (stop == (fault ? (page ? STOP_PAGE : STOP_ACCESS) : STOP_INSN));

    c_alu:     cover (d.unit == U_ALU);
    c_branch:  cover (d.unit == U_BRANCH);
    c_slow:    cover (d.unit == U_SLOW);
    c_fp:      cover (legal && c.fp_op && !alone);
    c_fl:      cover (c.fp && (d.unit == U_LOAD));
    c_fs:      cover (c.fp && (d.unit == U_STORE));
    c_fp_head: cover (c.fp && c.mem_read && (d.unit == U_HEAD) && d.bars);
    c_fs_off:  cover (!fault && c.fp_op && (fs == 0) && (d.unit == U_STOP));
    c_vfp:     cover (legal && vfp);
    c_vs_off:  cover (!fault && c.vec && (vs == 0) && (d.unit == U_STOP));
    c_vset:    cover (d.safe);
    c_vl:      cover (legal && c.vec && c.mem_read && !d.bars);
    c_vs:      cover (legal && c.vec && c.mem_write && d.bars);
    c_amo:     cover (legal && c.amo && d.bars);
    c_lr:      cover (legal && c.lr && !d.bars);
    c_sc:      cover (legal && c.sc && d.bars);
    c_status:  cover (legal && mode && d.bars);
    c_time:    cover (legal && c.csr && (csr == 12'hc01) && (d.unit == U_HEAD));
    c_cycle:   cover (legal && c.csr && (csr == 12'hc00) && (d.unit == U_STOP));
    c_io:      cover (legal && fence && d.bars);
    c_rw:      cover (legal && fence && (pred == 3) && (succ == 3) && (d.unit == U_NONE));
    c_fence_i: cover (legal && fence && (d.unit == U_STOP));
    c_sfence:  cover (legal && c.sfence && (d.unit == U_STOP));
    c_alone:   cover (alone && (d.unit == U_HEAD));
    c_illegal: cover (!fault && !c.valid && (d.unit == U_STOP));
    c_fault:   cover (fault && c.amo && (stop == STOP_PAGE));
  end
endmodule
`default_nettype wire
