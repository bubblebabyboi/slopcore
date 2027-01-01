// The out-of-order core (#185): wires between the blocks of rtl/ooo and the
// parts that it shares with the in-order core (slop_core.sv): CSRs, MMU, decoder, units.
// slop_cpu has this one, or the other with +define+SLOP_INORDER. Software sees the same.
// The ports are those of slop_core, but the data cache is in here, so its memory bus
// takes the place of the data port.
// docs/OOO_DESIGN.md explains the stages and the blocks.
//
//   slop_ooo_fetch -> slop_ooo_decode -> slop_ooo_rename -> queues -> registers, units
//                                              |                          |
//                                        slop_ooo_rob  <- reports --------+
//                                              |
//                               commit_t, flush_t to everybody
//
// SLOWER (slower_t) sends classes of instructions to the head or makes them run
// alone in the window. 0: every instruction goes the fast way.
`default_nettype none
module slop_ooo_core
  import slop_ooo_pkg::*, slop_cache_pkg::FPGA_TIMING, slop_cache_pkg::TLB2_SETS,
         slop_cache_pkg::pma_cacheable, slop_cache_pkg::DOP_STORE, slop_pkg::HAS_V;
#(
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0,
    parameter int unsigned DC_SETS = 64,
    parameter int unsigned DC_WAYS = 8,
    parameter slower_t     SLOWER  = '0
) (
    // As in slop_core
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         rst_soon_i,      // 1 from a cycle before a reset: do not read the AES tables
    input  wire         cache_en_i,
    input  wire  [63:0] boot_pc_i,
    output logic        ireq_valid_o,
    input  wire         ireq_ready_i,
    output wire  [63:0] ireq_addr_o,
    output wire         ireq_spec_o,
    input  wire         irsp_valid_i,
    input  wire  [63:0] irsp_rdata_i,
    input  wire         irsp_wide_i,
    output logic        icache_inval_o,
    // The data cache is in here: its memory bus, and the stores for dbg_st_*
    output wire         dbus_req_valid_o,
    input  wire         dbus_req_ready_i,
    output wire  [63:0] dbus_req_addr_o,
    output wire         dbus_req_write_o,
    output wire   [7:0] dbus_req_len_o,
    output wire  [63:0] dbus_req_wdata_o,
    output wire   [7:0] dbus_req_be_o,
    output wire         dbus_req_last_o,
    input  wire         dbus_rsp_valid_i,
    input  wire  [63:0] dbus_rsp_rdata_i,
    input  wire         dbus_rsp_last_i,
    output wire         store_o,
    output wire  [63:0] store_addr_o,
    output wire   [7:0] store_bytes_o,
    output wire  [63:0] store_data_o,
    output wire         trap_o,
    output wire  [63:0] trap_cause_o,
    output wire  [63:0] trap_pc_o,
    input  wire         trap_halt_i,
    input  wire  [63:0] time_i,
    input  wire         irq_m_timer_i,
    input  wire         irq_m_soft_i,
    input  wire         irq_m_ext_i,
    input  wire         irq_s_timer_i,
    input  wire         ev_imiss_i,
    input  wire         irq_s_ext_i
);
  // ------------------------------------------------------------
  // What goes from block to block
  // ------------------------------------------------------------
  // To everybody
  commit_t   [NUM_LANES-1:0]     commit;
  flush_t                        flush;
  resolve_t                      resolve;
  progress_t                     progress;
  wake_t                         wake;
  // Fetch, decode, rename
  slop_pkg::fetched_t [1:0]      fetched;
  logic                          give1, give2, room, fetch_fault, fetch_fault_page, decode_empty, rename_empty;
  logic      [63:0]              fetch_fault_va;
  branch_t                       fetch_no;
  dec_t      [NUM_LANES-1:0]     dec;
  slop_pkg::ctrl_t [NUM_LANES-1:0] ctrl, ctrl_q;
  logic      [NUM_LANES-1:0]     take;
  uop_t      [NUM_LANES-1:0]     uop;
  wait_t     [NUM_LANES-1:0][2:0] waits;
  // Queues, registers, units
  places_t                       places;
  won_t                          won;
  alu_go_t   [NUM_LANES-1:0]     alu_go;
  slow_go_t                      slow_go;
  mem_go_t                       mem_go;
  data_go_t                      data_go, data_came;  // data_came: only if it has started
  came_t                         came;
  logic                          m2_ok;
  head_go_t                      head_go;
  logic                          head_gone;
  pause_t                        slow_pause, head_pause;
  logic      [1:0][63:0]         slow_opnd;
  logic      [2:0][63:0]         opnd;
  /* verilator lint_off UNUSEDSIGNAL */      // only the trace reads them
  write_t    [NUM_LANES-1:0]     alu_write;
  /* verilator lint_on UNUSEDSIGNAL */
  write_t                        load_write;
  book_t                         slow_book, head_book;
  logic                          head_bets, head_result_ok;
  logic      [63:0]              slow_result, head_result;
  report_t   [NUM_LANES-1:0]     alu_report;
  report_t                       load_report, store_report, head_report;
  // Memory
  cache_ask_t                    cache_ask;
  cache_page_t                   cache_page;
  cache_keys_t                   cache_keys;
  cache_tell_t                   cache_tell;
  search_t                       search;
  found_t                        found;
  leave_t                        leave;
  logic                          mem_gone;
  page_ask_t                     page_ask;
  page_ahead_t                   page_ahead;
  page_end_t                     page_end;
  page_t                         page;
  store_put_t                    store_put;
  logic                          store_put_ready;
  localparam int unsigned NEXT_W = (DC_SETS * DC_WAYS > 512) ? 11 : 9;
  logic             [NEXT_W+2:3] store_next;
  /* verilator lint_off UNUSEDSIGNAL */      // its store is 0
  mem_left_t                     load_left;
  /* verilator lint_on UNUSEDSIGNAL */
  mem_left_t                     mem_left;
  hold_t                         hold;
  lock_t     [NUM_LOCKS-1:0]     locks;
  before_t                       before_head;
  logic                          none_before;
  store_t                        store_left;
  // Head
  head_runs_t                    head_runs, head_over;
  head_next_t                    head_next;
  assign mem_left = '{load: load_left.load, load_rob: load_left.load_rob, store: store_left};

  // Which classes are slow. A simulation can choose: +slop_slower=<slower_t in hex>,
  // or +slop_slower_random for other ones in every cycle.
  slower_t slower;
`ifdef SLOP_COMMIT_TRACE
  slower_t slower_q;
  logic    slower_random;
  initial begin
    slower_q = SLOWER;
    slower_random = ($value$plusargs("slop_slower=%h", slower_q) == 0) &&
                    ($test$plusargs("slop_slower_random") != 0);
  end
  always @(posedge clk_i) if (slower_random) slower_q <= slower_t'($urandom);
  assign slower = slower_q;
`else
  assign slower = SLOWER;
`endif

  // ------------------------------------------------------------
  // CSRs
  // ------------------------------------------------------------
  logic [1:0]  priv, fs, vs, data_priv;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] mstatus;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] satp;
  logic        sum, mxr;
  logic [11:0] csr_addr;
  logic [63:0] csr_read, csr_rmw_read, csr_rdata, csr_rmw_rdata, csr_wdata;
  logic        csr_bad, csr_illegal, csr_intent, csr_we;
  logic [2:0]  sys_op;
  logic        sys_bad, sys_illegal, ret, irq_now, irq, irq_pend_now, irq_pend;
  logic [63:0] ret_pc, irq_cause_now, irq_cause;
  logic        trap, trap_halted;
  logic [63:0] trap_cause, trap_pc, trap_tval, trap_target;
  logic [25:0] events;
  logic [NUM_LANES-1:0] retire;
  logic        fp_written;
  logic        fpu_req, fpu_ack, fpu_ready, fpu_done;
  logic [63:0] fpu_result;
  logic [4:0]  fpu_flags, fpu_flags_q, vec_flags_q;
  logic        fpu_done_q, vec_flags_we_q;
  logic [2:0]  fpu_rm, frm;
  slop_pkg::ctrl_t head_ctrl, next_ctrl;
  slop_vec_pkg::vrule_t next_rule;
  logic        vec_next, vec_held, vec_wait;
  logic [31:0] head_insn, next_insn;
  logic [63:0] head_konst;
  logic [1:0][63:0] head_opnd;
  // Vectors
  logic        vec_set, vec_start, vec_access, vec_illegal, vec_busy, vec_done, vec_req, vec_over, vec_fault;
  logic [63:0] vec_scalar, vec_vl;
  vec_access_t vec_tell;
  logic [63:0] vtype, vl, vstart, new_avl, new_vtype;
  logic [1:0]  vxrm;
  logic        new_vtype_we, new_vill, keep_vl, max_vl, vec_dirty, vstart_we, vl_we, vec_sat, vec_flags_we;
  logic [8:0]  new_vstart;
  logic [9:0]  new_vl;
  logic [4:0]  vec_flags;
  logic        vec_fpu_req, vec_fpu_strm, vec_fpu_sdone, vec_fpu_fmt_d, vec_mul_req;
  logic [4:0]  vec_fpu_op;
  logic [2:0]  vec_fpu_rm;
  logic [2:0][63:0] vec_fpu_opnd;
  logic [1:0]  vec_fpu_aux, vec_mul_sgn;
  logic [63:0] vec_mul_a, vec_mul_b;
  logic [127:0] vec_mul_prod;
`ifndef SYNTHESIS
  logic        vrf_we;                         // into the vector registers, for the trace
  logic [7:0]  vrf_wa, vrf_wbe;
  logic [63:0] vrf_wd;
`endif
  assign data_priv = ((priv == 2'b11) && mstatus[17]) ? mstatus[12:11] : priv;  // MPRV
  assign trap_o = trap || trap_halted;
  assign trap_cause_o = trap_cause;
  assign trap_pc_o = trap_pc;
  always_comb begin
    fp_written = 1'b0;
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      retire[l] = commit[l].valid;
      fp_written |= commit[l].valid && commit[l].writes && commit[l].fpd;
    end
  end

  // PMP ports: a is fetch, b data, c the page walker
  logic [2:0]  pmp_ready;
  logic        pmp_fetch, pmp_fetch_page, pmp_data, pmp_data_page, pmp_data_big, pmp_walk;
  logic [63:0] fetch_pa, data_pa, walk_addr, walk_wdata;
  logic [63:0] side_data, walk_rdata;          // words read by the head and the walker
  logic        fetch_xlate, data_xlate, walk_req, data_on, data_write;
  logic [1:0]  walk_acc;
  // What the head reads here comes from registers. It has its CSR number two cycles before it
  // looks, and what changes a CSR is over by then. A counter is one cycle older, an
  // interrupt comes one cycle later. The flags of the FPU have time until the next CSR
  // instruction, too. They come late, so they are looked at behind their register.
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {irq, irq_pend, fpu_done_q, vec_flags_we_q} <= '0;
    else begin
      irq <= irq_now;
      irq_pend <= irq_pend_now;
      fpu_done_q <= fpu_done;
      vec_flags_we_q <= vec_flags_we;
    end
  always_ff @(posedge clk_i) begin
    csr_rdata <= csr_read;
    csr_rmw_rdata <= csr_rmw_read;
    // Without FPGA_TIMING slop_csr looks at csr_we for a write of a read-only CSR.
    csr_illegal <= csr_bad || (csr_intent && (csr_addr[11:10] == 2'b11));
    sys_illegal <= sys_bad;
    irq_cause <= irq_cause_now;
    fpu_flags_q <= fpu_flags;
    vec_flags_q <= vec_flags;
  end
  slop_csr #(.FPGA_TIMING(FPGA_TIMING), .WR_LEGAL(1'b1), .HAS_V(HAS_V), .HAS_MMU(slop_pkg::HAS_MMU)) u_csr (
      .clk_i, .rst_ni,
      .addr_i(csr_addr), .rdata_o(csr_read), .rmw_rdata_o(csr_rmw_read), .illegal_o(csr_bad),
      .wr_en_i(csr_we), .wr_intent_i(csr_intent), .wdata_i(csr_wdata),
      .sys_illegal_o(sys_bad), .sys_op_i(sys_op), .ret_en_i(ret),
      .trap_take_i(trap), .trap_cause_i(trap_cause), .trap_pc_i(trap_pc), .trap_tval_i(trap_tval),
      .trap_target_o(trap_target), .irq_pend_o(irq_pend_now), .irq_valid_o(irq_now), .irq_cause_o(irq_cause_now),
      .time_i, .irq_m_timer_i, .irq_m_soft_i, .irq_m_ext_i, .irq_s_timer_i, .irq_s_ext_i,
      .priv_o(priv), .sum_o(sum), .mxr_o(mxr), .satp_o(satp), .mstatus_o(mstatus),
      .xret_pc_o(ret_pc), .retire_i(retire), .ev_i(events), .ev_two_i({two_q, 1'b0}), .fs_o(fs), .vec_vs_o(vs),
      .fp_load_pend_i(1'b0),
      // Flags are final as soon as the FPU has them. Compares change nothing else.
      .fflags_we_i(fpu_done_q || vec_flags_we_q), .fflags_i(vec_flags_we_q ? vec_flags_q : fpu_flags_q), .frm_o(frm),
      .fp_dirty_i(fp_written || vec_flags_we_q || (fpu_done_q && (fpu_flags_q != '0))),
      .vset_en_i(new_vtype_we), .vset_avl_i(new_avl), .vset_vtype_i(new_vtype),
      .vset_keep_vl_i(keep_vl), .vset_vlmax_i(max_vl), .vec_dirty_i(vec_dirty),
      .vstart_we_i(vstart_we), .vstart_wdata_i(new_vstart), .vl_we_i(vl_we), .vl_wdata_i(new_vl),
      .vxsat_set_i(vec_sat), .vtype_o(vtype), .vl_o(vl), .vstart_o(vstart), .vset_vl_o(vec_vl),
      .vset_vill_o(new_vill),
      .vxrm_o(vxrm),
      /* verilator lint_off PINCONNECTEMPTY */
      .trap_priv_o(),
      /* verilator lint_on PINCONNECTEMPTY */
      .pmp_vld_i({walk_req, data_on && data_xlate, fetch_xlate}), .pmp_rdy_o(pmp_ready),
      .pmp_addr_a_i(fetch_pa), .pmp_acc_a_i(2'd2), .pmp_priv_a_i(priv), .pmp_allow_a_o(pmp_fetch),
      .pmp_page_d_i(fetch_pa[55:12]), .pmp_allow_d_o(pmp_fetch_page),
      .pmp_addr_b_i(data_pa), .pmp_acc_b_i(data_write ? 2'd1 : 2'd0), .pmp_priv_b_i(data_priv),
      .pmp_wide_b_i(head_wide || !head_asks), .pmp_allow_b_o(pmp_data), .pmp_page_b_o(pmp_data_page), .pmp_big_b_o(pmp_data_big),
      .pmp_addr_c_i(walk_addr), .pmp_acc_c_i(walk_acc), .pmp_priv_c_i(2'b01), .pmp_wide_c_i(1'b1),
      .pmp_allow_c_o(pmp_walk));

  // ------------------------------------------------------------
  // MMU: fetch, and data. That is the head, or a page for the load pipe
  // ------------------------------------------------------------
  // Only an instruction that is certain may walk, and the head waits until older loads
  // have their data and older stores their page, so never both. The others only look, and
  // the head goes first.
  logic [63:0] fetch_va, head_va, data_va;
  logic        fetch_mmu_fault, fetch_mmu_page, data_fault, data_fault_page, data_ok;
  logic        needs_sum, needs_mxr, data_big, data_none;
  logic        head_access, head_soon, head_write, head_wide, head_early, head_cached, asks;
  logic        head_asks, head_ask_write, head_pa_ok, head_allow, head_fault, head_fault_page;
  logic [63:0] head_ask_va, head_pa;
  logic [63:0] sfence_va;
  logic        sfence, sfence_one, context_changes, walk_abandon, walk_lock, walk_we, walk_grant, walk_allowed;
  logic        walk_guess, walk_later, nothing_older, page_first;    // see ireq_spec_o
  logic        tlb2_hit, data_miss;
  // With FPGA_TIMING the translation comes from a register, which has what the port of the
  // MMU was asked for one cycle ago: head_ahead_q or page_ask.ahead say for whom.
  logic head_asks_q, head_ahead_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {head_asks_q, head_ahead_q} <= '0;
    else begin
      head_asks_q  <= head_asks;
      head_ahead_q <= head_asks && head_access;
    end
  logic data_on_head, data_must;
  assign data_on_head = head_access && (!FPGA_TIMING || head_ahead_q);
  assign asks = page_ask.valid && !head_asks && (!FPGA_TIMING || (page_ask.ahead && !head_asks_q));
  assign data_on = head_asks ? data_on_head : asks;
  // Whether it may walk is known early: only a question that waits already may.
  assign data_must = head_asks ? data_on_head : page_ask.walk && (!FPGA_TIMING || (page_ask.walk_ahead && !head_asks_q));
  assign data_va = head_asks ? head_ask_va : {page_ask.vpage, 12'd0};
  assign data_write = head_asks ? head_ask_write : page_ask.is_store;
  assign data_ok = data_xlate && pmp_ready[1];
  // Keep the simulation probes available in both builds.
`ifndef SYNTHESIS
  /* verilator lint_off UNUSEDSIGNAL */
  wire walk_for_data;
  wire [63:0] walk_va;
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  if (slop_pkg::MMU > 1) begin : g_invalid_mmu
    $error("SLOP_MMU must be 0 or 1");
  end
  if (slop_pkg::HAS_MMU) begin : g_mmu
    slop_mmu #(.FPGA_TIMING(FPGA_TIMING), .TLB2_SETS(TLB2_SETS), .PMP_INCLUDES_GRANT(1'b1)) u_mmu (
        .clk_i, .rst_ni, .satp_i(satp), .sum_i(sum), .mxr_i(mxr), .tlb2_hit_o(tlb2_hit), .d_miss_o(data_miss),
        .flush_i(sfence), .flush_one_i(sfence_one), .flush_va_i(sfence_va), .abort_i(trap || context_changes),
        .if_va_i(fetch_va), .if_priv_i(priv), .if_pa_o(fetch_pa), .if_ok_o(fetch_xlate),
        .if_fault_o(fetch_mmu_fault), .if_fault_page_o(fetch_mmu_page), .if_first_i(nothing_older && page_first),
        .d_va_i(data_va), .d_write_i(data_write), .d_priv_i(data_priv), .d_valid_i(data_on),
        // A walk may write a D bit: not before older stores, which may write the same entry.
        .d_walk_i(!(head_asks && head_early)),
        .d_done_i(!data_on || data_fault), .d_pa_o(data_pa), .d_ok_o(data_xlate),
        .d_fault_o(data_fault), .d_fault_page_o(data_fault_page), .d_needs_sum_o(needs_sum),
        .d_needs_mxr_o(needs_mxr), .d_big_o(data_big),
        .d_look_i(!head_asks && !page_ask.walk), .d_must_i(data_must), .d_none_o(data_none),
        .dl_va_i(head_asks ? head_ask_va : {page_ahead.vpage, 12'd0}),
        .dl_write_i(head_asks ? head_ask_write : page_ahead.is_store),
        .dl_mem_i(head_asks ? head_access : page_ahead.waits), .dl_ld_i(1'b1), .dl_vld_i(1'b1),
        .walk_req_o(walk_req), .walk_abandon_o(walk_abandon), .walk_lock_o(walk_lock),
        .walk_addr_o(walk_addr), .walk_we_o(walk_we), .walk_wdata_o(walk_wdata), .walk_acc_o(walk_acc),
        .walk_guess_o(walk_guess), .walk_later_i(walk_later), .walk_grant_i(walk_grant), .walk_rdata_i(walk_rdata),
        .walk_pmp_allow_i(walk_allowed));
`ifndef SYNTHESIS
    assign walk_for_data = u_mmu.req_is_data_q;
    assign walk_va = u_mmu.req_va_q;
`endif
  end else begin : g_bare
    wire unused_mmu = &{1'b0, satp, page_ahead, sfence_one, sfence_va, walk_grant, walk_allowed,
                         walk_later, walk_rdata, data_must, data_va};
    // Pass full physical addresses to PMP. The FPGA data port still samples
    // the lookahead address so the access and its protection check line up.
    assign fetch_pa = fetch_va;
    assign fetch_xlate = 1'b1;
    assign fetch_mmu_fault = 1'b0;
    assign fetch_mmu_page = 1'b0;
    if (FPGA_TIMING) begin : g_registered
      always_ff @(posedge clk_i or negedge rst_ni)
        if (!rst_ni) begin
          data_pa <= '0;
          data_xlate <= 1'b0;
        end else begin
          data_pa <= head_asks ? head_ask_va : {page_ahead.vpage, 12'd0};
          data_xlate <= !(sfence || trap || context_changes);
        end
    end else begin : g_direct
      assign data_pa = data_va;
      assign data_xlate = 1'b1;
    end
    assign data_fault = 1'b0;
    assign data_fault_page = 1'b0;
    assign data_miss = 1'b0;
    assign data_none = 1'b0;
    assign needs_sum = 1'b0;
    assign needs_mxr = 1'b0;
    assign data_big = 1'b1;
    assign tlb2_hit = 1'b0;
    assign walk_guess = 1'b0;
    assign walk_req = 1'b0;
    assign walk_abandon = 1'b0;
    assign walk_lock = 1'b0;
    assign walk_addr = '0;
    assign walk_we = 1'b0;
    assign walk_wdata = '0;
    assign walk_acc = '0;
`ifndef SYNTHESIS
    assign walk_for_data = '0;
    assign walk_va = '0;
`endif
  end

  slop_ooo_pages #(.HAS_MMU(slop_pkg::HAS_MMU), .REGISTER_ASK(FPGA_TIMING && !HAS_V)) u_pages (
      .clk_i, .rst_ni, .empty_i(sfence || context_changes), .mode_i({data_priv, sum, mxr}),
      .soon_i(head_soon), .access_i(head_access), .va_i(head_va), .write_i(head_write),
      .ok_o(head_pa_ok), .pa_o(head_pa), .allow_o(head_allow), .fault_o(head_fault), .fault_page_o(head_fault_page),
      .ask_o(head_asks), .va_o(head_ask_va), .write_o(head_ask_write),
      // While it asks, the answer is for the head, not for a page of the load pipe.
      .pa_ok_i(data_on_head && data_ok),
      .pa_i(data_pa[63:12]), .allow_i(pmp_data), .page_allow_i(pmp_data_page), .fault_i(data_fault),
      .fault_page_i(data_fault_page));

  // The answer to the load pipe. Not for a device, and only for whole pages.
  // Who may write a page may read it, too, in the page table and in the PMP.
  logic page_good, page_valid_q;
  page_t page_q;
  assign page_good = data_ok && pmp_data && pmp_data_page && !(|data_pa[63:56]) &&
                     pma_cacheable(data_pa, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE);
  // Memory that is cached begins and ends with a block of 2 MiB.
  localparam bit BIG_CACHED = ((C0_BASE | C0_SIZE | C1_BASE | C1_SIZE) & 64'h1F_FFFF) == 64'd0;
  assign head_cached = pma_cacheable(head_pa, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE);
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) page_valid_q <= 1'b0;
    else         page_valid_q <= page_end.done && !flush.valid;
  // What the page does not allow is final only for an instruction that is certain.
  logic page_done;
  assign page_done = page_ask.walk ? data_ok || data_fault : page_good;
  assign page_end = '{done: asks && page_done,
                      none: asks && !page_ask.walk && !page_done && (data_none || data_fault || data_ok),
                      wrote: asks && page_ask.walk && walk_we};
  always_ff @(posedge clk_i) begin
    page_q.valid    <= 1'b1;
    page_q.vpage    <= page_ask.vpage;
    page_q.page     <= data_pa[55:12];
    page_q.load_ok  <= page_good;
    page_q.store_ok <= page_good && page_ask.is_store;
    page_q.store_no <= !page_good && page_ask.is_store;
    page_q.any_sum  <= data_ok && !needs_sum;
    page_q.any_mxr  <= data_ok && !needs_mxr;
    page_q.big      <= page_good && data_big && pmp_data_big && BIG_CACHED;
  end
  always_comb begin
    page = page_q;
    page.valid = page_valid_q;
  end

  // ------------------------------------------------------------
  // Fetch, decode, rename
  // ------------------------------------------------------------
  logic clean, cleaned, fetch_stall, fetch_first, take_back;
  logic                 branch_commits;
  logic [NUM_LANES-1:0] calls;
  always_comb begin
    branch_commits = 1'b0;                   // at most one per cycle
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      branch_commits |= commit[l].valid && commit[l].is_branch;
      calls[l] = commit[l].valid && commit[l].is_call;
    end
  end
  slop_ooo_fetch #(.HAS_MMU(slop_pkg::HAS_MMU)) u_fetch (
      .clk_i, .rst_ni, .boot_pc_i, .room_i(room), .give_o({give2, give1}), .take_back_o(take_back),
      .instr_o(fetched), .branch_o(fetch_no), .fault_o(fetch_fault), .fault_page_o(fetch_fault_page),
      .fault_addr_o(fetch_fault_va), .flush_i(flush), .resolve_i(resolve), .commit_i(branch_commits),
      .calls_i(calls), .priv_i(priv), .satp_i(context_changes && (csr_addr == 12'h180)),
      .va_o(fetch_va), .pa_ok_i(fetch_xlate && pmp_ready[0]), .pa_i(fetch_pa),
      .fault_i(fetch_mmu_fault), .fault_page_i(fetch_mmu_page), .allow_i(pmp_fetch),
      .page_allow_i(pmp_fetch_page), .block_i(clean), .ireq_valid_o, .ireq_ready_i, .ireq_addr_o,
      .ireq_first_o(fetch_first), .page_first_o(page_first), .irsp_valid_i, .irsp_rdata_i, .irsp_wide_i);
  assign fetch_stall = room && !give1;
  // An uncached fetch may have side effects, so it waits for all older instructions. So does a
  // page walk for fetch that would read an uncached table: the walk is given up until then.
  assign nothing_older = rename_empty && decode_empty;
  assign ireq_spec_o = !(nothing_older && fetch_first);

  slop_ooo_decode u_decode (
      .clk_i, .rst_ni, .room_o(room),
      .give_i({give2, give1}), .take_back_i(take_back), .instr_i(fetched),
      .branch_i({fetch_no, fetch_no}), .fault_i(fetch_fault), .fault_page_i(fetch_fault_page),
      .fault_addr_i(fetch_fault_va), .flush_i(flush), .resolve_i(resolve), .fs_i(fs), .vs_i(vs),
      .slower_i(slower), .dec_o(dec), .ctrl_o(ctrl), .take_i(take), .alone_i(rename_empty),
      .empty_o(decode_empty));
  slop_ooo_rename u_rename (
      .clk_i, .rst_ni, .dec_i(dec), .take_o(take), .uop_o(uop), .empty_o(rename_empty), .irq_i(irq),
      .commit_i(commit), .flush_i(flush), .resolve_i(resolve), .places_i(places), .left_i(mem_left),
      .mem_gone_i(mem_gone), .slow_gone_i(slow_pause.alu), .head_gone_i(head_gone),
      .over_i(head_over));
  always_ff @(posedge clk_i) ctrl_q <= ctrl;     // beside uop

  // ------------------------------------------------------------
  // Queues, registers and ALUs, slow units
  // ------------------------------------------------------------
  slop_ooo_iq u_iq (
      .clk_i, .rst_ni, .uop_i(uop), .flush_i(flush), .pause_i(slow_pause), .came_i(came.alu),
      .wake_i(wake), .wait_o(waits), .places_o(places), .won_o(won), .go_o(alu_go));
  slop_ooo_exec u_exec (
      .clk_i, .rst_ni, .flush_i(flush), .uop_i(uop), .alu_go_i(alu_go), .slow_go_i(slow_go),
      .mem_go_i(mem_go), .data_go_i(data_go), .head_go_i(head_go), .wake_i(wake),
      .cache_tell_i(cache_tell), .m2_ok_i(m2_ok), .load_write_i(load_write), .came_o(came),
      .slow_opnd_o(slow_opnd), .opnd_o(opnd), .write_o(alu_write), .report_o(alu_report),
      .resolve_o(resolve));
  slop_ooo_slow #(.FPGA_TIMING(FPGA_TIMING)) u_slow (
      .clk_i, .rst_ni, .rst_soon_i, .flush_i(flush), .uop_i(uop),
      .wait_i({waits[1][1:0], waits[0][1:0]}), .places_i(places), .won_i(won), .wake_i(wake), .pause_o(slow_pause), .go_o(slow_go),
      .opnd_i(slow_opnd), .book_o(slow_book), .result_o(slow_result),
      .vec_busy_i(vec_busy), .vec_req_i(vec_mul_req), .vec_sgn_i(vec_mul_sgn), .vec_a_i(vec_mul_a),
      .vec_b_i(vec_mul_b), .vec_prod_o(vec_mul_prod));

  // ------------------------------------------------------------
  // Loads and stores in the window
  // ------------------------------------------------------------
  always_comb begin
    data_came = data_go;
    data_came.valid = data_go.valid && came.data;
  end
  slop_ooo_mem #(.HAS_MMU(slop_pkg::HAS_MMU), .BANK_HINT(NEXT_W > 9)) u_mem (
      .clk_i, .rst_ni, .flush_i(flush), .forget_i(sfence || context_changes),
      .mode_i({data_priv, sum, mxr}), .progress_i(progress), .uop_i(uop),
      .wait_i({waits[1][1:0], waits[0][1:0]}), .places_i(places), .won_i(won), .pause_i(head_pause),
      .hold_i(hold), .unlock_i(head_over.valid),
      .book_i({head_book, slow_book}), .book_bet_i(head_bets), .no_bets_i(slower.bet), .go_o(mem_go),
      .data_go_o(data_go), .came_i(came.mem), .data_came_i(came.data), .base_i(opnd[0]),
      .ask_o(cache_ask), .search_o(search), .found_i(found), .book_data_i({head_result, slow_result}), .book_ok_i(head_result_ok),
      .keys_o(cache_keys), .cache_page_o(cache_page), .cache_tell_i(cache_tell), .leave_o(leave), .gone_o(mem_gone),
      .m2_ok_o(m2_ok), .wake_o(wake), .write_o(load_write), .report_o(load_report),
      .page_ask_o(page_ask), .page_ahead_o(page_ahead), .page_end_i(page_end), .page_i(page),
      .store_left_i(mem_left.store), .left_o(load_left));
  slop_ooo_sq #(.NEXT_W(NEXT_W)) u_sq (
      .clk_i, .rst_ni, .search_i(search), .leave_i(leave), .data_go_i(data_came), .commit_i(commit),
      .flush_i(flush), .lock_i(locks), .before_i(before_head), .none_o(none_before), .data_i(opnd[1]), .put_ready_i(store_put_ready), .found_o(found),
      .report_o(store_report), .put_o(store_put), .next_o(store_next), .left_o(store_left));

  // ------------------------------------------------------------
  // Head
  // ------------------------------------------------------------
  logic        head_pre, head_then;
  logic [11:3] head_then_addr;
  logic        head_req, head_rsp;
  logic [1:0]  head_op;
  logic [7:0]  head_bytes;
  logic [63:0] head_data;
  slop_ooo_head u_head (
      .clk_i, .rst_ni, .flush_i(flush), .uop_i(uop), .ctrl_i(ctrl_q), .wait_i(waits),
      .places_i(places), .won_i(won), .wake_i(wake), .progress_i(progress), .left_i(mem_left),
      .pause_o(head_pause), .go_o(head_go), .gone_o(head_gone), .opnd_i(opnd[1:0]), .book_o(head_book),
      .book_bet_o(head_bets), .result_ok_o(head_result_ok), .book_taken_i(slow_book.valid),
      .result_o(head_result), .runs_o(head_runs), .over_o(head_over), .hold_o(hold), .lock_o(locks),
      .before_o(before_head), .none_before_i(none_before), .pa_cached_i(head_cached), .early_o(head_early),
      .report_o(head_report),
      .next_o(head_next),
      .csr_addr_o(csr_addr), .csr_rdata_i(csr_rdata), .csr_rmw_rdata_i(csr_rmw_rdata), .mstatus_i(mstatus),
      .csr_illegal_i(csr_illegal), .csr_intent_o(csr_intent), .csr_we_o(csr_we),
      .csr_wdata_o(csr_wdata), .sys_op_o(sys_op), .sys_illegal_i(sys_illegal), .ret_o(ret),
      .ret_pc_i(ret_pc), .priv_i(priv), .irq_i(irq), .irq_pend_i(irq_pend), .irq_cause_i(irq_cause),
      .trap_o(trap), .trap_cause_o(trap_cause), .trap_pc_o(trap_pc), .trap_tval_o(trap_tval),
      .trap_target_i(trap_target), .trap_halt_i, .trap_halted_o(trap_halted),
      .sfence_o(sfence), .sfence_one_o(sfence_one), .sfence_va_o(sfence_va), .context_o(context_changes),
      .access_o(head_access), .access_soon_o(head_soon), .va_o(head_va), .write_o(head_write),
      .wide_o(head_wide), .pa_ok_i(head_pa_ok), .pa_i(head_pa), .pa_fault_i(head_fault),
      .pa_fault_page_i(head_fault_page), .pa_allow_i(head_allow),
      .pte_written_i(head_asks && walk_we),
      .req_o(head_req), .req_op_o(head_op), .req_bytes_o(head_bytes),
      .req_data_o(head_data), .rsp_i(head_rsp), .rsp_data_i(side_data), .pre_o(head_pre),
      .put_i(store_put), .put_ready_i(store_put_ready),
      .fpu_req_o(fpu_req), .fpu_ack_o(fpu_ack), .ctrl_o(head_ctrl), .fpu_rm_o(fpu_rm),
      .fpu_done_i(fpu_done), .fpu_result_i(fpu_result), .frm_i(frm),
      .insn_o(head_insn), .konst_o(head_konst), .opnd_o(head_opnd), .vec_set_o(vec_set),
      .vec_start_o(vec_start), .vec_wait_o(vec_wait), .vec_access_o(vec_access), .vec_illegal_i(vec_illegal),
      .vec_held_o(vec_held), .vec_next_o(vec_next), .next_ctrl_o(next_ctrl), .next_insn_o(next_insn),
      .next_rule_o(next_rule),
      .vec_done_i(vec_done), .vec_scalar_i(vec_scalar), .vec_vl_i(vec_vl), .vec_access_i(vec_tell),
      .vec_req_i(vec_req), .vec_over_i(vec_over), .vec_fault_i(vec_fault),
      .clean_o(clean), .inval_o(cleaned));
  // The I$ forgets its lines one cycle after the last answer of the D$. Nothing fetched
  // until then is used: the instructions behind a FENCE.I are fetched again.
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) icache_inval_o <= 1'b0;
    else icache_inval_o <= cleaned;
  assign fpu_done = fpu_ready && fpu_ack;
  // The head runs one instruction at a time, so the FPU is the vector unit's as
  // long as that works. It takes every result at once. Both read it one cycle
  // later, from the registers of the FPU.
  slop_fpu #(.STREAM(HAS_V)) u_fpu (
      .clk_i, .rst_ni, .req_i(vec_busy ? vec_fpu_req : fpu_req), .ack_i(vec_busy || fpu_ack),
      .kill_i(1'b0), .done_o(fpu_ready),
      .op_i(vec_busy ? vec_fpu_op : head_ctrl.fpu_op), .fmt_d_i(vec_busy ? vec_fpu_fmt_d : head_ctrl.fmt_d),
      .rm_i(vec_busy ? vec_fpu_rm : fpu_rm), .aux_i(vec_busy ? vec_fpu_aux : head_ctrl.fpu_aux),
      .a_i(vec_busy ? vec_fpu_opnd[0] : opnd[0]), .b_i(vec_busy ? vec_fpu_opnd[1] : opnd[1]),
      .c_i(vec_busy ? vec_fpu_opnd[2] : opnd[2]),
      /* verilator lint_off PINCONNECTEMPTY */
      .result_o(),
      /* verilator lint_on PINCONNECTEMPTY */
      .late_o(fpu_result), .flags_o(fpu_flags),
      .strm_i(vec_fpu_strm), .strm_done_o(vec_fpu_sdone));
  if (HAS_V) begin : g_vec
    slop_ooo_vec #(.C0_BASE(C0_BASE), .C0_SIZE(C0_SIZE), .C1_BASE(C1_BASE), .C1_SIZE(C1_SIZE)) u_vec (
        .clk_i, .rst_ni, .cache_en_i, .ctrl_i(head_ctrl), .insn_i(head_insn), .imm_i(head_konst),
        .scalar_i(opnd[0]), .held_i(vec_held), .opnd_i(head_opnd), .next_i(vec_next),
        .next_ctrl_i(next_ctrl), .next_insn_i(next_insn), .next_rule_i(next_rule), .next_starts_i(head_gone),
        .illegal_o(vec_illegal), .vset_i(vec_set),
        .start_i(vec_start), .access_i(vec_access), .busy_o(vec_busy), .wait_i(vec_wait), .done_o(vec_done),
        .scalar_o(vec_scalar), .vtype_i(vtype), .vl_i(vl), .vstart_i(vstart), .vxrm_i(vxrm), .vs_i(vs),
        .fs_i(fs), .frm_i(frm), .vset_o(new_vtype_we), .vset_avl_o(new_avl), .vset_vtype_o(new_vtype), .vset_vill_i(new_vill),
        .vset_keep_o(keep_vl), .vset_max_o(max_vl), .dirty_o(vec_dirty), .vstart_we_o(vstart_we),
        .vstart_o(new_vstart), .vl_we_o(vl_we), .vl_o(new_vl), .sat_o(vec_sat), .fflags_we_o(vec_flags_we),
        .fflags_o(vec_flags),
        .fpu_req_o(vec_fpu_req), .fpu_strm_o(vec_fpu_strm), .fpu_sdone_i(vec_fpu_sdone),
        .fpu_op_o(vec_fpu_op), .fpu_fmt_d_o(vec_fpu_fmt_d), .fpu_rm_o(vec_fpu_rm),
        .fpu_opnd_o(vec_fpu_opnd), .fpu_aux_o(vec_fpu_aux), .fpu_done_i(fpu_ready),
        .fpu_result_i(fpu_result), .fpu_flags_i(fpu_flags),
        .mul_req_o(vec_mul_req), .mul_sgn_o(vec_mul_sgn), .mul_a_o(vec_mul_a), .mul_b_o(vec_mul_b),
        .mul_prod_i(vec_mul_prod),
        .access_o(vec_tell), .access_req_o(vec_req), .access_done_o(vec_over), .access_fault_o(vec_fault),
        .then_o(head_then), .then_addr_o(head_then_addr),
        .pa_ok_i(head_pa_ok), .pa_i(head_pa), .pa_allow_i(head_allow),
        .pa_fault_i(head_fault), .rsp_i(head_rsp), .rsp_data_i(side_data));
`ifndef SYNTHESIS
    assign {vrf_we, vrf_wa, vrf_wbe, vrf_wd} = {u_vec.vrf_we, u_vec.vrf_wa, u_vec.vrf_wbe, u_vec.vrf_wd};
`endif
  end else begin : g_no_vec
    // No vector unit: it never does anything, and the decoder never sends it anything.
    assign {vec_busy, vec_done, vec_illegal, vec_scalar} = '0;
    assign {new_vtype_we, new_avl, new_vtype, keep_vl, max_vl, vec_dirty, vstart_we, new_vstart, vl_we, new_vl, vec_sat,
            vec_flags_we, vec_flags} = '0;
    assign {vec_fpu_req, vec_fpu_strm, vec_fpu_op, vec_fpu_fmt_d, vec_fpu_rm, vec_fpu_opnd, vec_fpu_aux} = '0;
    assign {vec_tell, vec_req, vec_over, vec_fault, head_then, head_then_addr} = '0;
    // The multiplier always gets its own operands, so there is nothing to choose.
    assign {vec_mul_req, vec_mul_sgn, vec_mul_a, vec_mul_b} = {3'd0, slow_opnd[0], slow_opnd[1]};
`ifndef SYNTHESIS
    assign {vrf_we, vrf_wa, vrf_wbe, vrf_wd} = '0;
`endif
    // What only the unit reads.
    logic unused;
    assign unused = &{head_ctrl, head_insn, head_konst, head_opnd, next_ctrl, next_insn, next_rule, vec_next, vec_held,
                      vec_wait, vec_set, vec_start, vec_access, vtype, vl, vstart, vxrm, vs, new_vill, vec_fpu_sdone,
                      vec_mul_prod};
  end

  // ------------------------------------------------------------
  // Data cache, commit
  // ------------------------------------------------------------
  logic ev_load, ev_dmiss;
  slop_ooo_dcache #(
      .SETS(DC_SETS), .WAYS(DC_WAYS), .EARLY_PICK(1'b1),
      .WALK_PMP_STABLE(FPGA_TIMING && slop_pkg::HAS_MMU),
      .C0_BASE(C0_BASE), .C0_SIZE(C0_SIZE), .C1_BASE(C1_BASE), .C1_SIZE(C1_SIZE)
  ) u_dcache (
      .clk_i, .rst_ni, .cache_en_i,
      .ask_i(cache_ask), .keys_i(cache_keys), .page_i(cache_page), .tell_o(cache_tell),
      .put_i(store_put), .next_i(store_next), .put_ready_o(store_put_ready),
      .head_req_i(head_req), .head_early_i(head_early), .head_addr_i(head_pa), .head_op_i(head_op), .head_bytes_i(head_bytes),
      .head_data_i(head_data), .head_rsp_o(head_rsp), .head_pre_i(head_pre), .head_pre_addr_i(head_va[11:3]),
      .head_then_i(head_then), .head_then_addr_i(head_then_addr),
      .walk_req_i(walk_req), .walk_ok_i(pmp_ready[2]), .walk_allow_i(pmp_walk), .walk_lock_i(walk_lock),
      .walk_drop_i(sfence || trap || context_changes || walk_abandon), .walk_addr_i(walk_addr),
      .walk_we_i(walk_we), .walk_data_i(walk_wdata), .walk_guess_i(walk_guess), .walk_grant_o(walk_grant),
      .walk_allowed_o(walk_allowed), .walk_later_o(walk_later), .walk_rdata_o(walk_rdata), .side_data_o(side_data),
      .load_o(ev_load), .store_o, .store_addr_o, .store_bytes_o, .store_data_o, .miss_o(ev_dmiss),
      .bus_req_valid_o(dbus_req_valid_o), .bus_req_ready_i(dbus_req_ready_i),
      .bus_req_addr_o(dbus_req_addr_o), .bus_req_write_o(dbus_req_write_o),
      .bus_req_len_o(dbus_req_len_o), .bus_req_wdata_o(dbus_req_wdata_o), .bus_req_be_o(dbus_req_be_o),
      .bus_req_last_o(dbus_req_last_o), .bus_rsp_valid_i(dbus_rsp_valid_i),
      .bus_rsp_rdata_i(dbus_rsp_rdata_i), .bus_rsp_last_i(dbus_rsp_last_i));
  slop_ooo_rob u_rob (
      .clk_i, .rst_ni, .uop_i(uop),
      .report_i({head_report, store_report, load_report, alu_report}), .head_runs_i(head_runs),
      .head_next_i(head_next), .commit_o(commit), .flush_o(flush), .progress_o(progress));

  // ------------------------------------------------------------
  // Events for mhpmcounter3-10, by the numbers of slop_core
  // ------------------------------------------------------------
  // What each instruction in the window is; read when it commits, which is
  // when progress.oldest names the place of commit[0].
  typedef struct packed {
    logic muldiv, vec, fp, store, load, jump, branch;
  } kind_t;
  kind_t [WINDOW-1:0]    kind_q;
  kind_t [NUM_LANES-1:0] kind;
  logic  [WINDOW-1:0]    taken_q;             // places with an instruction
  /* verilator lint_off UNUSEDSIGNAL */ // some of its fields
  kind_t                 holds;               // the oldest one, in a cycle without a commit
  /* verilator lint_on UNUSEDSIGNAL */
  logic  [25:1]          ev_q, ev;
  logic  [25:1]          two_q, two;          // two of this kind commit in the same cycle
  logic                  fetch_waits, fetch_waits_q;
  always_ff @(posedge clk_i)
    for (int l = 0; l < int'(NUM_LANES); l++)
      if (uop[l].d.valid)
        kind_q[uop[l].rob[ROB_W-1:0]] <= '{
            muldiv: ctrl_q[l].muldiv, vec: ctrl_q[l].vec, fp: ctrl_q[l].fp_op && !ctrl_q[l].vec,
            store: ctrl_q[l].mem_write && !ctrl_q[l].mem_read && !ctrl_q[l].vec,
            load: ctrl_q[l].mem_read && !ctrl_q[l].mem_write && !ctrl_q[l].lr && !ctrl_q[l].vec,
            jump: ctrl_q[l].jal || ctrl_q[l].jalr, branch: ctrl_q[l].branch};
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) taken_q <= '0;
    else if (flush.valid) taken_q <= '0;
    else
      for (int l = 0; l < int'(NUM_LANES); l++) begin
        if (commit[l].valid) taken_q[ROB_W'(progress.oldest[ROB_W-1:0] + ROB_W'(l))] <= 1'b0;
        if (uop[l].d.valid) taken_q[uop[l].rob[ROB_W-1:0]] <= 1'b1;
      end
  assign holds = (taken_q[progress.oldest[ROB_W-1:0]] && !commit[0].valid) ?
                 kind_q[progress.oldest[ROB_W-1:0]] : '0;
  assign fetch_waits = !fetch_xlate && !fetch_mmu_fault;
  /* verilator lint_off UNUSEDSIGNAL */ // a multiply or divide is no event
  function automatic logic [25:1] by_kind(input kind_t k);
    by_kind = '0;
    by_kind[1] = k.branch;
    by_kind[3] = k.jump;
    by_kind[5] = k.load;
    by_kind[6] = k.store;
    by_kind[7] = k.fp;
    by_kind[8] = k.vec;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
    ev = '0;
    two = '0;                                 // a third lane needs a third value here
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      kind[l] = commit[l].valid ? kind_q[ROB_W'(progress.oldest[ROB_W-1:0] + ROB_W'(l))] : '0;
      two |= ev & by_kind(kind[l]);
      ev |= by_kind(kind[l]);
    end
    ev[2] = flush.valid && !flush.steer && kind[0].branch;  // wrong guesses
    ev[4] = flush.valid && !flush.steer && kind[0].jump;
    ev[9] = commit[NUM_LANES-1].valid;
    ev[10] = fetch_stall;
    ev[11] = head_access;
    ev[12] = holds.load;
    ev[13] = holds.muldiv;
    ev[14] = holds.fp;
    ev[15] = holds.vec;
    ev[16] = ireq_valid_o && ireq_ready_i;
    ev[18] = ev_load;
    ev[19] = store_o;
    ev[21] = fetch_waits && !fetch_waits_q;
    ev[22] = data_miss;
    ev[23] = trap && !trap_cause[63];
    ev[24] = trap && trap_cause[63];
    ev[25] = tlb2_hit;
    // 17 and 20, cache misses, come registered from the caches.
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      ev_q          <= '0;
      two_q         <= '0;
      fetch_waits_q <= 1'b0;
    end else begin
      ev_q          <= ev;
      two_q         <= two;
      fetch_waits_q <= fetch_waits;
    end
  assign events = {ev_q, 1'b0} | (26'(ev_imiss_i) << 17) | (26'(ev_dmiss) << 20);

`ifndef SYNTHESIS
  logic chk_live_q, chk_bare;
  assign chk_bare = (satp[63:60] != 4'd8) || (data_priv == 2'b11);
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) chk_live_q <= 1'b1;
    else if (chk_live_q) begin
      if (!slop_pkg::HAS_MMU && data_on && data_xlate && data_pa != data_va)
        $error("slop_ooo_core: bare data address %h instead of %h", data_pa, data_va);
      // Loads and stores, and the instructions of the head that they wait for.
      if (search.valid && !flush.valid && u_head.chk_waits(search.rob, search.is_store))
        $error("slop_ooo_core: a load or store does not wait for the head");
      // What the table of pages says is what the PMP says now, and where nothing is translated,
      // the address itself.
      if (head_access && head_pa_ok) begin
        if (head_allow != (u_csr.pmp_check(head_pa, {1'b0, head_write}, data_priv, head_wide) &&
                           !(chk_bare && (|head_va[63:56]))))
          $error("slop_ooo_core: the table of pages differs from the PMP at %h", head_pa);
        if (chk_bare && (head_pa[55:0] != head_va[55:0]))
          $error("slop_ooo_core: %h is translated to %h", head_va, head_pa);
      end
      // slop_csr does not look at this any more (WR_LEGAL).
      if (csr_we && csr_bad) $error("slop_ooo_core: a write of CSR %h, but it is illegal now", csr_addr);
    end

  // An atomic that starts before all older stores are written.
  logic chk_atomic_live_q;
  initial chk_atomic_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) chk_atomic_live_q <= 1'b1;
    else if (chk_atomic_live_q && head_req && head_early)
      for (int i = 0; i < int'(NUM_STORES); i++)
        if (u_sq.known_q[i] && (u_sq.offset_q[i] == head_pa[11:3]) &&
            ((u_sq.lap_q[i] == u_head.run_q.store[STORE_W]) == (i < int'(u_head.run_q.store[STORE_W-1:0]))))
          $error("slop_ooo_core: an atomic reaches memory before an older store of the same bytes");

  // ------------------------------------------------------------
  // Commit trace (simulation only), the same as that of slop_core
  // ------------------------------------------------------------
  // +slop_trace=<file>: one line for each instruction that retires and for
  // each trap (docs/VERIFICATION.md). What commit_t does not say is noted for
  // each place in the window on the way. Written one cycle after the commit:
  // only then slop_csr shows what a CSR written in the last cycle has become.
  int tr_fd;
  initial begin
    tr_fd = 0;
`ifdef SLOP_COMMIT_TRACE
    begin
      string path;
      if ($value$plusargs("slop_trace=%s", path)) begin
        tr_fd = $fopen(path, "w");
        if (tr_fd == 0) $error("slop_ooo_core: cannot open trace file %s", path);
      end
    end
`endif
  end
  final if (tr_fd != 0) $fclose(tr_fd);

  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] raw;                        // as in memory
    logic        half;
    logic [1:0]  priv;
    logic        writes;
    logic [4:0]  rd;
    reg_t        dst;
    logic        stores;                     // it wrote memory:
    logic [63:0] va, data;
    logic [1:0]  size;
    logic        csr;                        // it wrote a CSR:
    logic [11:0] csr_no;
    logic [63:0] csr_value;                  // and this is read back
    logic        vec;                        // see tr_vecs
  } tr_t;
  tr_t         tr       [WINDOW];
  logic [63:0] tr_reg   [2 << REG_W];        // physical registers, {fp, tag}
  logic [63:0] tr_vec   [256];               // vector registers, 8 words each,
  logic [31:0] tr_vec_rows;                  // those that the instruction at the head has written,
  string       tr_vecs  [WINDOW];            // and what it says about them at its commit
  logic [32:0] tr_raw   [$];                 // {half, raw} of what decode has, in program order
  logic [NUM_LANES-1:0][32:0] tr_raw_q;      // the same, beside uop
  logic [ROB_W-1:0] tr_store_at [NUM_STORES];  // whose place in the store queue it is
  logic        tr_live_q, tr_data_q, tr_csr_q, tr_trap_q;
  logic [STORE_W-1:0] tr_data_at_q;
  logic [ROB_W-1:0]   tr_csr_at_q, tr_first_q;
  logic [NUM_LANES-1:0] tr_commit_q;
  logic [1:0]  tr_trap_priv_q;
  logic [63:0] tr_trap_pc_q, tr_trap_cause_q, tr_trap_tval_q, tr_cycle_q;
  initial begin
    tr_live_q = 1'b0;
    tr_vec_rows = '0;
    for (int i = 0; i < 256; i++) tr_vec[i] = '0;
  end
  /* verilator lint_off BLKSEQ */            // in one process, in this order
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      tr_live_q  <= 1'b1;
      tr_cycle_q <= '0;
      {tr_data_q, tr_csr_q, tr_trap_q, tr_commit_q} <= '0;
      tr_raw.delete();
    end else if (tr_live_q) begin
      tr_cycle_q <= tr_cycle_q + 64'd1;
      // The cycle after a commit
      if (tr_csr_q) begin
        tr[tr_csr_at_q].csr = 1'b1;
        tr[tr_csr_at_q].csr_no = u_csr.trace_waddr_q;
        tr[tr_csr_at_q].csr_value = u_csr.trace_wval;
      end
      if (tr_fd != 0) begin
        for (int l = 0; l < int'(NUM_LANES); l++)
          if (tr_commit_q[l]) begin
            automatic tr_t t = tr[ROB_W'(tr_first_q + ROB_W'(l))];
            if (t.half) $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, t.priv, t.pc, t.raw[15:0]);
            else        $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, t.priv, t.pc, t.raw);
            if (t.writes)
              $fwrite(tr_fd, " %s%0d=%h", t.dst.fp ? "f" : "x", t.rd, tr_reg[{t.dst.fp, t.dst.tag}]);
            if (t.csr) $fwrite(tr_fd, " c%h=%h", t.csr_no, t.csr_value);
            if (t.stores) $fwrite(tr_fd, " m%h:%0d=%h", t.va, 4'd1 << t.size, t.data);
            if (t.vec) $fwrite(tr_fd, "%s", tr_vecs[ROB_W'(tr_first_q + ROB_W'(l))]);
            $fwrite(tr_fd, "\n");
          end
        if (tr_trap_q)
          $fwrite(tr_fd, "E %0d %0d %h %h %h\n", tr_cycle_q, tr_trap_priv_q, tr_trap_pc_q,
                  tr_trap_cause_q, tr_trap_tval_q);
      end
      for (int l = 0; l < int'(NUM_LANES); l++) tr_commit_q[l] <= commit[l].valid;
      tr_first_q      <= progress.oldest[ROB_W-1:0];
      tr_csr_q        <= csr_we && !csr_illegal;
      tr_csr_at_q     <= head_runs.rob[ROB_W-1:0];
      tr_trap_q       <= trap;
      tr_trap_priv_q  <= priv;
      tr_trap_pc_q    <= trap_pc;
      tr_trap_cause_q <= trap_cause;
      tr_trap_tval_q  <= trap_tval;

      // Results
      for (int l = 0; l < int'(NUM_LANES); l++)
        if (alu_write[l].valid) tr_reg[{1'b0, alu_write[l].tag}] = alu_write[l].data;
      if (load_write.valid) tr_reg[{load_write.fp, load_write.tag}] = load_write.data;
      if (fpu_done && (fpu_flags != '0)) begin
        tr[head_runs.rob[ROB_W-1:0]].csr = 1'b1;
        tr[head_runs.rob[ROB_W-1:0]].csr_no = 12'h001;
        tr[head_runs.rob[ROB_W-1:0]].csr_value = {59'd0, u_csr.fflags_q | fpu_flags};
      end
      // Vectors: the whole registers it has written, when it is over. The
      // next one may write them again before this one commits.
      if (vec_flags_we && (vec_flags != '0)) begin
        tr[head_runs.rob[ROB_W-1:0]].csr = 1'b1;
        tr[head_runs.rob[ROB_W-1:0]].csr_no = 12'h001;
        tr[head_runs.rob[ROB_W-1:0]].csr_value = {59'd0, u_csr.fflags_q | vec_flags};
      end
      if (vrf_we) begin
        for (int b = 0; b < 8; b++)
          if (vrf_wbe[b]) tr_vec[vrf_wa][8*b +: 8] = vrf_wd[8*b +: 8];
        tr_vec_rows[vrf_wa[7:3]] = 1'b1;
      end
      if (vec_done || (vec_access && vec_over)) begin
        tr_vecs[head_runs.rob[ROB_W-1:0]] = "";
        if (tr_fd != 0)
          for (int r = 0; r < 32; r++)
            if (tr_vec_rows[r])
              tr_vecs[head_runs.rob[ROB_W-1:0]] = $sformatf("%s v%0d=%h%h%h%h%h%h%h%h",
                  tr_vecs[head_runs.rob[ROB_W-1:0]], r, tr_vec[8*r+7], tr_vec[8*r+6], tr_vec[8*r+5],
                  tr_vec[8*r+4], tr_vec[8*r+3], tr_vec[8*r+2], tr_vec[8*r+1], tr_vec[8*r]);
      end
      if (vec_done || (vec_access && (vec_over || vec_fault))) tr_vec_rows = '0;
      // Stores: of the head, and of the window by their place in the store queue
      if (head_rsp && (head_op == DOP_STORE) && !vec_access) begin
        tr[head_runs.rob[ROB_W-1:0]].stores = 1'b1;
        tr[head_runs.rob[ROB_W-1:0]].va = head_va;
        tr[head_runs.rob[ROB_W-1:0]].data = u_head.store_data;
        tr[head_runs.rob[ROB_W-1:0]].size = u_head.c.funct3[1:0];
      end
      if (search.valid && search.is_store) begin
        tr[search.rob[ROB_W-1:0]].stores = 1'b1;
        tr[search.rob[ROB_W-1:0]].va = u_mem.addr_q;
        tr[search.rob[ROB_W-1:0]].size = u_mem.m1_q.funct3[1:0];
      end
      if (tr_data_q) tr[tr_store_at[tr_data_at_q]].data = opnd[1];
      tr_data_q    <= data_came.valid && !flush.valid;
      tr_data_at_q <= data_came.store[STORE_W-1:0];

      // From rename into the window
      for (int l = 0; l < int'(NUM_LANES); l++)
        if (uop[l].d.valid) begin
          tr[uop[l].rob[ROB_W-1:0]] = '{
              pc: uop[l].d.pc, raw: tr_raw_q[l][31:0], half: tr_raw_q[l][32], priv: priv,
              writes: uop[l].d.writes, rd: uop[l].d.rd, dst: uop[l].dst,
              vec: ctrl_q[l].vec && !ctrl_q[l].vset, default: '0};
          if (uop[l].d.unit == U_STORE)
            tr_store_at[uop[l].store[STORE_W-1:0]] = uop[l].rob[ROB_W-1:0];
        end
      // Into decode and out of it
      for (int l = 0; l < int'(NUM_LANES); l++)
        if (take[l]) tr_raw_q[l] <= tr_raw.pop_front();
      if (take_back)
        for (int l = 0; l < $countones(u_decode.in_v_q); l++) void'(tr_raw.pop_back());
      if (flush.valid ? flush.steer : (resolve.valid && resolve.redirect))
        tr_raw.delete();
      else
        for (int l = 0; l < 2; l++)
          if ((l == 0) ? give1 : give2)
            tr_raw.push_back({fetched[l].rvc, fetched[l].rvc ? {16'd0, fetched[l].parcel} : fetched[l].instr});
    end
  /* verilator lint_on BLKSEQ */
`endif
endmodule
`default_nettype wire
