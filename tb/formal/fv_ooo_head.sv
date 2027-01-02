// Start of the oldest instruction in the head queue (#192, #193). Reset
// for one cycle. All other inputs are free, including the answers of the
// ROB, memory queues, FPU and vector unit. Check how the head uses these
// answers. The units producing them and the allocation of free places
// by rename have their own contracts.
`default_nettype none
module fv_ooo_head import slop_ooo_pkg::*; (
    input wire                                clk_i,
    input wire flush_t                        flush_i,
    input wire uop_t [NUM_LANES-1:0]          uop_i,
    input wire slop_pkg::ctrl_t [NUM_LANES-1:0] ctrl_i,
    input wire wait_t [NUM_LANES-1:0][2:0]    wait_i,
    input wire places_t                       places_i,
    input wire won_t                          won_i,
    input wire wake_t                         wake_i,
    input wire progress_t                     progress_i,
    input wire mem_left_t                     left_i,
    input wire [1:0][63:0]                    opnd_i,
    input wire                                book_taken_i,
    input wire                                none_before_i,
    input wire [63:0]                         csr_rdata_i,
    input wire [63:0]                         csr_rmw_rdata_i,
    input wire [63:0]                         mstatus_i,
    input wire                                csr_illegal_i,
    input wire                                sys_illegal_i,
    input wire [63:0]                         ret_pc_i,
    input wire [1:0]                          priv_i,
    input wire                                irq_i,
    input wire                                irq_pend_i,
    input wire [63:0]                         irq_cause_i,
    input wire [63:0]                         trap_target_i,
    input wire                                trap_halt_i,
    input wire                                pa_ok_i,
    input wire [63:0]                         pa_i,
    input wire                                pa_fault_i,
    input wire                                pa_fault_page_i,
    input wire                                pa_allow_i,
    input wire                                pte_written_i,
    input wire                                pa_cached_i,
    input wire                                rsp_i,
    input wire [63:0]                         rsp_data_i,
    input wire store_put_t                    put_i,
    input wire                                put_ready_i,
    input wire                                fpu_done_i,
    input wire [63:0]                         fpu_result_i,
    input wire [2:0]                          frm_i,
    input wire                                vec_illegal_i,
    input wire                                vec_done_i,
    input wire [63:0]                         vec_scalar_i,
    input wire [63:0]                         vec_vl_i,
    input wire vec_access_t                   vec_access_i,
    input wire                                vec_req_i,
    input wire                                vec_over_i,
    input wire                                vec_fault_i
);
  logic live = 1'b0;
  always_ff @(posedge clk_i) live <= 1'b1;
  logic gone;
  before_t query;
  slop_ooo_head dut (
      .clk_i, .rst_ni(live), .flush_i, .uop_i, .ctrl_i, .wait_i, .places_i, .won_i, .wake_i,
      .progress_i, .left_i, .opnd_i, .book_taken_i, .none_before_i, .csr_rdata_i, .csr_rmw_rdata_i,
      .mstatus_i, .csr_illegal_i, .sys_illegal_i, .ret_pc_i, .priv_i, .irq_i, .irq_pend_i,
      .irq_cause_i, .trap_target_i, .trap_halt_i, .pa_ok_i, .pa_i, .pa_fault_i, .pa_fault_page_i,
      .pa_allow_i, .pte_written_i, .pa_cached_i, .rsp_i, .rsp_data_i, .put_i, .put_ready_i,
      .fpu_done_i, .fpu_result_i, .frm_i, .vec_illegal_i, .vec_done_i, .vec_scalar_i,
      .vec_vl_i, .vec_access_i, .vec_req_i, .vec_over_i, .vec_fault_i,
      .gone_o(gone), .before_o(query),
      .pause_o(), .go_o(), .book_o(), .book_bet_o(), .result_ok_o(), .result_o(), .runs_o(),
      .over_o(), .hold_o(), .lock_o(), .report_o(), .next_o(), .csr_addr_o(), .csr_intent_o(),
      .csr_we_o(), .csr_wdata_o(), .sys_op_o(), .ret_o(), .trap_o(), .trap_cause_o(), .trap_pc_o(),
      .trap_tval_o(), .trap_halted_o(), .sfence_o(), .sfence_one_o(), .sfence_va_o(), .context_o(),
      .access_o(), .access_soon_o(), .va_o(), .write_o(), .wide_o(), .early_o(), .req_o(), .req_op_o(),
      .req_bytes_o(), .req_data_o(), .pre_o(), .fpu_req_o(), .fpu_ack_o(), .ctrl_o(), .fpu_rm_o(),
      .insn_o(), .konst_o(), .opnd_o(), .vec_set_o(), .vec_start_o(), .vec_held_o(), .vec_wait_o(),
      .vec_access_o(), .vec_next_o(), .next_ctrl_o(), .next_insn_o(), .next_rule_o(), .clean_o(), .inval_o());

  // State encodings of slop_ooo_head. Slang cannot import local enums.
  localparam logic [3:0] IDLE = 0, EXEC = 4, MEM = 5, FPU = 6, VEC = 7, VLS = 8,
                         TRAP = 9, BOOK = 10, FAIL = 14;
  localparam logic [1:0] NOT_YET = 0, KEPT = 3;
  typedef logic [$clog2(HEADQ)-1:0] slot_t;

  // Remember the ordering fields of each instruction as it arrives,
  // in lane order. Track the last occupant even for arbitrary input
  // streams that write an occupied place.
  typedef struct packed {
    rob_t            rob;
    store_t          store;
    slop_pkg::ctrl_t c;
    logic            stop, atomic, orders, status, stores;
  } entry_t;
  entry_t [HEADQ-1:0] queue;
  logic [HEADQ-1:0] used;
  slot_t at, tail;
  logic replaced_q, overflow_q;
  always_ff @(posedge clk_i) begin
    automatic slot_t p = tail;
    replaced_q <= 1'b0;
    if (!live || flush_i.valid)
      {used, at, tail, overflow_q} <= '0;
    else begin
      if (gone) begin
        used[at] <= 1'b0;
        at <= at + 1'b1;
      end
      for (int l = 0; l < int'(NUM_LANES); l++) begin
        automatic dec_t d = uop_i[l].d;
        automatic slop_pkg::ctrl_t ctrl = ctrl_i[l];
        automatic logic halted = d.unit == U_STOP;
        if (d.valid && (halted || d.unit == U_HEAD)) begin
          if (p == at) replaced_q <= 1'b1;
          if (used[p]) overflow_q <= 1'b1;
          used[p] <= 1'b1;
          queue[p] <= '{rob: uop_i[l].rob, store: uop_i[l].store, stop: halted,
                       c: (!ctrl.valid || (halted && d.op[1:0] != STOP_INSN)) ? '0 : ctrl,
                       atomic: ctrl.sc || ctrl.lr || ctrl.amo,
                       orders: !halted && d.insn[6:0] == 7'h0f,
                       status: !halted && ctrl.csr && d.konst[7:0] == 0,
                       stores: d.bars && d.insn[6]};
          p++;
        end
      end
      tail <= p;
    end
  end
  wire rob_t rob = queue[at].rob;
  wire store_t store = queue[at].store;
  wire slop_pkg::ctrl_t c = queue[at].c;
  wire stop = queue[at].stop;
  wire memory = c.mem_read || c.mem_write || queue[at].orders;
  wire kept = dut.ahead_q == KEPT;

  // Age by modular subtraction, including a change of lap.
  function automatic logic older(input rob_t other, input rob_t here);
    rob_t difference;
    difference = other - here;
    return difference[ROB_W];
  endfunction
  wire oldest = progress_i.oldest == rob;
  wire unsafe = progress_i.any_other && older(progress_i.other, rob);
  wire loads = left_i.load && older(left_i.load_rob, rob);
  wire stores = left_i.store != store;

  // An atomic may pass unrelated stores only after holding its address
  // for a complete query cycle. The store queue checks eight-byte words.
  logic asked_q;
  before_t last_query;
  always_ff @(posedge clk_i) begin
    asked_q <= live && kept && !gone;
    last_query <= query;
  end
  wire disjoint = queue[at].atomic && kept && asked_q && none_before_i;
  wire [63:0] mask = dut.ahead_opnd_q[0];
  wire touches_mode = (|mask[19:17]) || (|mask[12:11]);  // MXR, SUM, MPRV, MPP
  wire mode = queue[at].stores && (!kept || !c.funct3[1] || touches_mode);
  wire dirty = (mstatus_i[14] ^ mstatus_i[13]) || (mstatus_i[10] ^ mstatus_i[9]);

  // Blockers at the issue point. STOP is oldest and has drained all
  // stores. Other instructions may pass older work that cannot fail.
  logic block_issue;
  always_comb begin
    block_issue = flush_i.valid || !used[at];
    if (stop)
      block_issue |= !oldest || stores;
    else begin
      block_issue |= unsafe || (queue[at].status && dirty && !oldest);
      if (memory) block_issue |= loads || (stores && !disjoint);
      if (mode) block_issue |= loads;
    end
    if (dut.fpu_left_q) block_issue |= c.csr || c.sc;
    if (!dut.whole_q || (dut.ahead_q == NOT_YET))
      for (int s = 0; s < 3; s++) begin
        block_issue |= (dut.need_q[at][s].place & won_i) != dut.need_q[at][s].place;
        if (dut.need_q[at][s].load && !dut.bet_q[at][s])
          block_issue |= !dut.m2_q[at][s] || !wake_i.sure;
      end
  end

  // In which last cycles can another instruction take over? The FPU
  // deadline is three cycles after booking, even for an early answer.
  wire redirect = dut.wrote_q && (dut.run_q.atomic || !dut.run_q.bars);
  logic available;
  always_comb
    case (dut.state_q)
      IDLE: available = 1'b1;
      FPU:  available = dut.has_q[2] && dut.fpu_has_q[2];
      BOOK: available = !book_taken_i && !redirect &&
                        (!dut.run_q.c.csr || (!dut.steers_q && !dut.looks_q));
      VEC:  available = vec_done_i && !dut.run_q.writes;
      VLS:  available = slop_pkg::HAS_V && !vec_illegal_i && vec_over_i && !redirect;
      EXEC: available = dut.run_q.c.vset && c.vec && !vec_illegal_i &&
                        (!dut.run_q.writes || (!book_taken_i && (!dut.run_q.c.vec || (dut.has_q == 0))));
      default:  available = 1'b0;
    endcase

  // Reference the actual answer and booking history. The early decision
  // must give the same state, even for an SC with no memory response.
  logic was_mem;
  logic [3:0] after_mem;
  always_ff @(posedge clk_i) begin
    was_mem <= live && (dut.state_q == MEM);
    after_mem <= dut.traps ? TRAP : !dut.done ? MEM :
                 (dut.run_q.writes && !dut.given) ? BOOK : (dut.fence_i || redirect) ? FAIL : IDLE;
  end

  // Check the handoff, including the instruction that starts while a
  // previous result is still on its way through the load pipe.
  logic started_q;
  entry_t accepted_q;
  always_ff @(posedge clk_i) begin
    started_q <= live && gone;
    accepted_q <= queue[at];
  end
  for (genvar i = 0; i < HEADQ; i++) begin : g_entry
    always_comb if (live && used[i])
      a_entry: assert (queue[i] == {dut.item_q[i].rob, dut.item_q[i].store, dut.item_q[i].c,
                                  dut.item_q[i].stop, dut.item_q[i].atomic, dut.item_q[i].orders,
                                  dut.item_q[i].status, dut.item_q[i].stores});
  end
  always_comb if (live) begin
    if (was_mem)
      a_reply: assert (dut.state_q == after_mem);
    a_start: assert (gone == (available && !block_issue));
    a_query: assert (!used[at] || !kept || (query.store == store && query.offset == mask[11:3]));
    // If the waiting entry stayed in place, the answer permitting an
    // early start must concern this store boundary and this same word.
    if (gone && !stop && memory && stores && !replaced_q)
      a_fresh: assert (query == last_query);
    a_queue: assert (used == dut.valid_q && at == dut.take_q && tail == dut.put_q);
    if (started_q)
      a_run: assert (accepted_q == {dut.run_q.rob, dut.run_q.store, dut.run_q.c, dut.run_q.stop,
                                   dut.run_q.atomic, dut.run_q.orders, dut.run_q.status, dut.run_q.stores});
  end

  // Require witnesses without overwriting a live place since the last flush.
  always_comb if (live && !overflow_q) begin
    if (dut.done && !dut.traps && dut.run_q.writes && dut.run_q.atomic) begin
      c_sc_fail: cover (dut.c.sc && !dut.c.amo && !rsp_i && dut.given);
      c_lr_late: cover (dut.c.lr && !dut.c.amo && !dut.c.sc && rsp_i && !dut.given);
      c_amo_end: cover (dut.c.amo && !dut.c.sc && dut.writing && rsp_i && dut.given_q);
    end
    c_stop:     cover (gone && stop && c.sfence);
    c_fence:    cover (gone && queue[at].orders && !oldest && !loads && !stores);
    c_full:     cover (gone && (&used));
    c_fpu:      cover (gone && !stop && c.fp_op && !oldest);
    c_earlier:  cover (used[at] && !stop && unsafe && available && !flush_i.valid && !gone);
    c_store:    cover (used[at] && stop && oldest && stores && !flush_i.valid && !gone);
    c_load:     cover (used[at] && !stop && c.amo && loads && !stores && !flush_i.valid && !gone);
    c_early:    cover (gone && !stop && c.amo && c.mem_read && c.mem_write && stores && !replaced_q);
    c_status:   cover (gone && !stop && queue[at].status && queue[at].stores && loads && !mode);
    c_dirty:    cover (used[at] && !stop && queue[at].status && dirty && !oldest && !unsafe &&
                       available && !flush_i.valid && !gone);
    c_lap:      cover (gone && !stop && progress_i.any_other && (progress_i.other[ROB_W] != rob[ROB_W]));
    c_book:     cover (gone && (dut.state_q == BOOK));
    c_last_fp:  cover (gone && (dut.state_q == FPU) && fpu_done_i && c.fp_op);
    c_last_vec: cover (gone && (dut.state_q == VEC) && c.vec);
    c_last_vls: cover (gone && (dut.state_q == VLS) && !vec_fault_i && c.vec);
    c_vset:     cover (gone && (dut.state_q == EXEC) && dut.run_q.c.vset && dut.run_q.c.vec && c.vec);
    c_flush:    cover (flush_i.valid && used[at] && !gone);
  end
endmodule
`default_nettype wire
