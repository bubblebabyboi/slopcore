// The head of the out-of-order core (#188, #192; docs/OOO_DESIGN.md, "A window
// and a head"): all that must not be undone runs here, one instruction at a
// time and in program order. CSRs, xRET, WFI, SFENCE.VMA, FENCE.I, traps and
// interrupts; atomics; FP arithmetic; vectors; loads and stores that the load
// pipe cannot do, or that slower_t sends here.
//
//   Q      uop_i     go into the queue
//   S      pause_o   the oldest one starts when it has its operands and when
//                    nothing older can fail. A stop instruction waits until it
//                    is the oldest one of all, and so does one that reads FS and VS while
//                    older ones may make them Dirty. What reads or writes memory, or
//                    orders it, waits until all older loads have their data and
//                    all older stores are in the cache. An atomic that knows its
//                    address waits only for the stores of the same 8 bytes: before_o.
//                    Then a page walk and a device still wait for all of them
//   G, X   go_o      reads its operands; the address
//   EXEC             all but memory accesses and FP arithmetic is done here
//   MEM    req_o     translation, PMP, and the data port, twice for an AMO
//   FPU    fpu_req_o from X on, until the result is there. Nothing older can fail,
//                    so its flags are final, too
//   VEC    vec_start_o in X: the vector unit works, until vec_done_i
//   VLS    vec_access_o: the elements of a vector load or store, one access after
//                    the other, on the way of MEM
//   HELD   X again for a vector instruction that has read its operands ahead:
//                    while it was the oldest one in the queue. A load or store
//                    goes to VLS at once, but behind a vset*. Without a vector unit
//                    (slop_pkg::HAS_V) nothing gets into VEC, VLS and HELD
//   BOOK   book_o    a result goes through the load pipe. That reads it four
//                    cycles later, so the FPU books before it is done. So does an
//                    atomic: if the result is not there in time, it was a lost bet of the
//                    load pipe, and BOOK comes after all
//   LOOK             a CSR instruction may have made an interrupt possible that already
//                    waits. That has to come before the next instruction, so all younger
//                    ones are removed. irq_i knows two cycles after EXEC: BOOK or WAIT
//   FAIL             a trap, or whatever makes all younger ones wrong, has been
//                    reported, and waits for the flush
//
// What changes how fetch or a load finds its memory (privilege, satp, PMP,
// the TLB), FS and VS change in the cycle of the flush, in which fetch goes
// somewhere else. SUM, MXR, MPRV and MPP change when all older loads and stores have
// been translated, and no younger one has: hold_o. So no instruction ever meets half of a
// change.
`default_nettype none
module slop_ooo_head
  import slop_ooo_pkg::*, slop_vec_pkg::vrule_t, slop_pkg::HAS_V;
(
    input  wire                                 clk_i,
    input  wire                                 rst_ni,
    /* verilator lint_off UNUSEDSIGNAL */       // not every field is for this block
    input  wire flush_t                         flush_i,
    // Q
    input  wire uop_t            [NUM_LANES-1:0] uop_i,
    input  wire slop_pkg::ctrl_t [NUM_LANES-1:0] ctrl_i,       // of slop_decoder, for uop_i
    input  wire wait_t           [NUM_LANES-1:0][2:0] wait_i,
    // S
    input  wire places_t                        places_i,
    input  wire won_t                           won_i,
    input  wire wake_t                          wake_i,
    input  wire progress_t                      progress_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire mem_left_t                      left_i,
    output pause_t                              pause_o,
    output wire                                 gone_o,        // one leaves the queue, its place is free
    // G
    output head_go_t                            go_o,
    // X
    input  wire          [1:0][63:0]            opnd_i,        // the FPU takes its operands itself
    // Results: the slot of a load, if the slow units do not want it
    output book_t                               book_o,
    output wire                                 book_bet_o,    // with book_o: it may not be there in time,
    output wire                                 result_ok_o,   // and in M2: it is
    input  wire                                 book_taken_i,  // by a slow unit
    output wire               [63:0]            result_o,
    // Reorder buffer and rename
    output head_runs_t                          runs_o,
    output head_runs_t                          over_o,        // its access is over
    output hold_t                               hold_o,        // which loads have to wait
    output lock_t               [NUM_LOCKS-1:0] lock_o,
    output before_t                             before_o,      // is an older store of these bytes left?
    input  wire                                 none_before_i, // one cycle later: no
    output report_t                             report_o,
    output head_next_t                          next_o,
    // CSR unit
    output wire               [11:0]            csr_addr_o,
    input  wire               [63:0]            csr_rdata_i,
    input  wire               [63:0]            csr_rmw_rdata_i,
    input  wire               [63:0]            mstatus_i,
    input  wire                                 csr_illegal_i,
    output wire                                 csr_intent_o,  // it writes, if it does not trap
    output wire                                 csr_we_o,
    output logic              [63:0]            csr_wdata_o,
    output wire                [2:0]            sys_op_o,      // of slop_csr
    input  wire                                 sys_illegal_i,
    output wire                                 ret_o,         // an xRET takes effect
    input  wire               [63:0]            ret_pc_i,
    input  wire                [1:0]            priv_i,
    input  wire                                 irq_i,
    input  wire                                 irq_pend_i,    // one is pending and enabled in mie
    input  wire               [63:0]            irq_cause_i,
    // Traps
    output wire                                 trap_o,        // it takes effect
    output wire               [63:0]            trap_cause_o,
    output wire               [63:0]            trap_pc_o,
    output wire               [63:0]            trap_tval_o,
    input  wire               [63:0]            trap_target_i,
    input  wire                                 trap_halt_i,   // stop for ever at the first trap,
    output wire                                 trap_halted_o, // which is here
    // Translation and PMP
    output wire                                 sfence_o,      // an SFENCE.VMA takes effect,
    output wire                                 sfence_one_o,  // only for this address
    output wire               [63:0]            sfence_va_o,
    output wire                                 context_o,     // a CSR that a page walk depends on changes
    output wire                                 access_o,      // an access waits for its translation or is going on
    output wire                                 access_soon_o, // or will, in the next cycle
    output wire               [63:0]            va_o,
    output wire                                 write_o,
    output wire                                 wide_o,        // 8 bytes
    input  wire                                 pa_ok_i,       // translated, and the PMP has its verdict
    input  wire               [63:0]            pa_i,
    input  wire                                 pa_fault_i,    // the translation failed:
    input  wire                                 pa_fault_page_i, // with a page fault, not an access fault
    input  wire                                 pa_allow_i,    // the PMP allows it
    input  wire                                 pte_written_i, // the walk for this access writes a PTE
    input  wire                                 pa_cached_i,   // no device
    output wire                                 early_o,       // older stores may be left: no page walk now
    // Data port. The request stays until its answer
    output wire                                 req_o,
    output wire                [1:0]            req_op_o,      // of slop_cache_pkg
    output logic               [7:0]            req_bytes_o,
    output logic              [63:0]            req_data_o,
    input  wire                                 rsp_i,
    input  wire               [63:0]            rsp_data_i,
    output wire                                 pre_o,         // there may be one in the next cycle, to va_o
    // A store of the window goes to the cache: it may end a reservation
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire store_put_t                     put_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire                                 put_ready_i,
    // FPU: the request stays until done, the operands are there in its first cycle
    output wire                                 fpu_req_o,
    output wire                                 fpu_ack_o,     // not in the first cycle
    output slop_pkg::ctrl_t                     ctrl_o,        // of the instruction that runs, also for vectors
    output wire                [2:0]            fpu_rm_o,
    input  wire                                 fpu_done_i,
    input  wire               [63:0]            fpu_result_i,  // from the cycle after fpu_done_i on
    input  wire                [2:0]            frm_i,
    // Vectors (slop_ooo_vec)
    output wire               [31:0]            insn_o,        // the instruction that runs,
    output wire               [63:0]            konst_o,
    output wire          [1:0][63:0]            opnd_o,        // and its operands, from the cycle after X on
    output wire                                 vec_set_o,     // vset*
    output wire                                 vec_start_o,   // arithmetic: takes its scalar operand in X,
    output wire                                 vec_held_o,    // from opnd_o, not from the registers
    output wire                                 vec_wait_o,    // arithmetic: stay in the last cycle
    output wire                                 vec_access_o,  // load or store, until it is over
    output wire                                 vec_next_o,    // only the next one can start now:
    output slop_pkg::ctrl_t                     next_ctrl_o,
    output wire               [31:0]            next_insn_o,
    output vrule_t                              next_rule_o,   // which vtype it may have
    input  wire                                 vec_illegal_i, // the one that runs
    input  wire                                 vec_done_i,    // arithmetic
    input  wire               [63:0]            vec_scalar_i,
    input  wire               [63:0]            vec_vl_i,      // the result of vset*
    input  wire vec_access_t                    vec_access_i,  // see there for these four
    input  wire                                 vec_req_i,
    input  wire                                 vec_over_i,
    input  wire                                 vec_fault_i,
    // FENCE.I
    output wire                                 clean_o,       // no fetches: the cache writes everything back
    output wire                                 inval_o        // now it has
);
  import slop_cache_pkg::DOP_LOAD, slop_cache_pkg::DOP_STORE, slop_cache_pkg::DOP_CLEAN;
  localparam int unsigned AT_W = $clog2(HEADQ);
  typedef logic [AT_W-1:0] at_t;

  // What the head knows about an instruction.
  typedef struct packed {
    logic            stop;            // U_STOP
    logic [1:0]      what;            // stop_e
    logic            orders;          // a FENCE that orders
    logic            atomic;          // AMO, LR, SC
    logic            bars;            // younger loads wait for it,
    logic            stores;          // and stores
    logic            source;          // a CSR instruction that reads a register
    logic            status;          // ... or sstatus or mstatus, and with those FS and VS
    logic            irq;             // ... or a CSR that says which interrupt comes
    logic            writes;
    rob_t            rob;
    store_t          store;
    reg_t            dst;
    reg_t [2:0]      src;
    logic [63:0]     konst;
    logic [63:0]     pc;
    logic            half;
    logic [31:0]     insn;
    slop_pkg::ctrl_t c;               // all 0 if there is no such instruction
  } item_t;

  // ---- The queue: a ring ----
  logic  [HEADQ-1:0]       valid_q;
  item_t [HEADQ-1:0]       item_q;
  vrule_t [HEADQ-1:0]      rule_q;           // for vectors: only a choice is left when one starts
  vrule_t [NUM_LANES-1:0]  rule;
  wait_t [HEADQ-1:0][2:0]  need_q;
  logic  [HEADQ-1:0][2:0]  bet_q;            // the load pipe has promised it for this cycle
  logic  [HEADQ-1:0][2:0]  m2_q;             // its number was in M2 in the last cycle
  at_t                     put_q, take_q;
  logic  [NUM_LANES-1:0]   enters;
  at_t   [NUM_LANES:0]     put;
  item_t [NUM_LANES-1:0]   in;
  always_comb begin
    at_t p;
    p = put_q;
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      enters[l] = uop_i[l].d.valid && (uop_i[l].d.unit inside {U_HEAD, U_STOP});
      put[l] = p;
      p += at_t'(enters[l]);
      in[l] = '{stop: uop_i[l].d.unit == U_STOP, what: uop_i[l].d.op[1:0], orders: 1'b0,
                atomic: ctrl_i[l].amo || ctrl_i[l].lr || ctrl_i[l].sc, bars: uop_i[l].d.bars,
                stores: bars_stores(uop_i[l].d),
                source: ctrl_i[l].csr && uop_i[l].src[0].used,
                status: ctrl_i[l].csr && (uop_i[l].d.unit == U_HEAD) && (uop_i[l].d.konst[7:0] == 8'h00),
                irq: ctrl_i[l].csr && (uop_i[l].d.unit == U_HEAD) &&
                     ((uop_i[l].d.konst[7:0] == 8'h00) || (uop_i[l].d.konst[2:0] == 3'd4)),
                writes: uop_i[l].d.writes, rob: uop_i[l].rob, store: uop_i[l].store,
                dst: uop_i[l].dst, src: '0, konst: uop_i[l].d.konst, pc: uop_i[l].d.pc,
                half: uop_i[l].d.half, insn: uop_i[l].d.insn,
                c: ctrl_i[l].valid ? ctrl_i[l] : '0};
      in[l].orders = !in[l].stop && (uop_i[l].d.insn[6:0] == 7'b0001111);
      if (in[l].stop && (in[l].what != STOP_INSN)) in[l].c = '0;
      for (int s = 0; s < 3; s++)
        if (uop_i[l].src[s].used) in[l].src[s] = uop_i[l].src[s].from;
    end
    put[NUM_LANES] = p;
  end
  for (genvar l = 0; l < int'(NUM_LANES); l++) begin : g_rule
    if (HAS_V) begin : g_vec
      slop_vrule u_rule (
          .ctrl_i(ctrl_i[l]), .instr_i(uop_i[l].d.insn), .imm_i(uop_i[l].d.konst[7:0]), .rd_i(uop_i[l].d.insn[11:7]),
          .rule_o(rule[l]),
          /* verilator lint_off PINCONNECTEMPTY */
          .vstart0_o());
          /* verilator lint_on PINCONNECTEMPTY */
    end else begin : g_no_vec
      assign rule[l] = '0;
    end
  end

  // What an operand still waits for. A bet of the load pipe counts for one cycle:
  // who starts then meets the data in the bypass. Only a bet that cannot be lost:
  // FP arithmetic reports in X that it cannot fail any more, and FP kernels would
  // gain nothing (docs/OOO_DESIGN.md).
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic promised(input reg_t src, input wake_t wake);
    promised = wake.bet && wake.bet_won && !(|({src.fp, src.tag} ^ {wake.bet_fp, wake.bet_tag}));
  endfunction
  function automatic logic in_m2(input reg_t src, input wake_t wake);
    in_m2 = !(|({src.fp, src.tag} ^ {wake.m2_fp, wake.m2_tag}));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- S ----
  typedef enum logic [3:0] {IDLE, READ, OPND, HELD, EXEC, MEM, FPU, VEC, VLS, TRAP, BOOK, WAIT, LOOK, TOLD, FAIL} state_e;
  state_e state_q;
  item_t  first;
  /* verilator lint_off UNUSEDSIGNAL */
  item_t  run_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic   start, is_mem, alone, drained;
  logic   asked_q, early;             // the store queue has answered; no older store of its bytes is left
  logic   [HEADQ-1:0][2:0] there;     // this operand of a place is there when it reads it,
  logic   [HEADQ-1:0] ready;          // and so are all
  at_t    second;
  // Reading ahead: the oldest one in the queue, but not FP arithmetic or a load or store,
  typedef enum logic [1:0] {NOT_YET, IN_G, IN_X, KEPT} ahead_e;  // has its operands or gets them: G, X, ahead_opnd_q
  ahead_e            ahead_q;
  logic              whole_q, whole;  // ... all of them. Else it is an atomic that has only its address
  logic              reads_ahead, reads_second;
  logic  [1:0][63:0] ahead_opnd_q;
  logic   fpu_last, vec_last;         // it is over in this cycle: the next one starts already,
  logic   vset_last;                  // if it is a vector instruction
  logic   book_last;                  // ... of any kind
  logic   fpu_left_q;                 // the load pipe still reads a result of the FPU: a CSR instruction or a failing SC would be too fast
  logic   direct;                     // a CSR instruction that reads no register: from S into EXEC
  logic   mild, run_mild_q;           // one that sets or clears none of SUM, MXR, MPRV and MPP: nobody has to wait
                                      // for it. A kernel gives SIE back like that
  localparam logic [63:0] MODE = 64'h000E_1800;
  assign mild = first.stores && first.c.funct3[1] && (ahead_q == KEPT) && ((ahead_opnd_q[0] & MODE) == '0);
  assign direct = first.c.csr && !first.source;
  logic   gets_dirty;                 // FS or VS is Initial or Clean, so one that is not over yet can make it Dirty
  assign gets_dirty = (mstatus_i[14:13] inside {2'b01, 2'b10}) || (mstatus_i[10:9] inside {2'b01, 2'b10});
  assign first = item_q[take_q];
  assign is_mem = first.c.mem_read || first.c.mem_write || first.orders;
  assign drained = left_i.store == first.store;
  assign before_o = '{store: first.store, offset: ahead_opnd_q[0][11:3]};
  always_ff @(posedge clk_i) asked_q <= (ahead_q == KEPT) && !start;
  assign early = first.atomic && (ahead_q == KEPT) && asked_q && none_before_i;
  assign alone = progress_i.oldest == first.rob;
  always_comb begin
    second = take_q + at_t'(1);
    for (int i = 0; i < int'(HEADQ); i++) begin
      for (int s = 0; s < 3; s++)
        there[i][s] = !(|(need_q[i][s].place & ~won_i)) &&
                      (!need_q[i][s].load || bet_q[i][s] || (m2_q[i][s] && wake_i.sure));
      ready[i] = &there[i];
    end
  end
  assign whole = (ahead_q != NOT_YET) && whole_q;
  assign start = ((state_q == IDLE) || fpu_last || vec_last || (vset_last && first.c.vec) || book_last) &&
                 valid_q[take_q] && (ready[take_q] || whole) && !flush_i.valid &&
                 (first.stop ? alone && drained
                             : certain(progress_i.any_other, progress_i.other, first.rob) &&
                               (!is_mem || drained || early) &&
                               (!(is_mem || (first.stores && !mild)) ||
                                !(left_i.load && rob_before(left_i.load_rob, first.rob))) &&
                               (!(first.status && gets_dirty) || alone)) &&
                 !((first.c.csr || first.c.sc) && fpu_left_q);
  // It reads as soon as it can: that does not hurt if it is removed later. When
  // a vset* starts that has read, the one behind it reads in the same cycle. An atomic does not
  // wait for its data: loads behind it wait for its address. Then it reads again when it starts.
  assign reads_ahead = !start && (ahead_q == NOT_YET) && valid_q[take_q] && !flush_i.valid &&
                       (((first.c.vec || first.source) && ready[take_q]) || (first.atomic && there[take_q][0]));
  assign reads_second = start && first.c.vset && (ahead_q inside {IN_X, KEPT}) && valid_q[second] &&
                        item_q[second].c.vec && ready[second];
  assign gone_o = start;
  assign pause_o = '{alu: 1'b0, mem: (start && !whole && !direct) || reads_ahead || reads_second ||
                                     reads_soon};
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) ahead_q <= NOT_YET;
    else if (start || flush_i.valid) ahead_q <= reads_second ? IN_G : NOT_YET;
    else if (ahead_q == NOT_YET) ahead_q <= reads_ahead ? IN_G : NOT_YET;
    else ahead_q <= (ahead_q == IN_G) ? IN_X : KEPT;
  always_ff @(posedge clk_i) begin
    if (ahead_q == IN_X) ahead_opnd_q <= opnd_i[1:0];
    if (start || reads_ahead) whole_q <= start || ready[take_q];
  end
  // An atomic is in EXEC in the next cycle. Then no load is in X while it is in MEM for the first
  // time, and it can read the RAMs of the cache.
  logic   to_exec, reads_soon;        // `first` starts and has its operands
  assign to_exec = start && whole && (ahead_q != IN_G);
  assign reads_soon = (to_exec && (first.c.lr || first.c.amo)) || ((state_q == OPND) && (run_q.c.lr || run_q.c.amo));
  // Where one that starts goes.
  logic   first_ls;
  state_e starts_in;
  assign first_ls = first.c.mem_read || first.c.mem_write;
  assign starts_in = direct ? EXEC : !whole ? READ : (ahead_q == IN_G) ? OPND
                   : (first.c.vset || first.atomic || first.c.csr || !HAS_V) ? EXEC
                   : (!first_ls || (state_q == EXEC)) ? HELD : VLS;   // behind a vset* vl is new one cycle later

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      valid_q <= '0;
      put_q   <= '0;
      take_q  <= '0;
    end else if (flush_i.valid) begin
      valid_q <= '0;
      put_q   <= '0;
      take_q  <= '0;
    end else begin
      if (start) valid_q[take_q] <= 1'b0;
      take_q <= take_q + at_t'(start);
      for (int l = 0; l < int'(NUM_LANES); l++) if (enters[l]) valid_q[put[l]] <= 1'b1;
      put_q <= put[NUM_LANES];
    end
  always_ff @(posedge clk_i) begin
    for (int i = 0; i < int'(HEADQ); i++) begin
      for (int s = 0; s < 3; s++) begin
        need_q[i][s].place <= need_q[i][s].place & ~places_i.gone;
        need_q[i][s].load  <= need_q[i][s].load && !(m2_q[i][s] && wake_i.sure);
        bet_q[i][s] <= promised(item_q[i].src[s], wake_i);
        m2_q[i][s]  <= in_m2(item_q[i].src[s], wake_i);
      end
      for (int l = 0; l < int'(NUM_LANES); l++)
        if (enters[l] && (put[l] == at_t'(i))) begin
          item_q[i] <= in[l];
          rule_q[i] <= in[l].c.vec ? rule[l] : '0;
          need_q[i] <= wait_i[l];
          for (int s = 0; s < 3; s++) begin
            bet_q[i][s] <= promised(in[l].src[s], wake_i);
            m2_q[i][s]  <= in_m2(in[l].src[s], wake_i);
          end
        end
    end
    if (start) run_q <= first;
    if (start) run_mild_q <= mild;
  end

  // ---- Loads that wait for something here ----
  // One that starts when the address of an atomic is read is in M1 when lock_o has it.
  // All others wait until it is over.
  logic [HEADQ-1:0] holds_q;                       // this place bars loads, and has not been read,
  logic [HEADQ-1:0] holds_stores_q;                // and stores
  logic             run_holds_q, run_locks_q;
  logic             started_q;                     // run_q is new, and over_o about the one before it
  rob_t             ahead_rob_q;
  rob_t [HEADQ-1:0] robs;
  always_comb begin
    at_t p;
    p = take_q;
    for (int i = 0; i < int'(HEADQ); i++) robs[i] = item_q[i].rob;
    hold_o = '{valid: run_holds_q || (holds_q != '0), rob: run_q.rob,
               stores: (run_holds_q && run_q.stores) || ((holds_q & holds_stores_q) != '0)};
    for (int k = int'(HEADQ) - 1; k >= 0; k--) begin
      p = take_q + at_t'(k);
      if (!run_holds_q && holds_q[p]) hold_o.rob = robs[p];
    end
  end
  assign lock_o[0] = '{valid: run_locks_q, rob: run_q.rob, offset: va_q[11:3]};
  assign lock_o[1] = '{valid: (ahead_q == KEPT) && first.atomic && first.bars, rob: ahead_rob_q,
                       offset: ahead_opnd_q[0][11:3]};
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      holds_q     <= '0;
      run_holds_q <= 1'b0;
      run_locks_q <= 1'b0;
      started_q   <= 1'b0;
    end else begin
      started_q <= start;
      if (over_o.valid && !started_q) {run_holds_q, run_locks_q} <= '0;
      if (start) begin
        run_holds_q <= first.bars && !first.atomic && !mild;
        run_locks_q <= first.bars && first.atomic;  // va_q may come later, but in time
      end
      if (start || (reads_ahead && first.atomic) || mild) holds_q[take_q] <= 1'b0;
      for (int l = 0; l < int'(NUM_LANES); l++) if (enters[l]) holds_q[put[l]] <= uop_i[l].d.bars;
      if (flush_i.valid) begin
        holds_q     <= '0;
        run_holds_q <= 1'b0;
        run_locks_q <= 1'b0;
      end
    end
  always_ff @(posedge clk_i) begin
    ahead_rob_q <= first.rob;
    for (int l = 0; l < int'(NUM_LANES); l++) if (enters[l]) holds_stores_q[put[l]] <= in[l].stores;
  end

  // ---- G, X ----
  logic [63:0] va_q, a_q, b_q;        // the address, rs1, rs2
  always_comb begin
    go_o = '{valid: (state_q == READ) || (ahead_q == IN_G), src: (ahead_q == IN_G) ? first.src : run_q.src};
    if ((ahead_q == IN_G) && !whole_q) go_o.src[2:1] = '0;
  end
  always_ff @(posedge clk_i)
    if (state_q == OPND) begin
      va_q <= opnd_i[0] + run_q.konst;
      a_q  <= opnd_i[0];
      b_q  <= opnd_i[1];
    end else if (start) begin
      {b_q, a_q} <= (ahead_q == IN_X) ? opnd_i[1:0] : ahead_opnd_q;
      if (direct) a_q <= '0;                                     // x0
      va_q <= (ahead_q == IN_X) ? opnd_i[0] : ahead_opnd_q[0];   // of an atomic: it has no offset
    end

  // ---- EXEC ----
  slop_pkg::ctrl_t c;
  logic            fence_i, system, bad_rm;
  logic            csr_writes, csr_steers;
  assign c = run_q.c;
  // FENCE.I decodes as nothing: the in-order core looks at the bits, too.
  assign fence_i = run_q.stop && c.valid && (run_q.insn[6:0] == 7'b0001111);
  assign system = c.mret || c.sret || c.wfi || c.sfence;
  // A rounding mode from frm that does not exist. The decoder knows the others.
  assign bad_rm = c.fp_rm && (c.funct3 == 3'b111) && (frm_i > 3'd4);
  // The CSR unit has its number one cycle before EXEC: a CSR instruction can go there from S.
  function automatic logic intends(input logic [1:0] funct3, input logic [4:0] rs1);
    return (funct3 == 2'b01) || (rs1 != 5'd0);
  endfunction
  logic at_first;
  assign at_first = state_q inside {IDLE, BOOK, FPU, VEC, VLS};     // from here the next one can start
  // Read the CSR number ahead so take_q does not drive the CSR read mux.
  // Even an empty queue can get a new head on this edge. Forward both
  // lanes before start chooses between the current and following slots.
  logic [HEADQ-1:0][11:0] csr_after;
  logic [11:0] head_csr_q;
  logic zero_csr_q;
  always_comb begin
    for (int i = 0; i < int'(HEADQ); i++) begin
      csr_after[i] = item_q[i].konst[11:0];
      for (int l = 0; l < int'(NUM_LANES); l++)
        if (enters[l] && (put[l] == at_t'(i))) csr_after[i] = in[l].konst[11:0];
    end
  end
  always_ff @(posedge clk_i)
    head_csr_q <= start ? csr_after[second] : csr_after[take_q];
  // Reset and flush move take_q to zero but do not clear item_q.
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) zero_csr_q <= 1'b1;
    else zero_csr_q <= flush_i.valid;
  assign csr_addr_o = at_first ? (zero_csr_q ? item_q[0].konst[11:0] : head_csr_q) : run_q.konst[11:0];
  assign csr_intent_o = at_first ? intends(first.c.funct3[1:0], first.insn[19:15]) : intends(c.funct3[1:0], run_q.insn[19:15]);
  assign csr_writes = c.csr && intends(c.funct3[1:0], run_q.insn[19:15]);
  // satp, the PMP, and a new value of FS or VS in mstatus or sstatus: younger
  // instructions were fetched or decoded under the old one. The other bits are only
  // read here, by the MMU, or by rename. For the MMU younger loads and stores wait, and the
  // small TLB knows for which mode its pages are. For rename see LOOK. A kernel changes SIE
  // all the time, and the firmware MPRV.
  localparam logic [63:0] STEERING = HAS_V ? 64'h0000_6600 : 64'h0000_6000;
  logic [63:0] csr_src, changes;      // the bits that change
  assign csr_src = c.csr_imm ? {59'd0, run_q.insn[19:15]} : a_q;
  always_comb
    unique case (c.funct3[1:0])
      2'b01:   changes = csr_src ^ mstatus_i;
      2'b10:   changes = csr_src & ~mstatus_i;
      default: changes = csr_src & mstatus_i;
    endcase
  assign csr_steers = csr_writes && ((run_q.konst[11:7] == 5'b00111) || (run_q.konst[11:0] == 12'h180) ||
                                     (run_q.status && (|(changes & STEERING))));
  // It may set an enable or a pending bit. CSRRC(I) cannot, and mstatus has to change SIE or
  // MIE while an interrupt is pending. One that comes in this very cycle may be taken later.
  logic csr_looks;
  assign csr_looks = csr_writes && run_q.irq && (c.funct3[1:0] != 2'b11) && !csr_steers &&
                     (!run_q.status || (irq_pend_i && (changes[1] || changes[3])));
  assign sys_op_o = c.mret ? 3'd1 : c.sret ? 3'd2 : c.wfi ? 3'd3 : c.sfence ? 3'd4 : 3'd0;
  always_comb begin
    unique case (c.funct3[1:0])
      2'b01:   csr_wdata_o = csr_src;                      // CSRRW(I)
      2'b10:   csr_wdata_o = csr_rmw_rdata_i | csr_src;    // CSRRS(I)
      default: csr_wdata_o = csr_rmw_rdata_i & ~csr_src;   // CSRRC(I)
    endcase
  end

  // What traps before it reaches memory, in the order of the in-order core.
  logic        exec_traps, misaligned;
  logic [63:0] exec_cause, exec_tval;
  always_comb begin
    unique case (c.funct3[1:0])
      2'b00:   misaligned = 1'b0;
      2'b01:   misaligned = va_q[0];
      2'b10:   misaligned = |va_q[1:0];
      default: misaligned = |va_q[2:0];
    endcase
    misaligned &= (c.mem_read || c.mem_write) && !c.vec;
    exec_traps = 1'b1;
    exec_cause = slop_pkg::CAUSE_ILLEGAL_INSTR;
    exec_tval = {32'd0, run_q.insn};
    if (run_q.stop && (run_q.what == STOP_IRQ)) begin
      exec_traps = irq_i;
      exec_cause = irq_cause_i;
      exec_tval = 64'd0;
    end else if (run_q.stop && (run_q.what != STOP_INSN)) begin
      exec_cause = (run_q.what == STOP_PAGE) ? 64'd12 : 64'd1;
      exec_tval = run_q.konst;
    end else if (c.ecall) begin
      exec_cause = {60'd0, 2'b10, priv_i};
      exec_tval = 64'd0;
    end else if (c.ebreak) begin
      exec_cause = slop_pkg::CAUSE_BREAKPOINT;
      exec_tval = run_q.pc;
    end else if (misaligned) begin
      exec_cause = c.mem_write ? slop_pkg::CAUSE_STORE_MISALIGN : slop_pkg::CAUSE_LOAD_MISALIGN;
      exec_tval = va_q;
    end else begin
      exec_traps = !c.valid || bad_rm || (c.csr && csr_illegal_i) || (system && sys_illegal_i) ||
                   (c.vec && vec_illegal_i);
    end
  end

  // ---- MEM ----
  logic        accesses, refused, uses_port, port_done, writing, done, sc_ok, traps;
  logic [63:0] store_data, load_word, loaded;
  assign accesses = (state_q == MEM) && !fence_i;
  assign access_o = accesses || (vec_access_o && vec_access_i.xlate);
  assign access_soon_o = ((state_q == EXEC) && (c.mem_read || c.mem_write) && !c.vec) ||
                         (vec_access_o && vec_access_i.next);
  assign va_o = vec_access_o ? vec_access_i.va : va_q;
  assign write_o = c.mem_write;
  assign wide_o = vec_access_o ? vec_access_i.wide : c.funct3[1:0] == 2'b11;
  // The PMP says no, or the address has more than 56 bits.
  assign refused = pa_ok_i && (!pa_allow_i || (|pa_i[63:56]));
  assign traps = accesses && (pa_fault_i || refused);
  // The program sees the D bit change with the instruction, not later (privileged
  // architecture: "in program order"), and the A bit no later than a FENCE behind it.
  // Loads do not wait for an atomic, unless they read the same 8 bytes, nor for a vector
  // load, so one of them may have read the PTE already. So if the walk has written one,
  // all that is younger goes. Behind all others that read or write memory here, loads wait.
  logic wrote_q, removes;
  always_ff @(posedge clk_i) wrote_q <= !start && (wrote_q || pte_written_i);
  assign removes = wrote_q && (run_q.atomic || !run_q.bars);

  // An atomic may be here before the older stores are written. It reaches a device only
  // behind them; whether it is one comes too late for the first cycle, but the cache
  // knows, too.
  logic settled_q, device_q, req_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) settled_q <= 1'b1;
    else         settled_q <= start ? drained : settled_q || (left_i.store == run_q.store);
  always_ff @(posedge clk_i) begin
    device_q <= accesses && pa_ok_i && !pa_cached_i;
    req_q    <= req_o;
  end
  assign early_o = !settled_q;
  assign uses_port = accesses && pa_ok_i && !refused && !(c.sc && !sc_ok) && (settled_q || !device_q);
  // An answer, or an SC that fails: it writes nothing.
  wire sc_fails = c.sc && !sc_ok && pa_ok_i && !refused;
  assign done = (state_q == MEM) && (port_done || sc_fails);
  slop_amo u_amo (
      .clk_i, .rst_ni,
      .ctrl_i     (c),
      .pa_i       (pa_i),
      .offset_i   (va_q[2:0]),
      .rs2_i      (b_q),
      .rsp_i      (rsp_i),
      .rdata_i    (rsp_data_i),
      .done_o     (port_done),
      .write_o    (writing),
      .wdata_o    (store_data),
      .rdata_o    (load_word),
      .complete_i (done && !fence_i),
      .trap_i     (trap_o),
      .store_i    (put_i.valid && put_ready_i),
      .store_pa_i (put_i.addr),
      .store_bytes_i (put_i.bytes),
      .sc_ok_o    (sc_ok)
  );
  assign req_o = uses_port || ((state_q == MEM) && fence_i) || (vec_access_o && vec_req_i);
  assign req_op_o = fence_i ? DOP_CLEAN
                  : (c.mem_write && (!c.amo || writing)) ? DOP_STORE : DOP_LOAD;
  // The bytes of the aligned doubleword, also for a load: a device sees them.
  always_comb begin
    unique case (c.funct3[1:0])
      2'b00: begin
        req_bytes_o = 8'h01 << va_q[2:0];
        req_data_o = {8{store_data[7:0]}};
      end
      2'b01: begin
        req_bytes_o = 8'h03 << {va_q[2:1], 1'b0};
        req_data_o = {4{store_data[15:0]}};
      end
      2'b10: begin
        req_bytes_o = 8'h0F << {va_q[2], 2'b00};
        req_data_o = {2{store_data[31:0]}};
      end
      default: begin
        req_bytes_o = 8'hFF;
        req_data_o = store_data;
      end
    endcase
    if (fence_i) req_bytes_o = 8'h00;
    if (vec_access_o) {req_bytes_o, req_data_o} = {vec_access_i.bytes, vec_access_i.data};
  end
  // For the second half of an AMO only when the first one is under way: the stores of the
  // queue wait in the cycle after pre_o.
  assign pre_o = access_soon_o || (accesses && c.amo && !writing && req_q);
  assign clean_o = (state_q == MEM) && fence_i;
  assign inval_o = clean_o && done;

  always_comb begin
    logic [63:0] word;
    word = load_word >> {va_q[2:0], 3'b000};
    unique case (c.funct3)
      3'b000:  loaded = {{56{word[7]}}, word[7:0]};
      3'b001:  loaded = {{48{word[15]}}, word[15:0]};
      3'b010:  loaded = {{32{word[31]}}, word[31:0]};
      3'b100:  loaded = {56'd0, word[7:0]};
      3'b101:  loaded = {48'd0, word[15:0]};
      3'b110:  loaded = {32'd0, word[31:0]};
      default: loaded = word;
    endcase
    if (c.fp_rd && !c.fmt_d) loaded = {32'hFFFF_FFFF, word[31:0]};
    if (c.sc) loaded = {63'd0, !sc_ok};
  end

  // A result got its place in the load pipe 1, 2, 3 cycles ago. The pipe reads it in the
  // cycle after that. By then an atomic behind it may have one, too, so it moves along
  // in sent_q. That of the FPU can come as late as 3 cycles after its booking: it
  // stays in the registers of the FPU, and nothing else finishes there before it is read.
  logic [2:0] has_q;
  logic [3:0] fpu_has_q;              // it is one of the FPU, booked before it was there
  logic [2:0] fpu_waits;              // both
  assign fpu_waits = has_q & fpu_has_q[2:0];
  logic [2:0][63:0] sent_q;
  logic fp_q;                         // what ran in the last cycle is one of the FPU
  logic [2:0] fpu_book_q;             // [0]: books in this cycle, [1]: in the next one
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) has_q <= '0;
    else has_q <= {has_q[1:0], book_o.valid && !book_taken_i};
  assign book_last = (state_q == BOOK) && !book_taken_i && !(c.csr && (steers_q || looks_q)) && !removes;
  always_ff @(posedge clk_i) begin
    fpu_left_q <= |({has_q[0], book_o.valid} & {fpu_has_q[0], fpu_book_q[0]});
    fpu_has_q <= {fpu_has_q[2:0], fpu_book_q[0]};
    fp_q <= c.fp_op;
    sent_q <= {sent_q[1:0], fp_q ? fpu_result_i : result_q};
  end

  // ---- The result of an atomic ----
  // What it reads is there two cycles after EXEC if it hits, and one more if a load was in X in
  // EXEC. An SC knows one cycle after EXEC if it writes. So the place in the load pipe is booked in
  // EXEC, that of an SC one cycle before. If the answer comes later (another line, a walk, a
  // device), the place is lost, as if a load had not found its line. An AMO still has to write
  // then, and report_o says when it has. Right behind a vector load the word can be there one
  // cycle sooner, because the cache has read it already. The next instruction would start before
  // the pipe reads the result, so the place is lost then, too. If its page has to be asked for,
  // the answer is always too late. So if a walk for it has written a PTE (`removes`), nobody has
  // its result.
  logic       bets;                   // books in this cycle
  logic [3:0] bet_at_q;               // where that is in the load pipe: M2, M1, X, G
  logic       reads_it, given_q, given;  // the first answer; it is in time, or was
  logic       result_ok_q;
  assign bets = ((state_q == EXEC) && (c.lr || c.amo) && run_q.writes) ||
                ((state_q == IDLE) && to_exec && first.c.sc && first.writes) ||
                ((state_q == OPND) && c.sc && run_q.writes);
  assign reads_it = (state_q == MEM) && run_q.atomic && (c.sc ? done : rsp_i && !writing);
  // A final reply (!c.amo || writing, as in slop_amo), or an atomic's
  // first read. Decide which replies count before the D-cache answers.
  wire take_reply = !c.amo || writing || (run_q.atomic && !c.sc);
  wire save_mem_result = (state_q == MEM) && (sc_fails || (take_reply && rsp_i));
  assign given = given_q || (reads_it && (|bet_at_q[2:1]));
  // Decide the next state for a final answer before the tag match arrives.
  // An SC has a result even when it fails without a reply. Otherwise done
  // implies rsp_i. An AMO's last answer is its write, so only the earlier
  // read can have given the result. Keep the live reply on given itself.
  wire gives_on_done = run_q.atomic && (c.sc || !writing) && (|bet_at_q[2:1]);
  (* keep = "true" *) wire book_on_done = run_q.writes && !given_q && !gives_on_done;
  assign book_bet_o = bets;
  assign result_ok_o = result_ok_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) {bet_at_q, given_q, result_ok_q} <= '0;
    else begin
      bet_at_q    <= {bet_at_q[2:0], bets && !book_taken_i};
      given_q     <= given && !start;
      result_ok_q <= given && bet_at_q[2];
    end

  // ---- FPU ----
  // It starts in X, and a result comes 4 cycles later at the latest. A fused
  // multiply-add takes 6, a divide or square root many. So the place in the load pipe
  // is booked in the first cycle after X, in the third one, or when it is done: then
  // the result is there 3 cycles after the booking at the latest, and the pipe reads
  // it after 4. A special operand can only be faster.
  logic       fpu_starts, fused, divides;
  assign fpu_starts = (state_q == OPND) && c.fp_op && !bad_rm;
  assign fused = run_q.insn[6:4] == 3'b100;
  assign divides = !fused && (run_q.insn[31:27] inside {5'b00011, 5'b01011});
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      fpu_book_q <= '0;
    end else begin
      if (fpu_starts) fpu_book_q <= run_q.writes ? {fused, 1'b0, !fused && !divides} : '0;
      else if (fpu_done_i) fpu_book_q <= '0;
      else fpu_book_q <= {1'b0, fpu_book_q[2], fpu_book_q[1] || (fpu_book_q[0] && book_taken_i)};
    end
  assign fpu_req_o = fpu_starts || (state_q == FPU);
  assign fpu_ack_o = state_q == FPU;
  assign fpu_last = (state_q == FPU) && fpu_waits[2];
  assign ctrl_o = c;
  assign fpu_rm_o = (c.funct3 == 3'b111) ? frm_i : c.funct3;

  // ---- Vectors ----
  logic vec_ls, waits;
  assign vec_ls = HAS_V && (c.mem_read || c.mem_write);
  assign insn_o = run_q.insn;
  assign konst_o = run_q.konst;
  assign opnd_o = {b_q, a_q};
  // The next one is looked at before it starts. Behind a vset* that is too early for a load or store.
  assign vec_next_o = !(state_q inside {OPND, HELD, EXEC});
  assign {next_ctrl_o, next_insn_o, next_rule_o} = {first.c, first.insn, rule_q[take_q]};
  assign vec_held_o = state_q == HELD;
  // The result before it has to stay until the load pipe has read it, if it is one of the
  // FPU. The vector unit may be done in its first cycle, for instance if vl is 0.
  assign waits = c.vec && run_q.writes && (|has_q);
  assign vec_wait_o = waits;
  assign vec_set_o = (state_q == EXEC) && c.vset && !vec_illegal_i && !waits;
  assign vset_last = vec_set_o && !(run_q.writes && book_taken_i);
  assign vec_start_o = HAS_V && (state_q inside {OPND, HELD}) && c.vec && !c.vset && !vec_ls && !vec_illegal_i;
  assign vec_access_o = HAS_V && (state_q == VLS) && !vec_illegal_i;
  assign vec_last = (state_q == VEC) ? vec_done_i && !run_q.writes : vec_access_o && vec_over_i && !removes;

  // ---- What becomes of it ----
  typedef enum logic [2:0] {
    NOTHING,                          // it only sends fetch to next_o
    TAKE_TRAP, RETURN, FLUSH_TLB, WRITE_CSR
  } effect_e;                         // in the cycle of the flush
  effect_e     effect_q;
  logic [2:0]  count_q;               // cycles since its result was booked
  logic [63:0] result_q, cause_q, tval_q;
  logic        exec_steers;
  logic        steers_q, looks_q;     // csr_steers and csr_looks in EXEC
  assign exec_steers = c.mret || c.sret || c.sfence || csr_steers;
  assign result_o = fpu_has_q[3] ? fpu_result_i : bet_at_q[3] ? result_q : sent_q[2];
  assign book_o = '{valid: (state_q == BOOK) || fpu_book_q[0] || (vec_set_o && run_q.writes) || bets,
                    rob: (state_q == IDLE) ? first.rob : run_q.rob, dst: (state_q == IDLE) ? first.dst : run_q.dst};
  assign runs_o = '{valid: state_q != IDLE, rob: run_q.rob};
  assign trap_cause_o = cause_q;
  assign trap_tval_o = tval_q;
  assign trap_pc_o = run_q.pc;
  assign trap_halted_o = (state_q == TRAP) && trap_halt_i && (progress_i.oldest == run_q.rob);

  logic takes_effect;
  assign takes_effect = (state_q == FAIL) && flush_i.valid;
  assign trap_o = takes_effect && (effect_q == TAKE_TRAP);
  assign ret_o = takes_effect && (effect_q == RETURN);
  assign sfence_o = takes_effect && (effect_q == FLUSH_TLB);
  assign sfence_one_o = run_q.insn[19:15] != 5'd0;
  assign sfence_va_o = a_q;
  assign context_o = takes_effect && (effect_q == WRITE_CSR);
  // slop_csr relies on csr_illegal_i, which is a cycle old, and does not ask again. What steers has
  // been through EXEC and did not trap there.
  assign csr_we_o = context_o || ((state_q == EXEC) && csr_writes && !csr_steers && !csr_illegal_i);

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      state_q  <= IDLE;
      report_o <= '0;
      over_o   <= '0;
    end else begin
      report_o <= '0;
      report_o.at <= run_q.rob[ROB_W-1:0];
      over_o <= '{valid: 1'b0, rob: run_q.rob};
      unique case (state_q)
        IDLE: if (start) state_q <= starts_in;
        READ: state_q <= OPND;
        OPND: begin
          state_q <= fpu_starts ? FPU : vec_start_o ? VEC
                   : (c.vec && vec_ls && !vec_illegal_i) ? VLS : EXEC;
          {report_o.valid, report_o.shut} <= {2{fpu_starts || vec_start_o}};
        end
        HELD: begin
          state_q <= vec_start_o ? VEC : (vec_ls && !vec_illegal_i) ? VLS : EXEC;
          {report_o.valid, report_o.shut} <= {2{vec_start_o}};
        end
        EXEC:
          if (exec_traps)
            state_q <= TRAP;
          else if (run_q.stop && (run_q.what == STOP_IRQ)) begin
            // The interrupt is gone. Go on, and put none before the next one.
            state_q <= FAIL;
            {report_o.valid, report_o.fail} <= '1;
          end else if (c.mem_read || c.mem_write || fence_i)
            state_q <= MEM;
          else if (c.vset) begin
            if (vec_set_o) state_q <= !vset_last ? BOOK : start ? starts_in : IDLE;
            {report_o.valid, report_o.done} <= {2{vec_set_o && !run_q.writes}};
          end else if (run_q.writes) begin
            state_q <= BOOK;
            over_o.valid <= !exec_steers;
          end else if (csr_looks) begin
            state_q <= WAIT;
            over_o.valid <= 1'b1;
          end else begin
            state_q <= exec_steers ? FAIL : IDLE;
            {report_o.valid, report_o.done} <= '1;
            report_o.shut <= !exec_steers;
            report_o.fail <= exec_steers;
            over_o.valid <= !exec_steers;
          end
        MEM:
          if (traps)
            state_q <= TRAP;
          else if (done) begin
            state_q <= book_on_done ? BOOK : (fence_i || removes) ? FAIL : IDLE;
            report_o.valid <= !(run_q.writes && removes);  // BOOK
            report_o.done <= !run_q.writes;
            report_o.shut <= !fence_i && !removes;
            report_o.fail <= fence_i || removes;
            over_o.valid <= !fence_i && !removes;
          end
        FPU:
          if (fpu_done_i) begin
            if (run_q.writes && (fpu_waits == '0) && !(fpu_book_q[0] && !book_taken_i))
              state_q <= BOOK;
            else
              state_q <= start ? starts_in : IDLE;
            {report_o.valid, report_o.done} <= {2{!run_q.writes}};
          end
        VEC:
          if (vec_done_i) begin
            state_q <= run_q.writes ? BOOK : start ? starts_in : IDLE;
            {report_o.valid, report_o.done} <= {2{!run_q.writes}};
          end
        VLS:
          if (vec_illegal_i)
            state_q <= EXEC;          // to trap
          else if (vec_fault_i)
            state_q <= TRAP;
          else if (vec_over_i) begin
            state_q <= removes ? FAIL : start ? starts_in : IDLE;
            {report_o.valid, report_o.done} <= '1;
            report_o.shut <= !removes;
            report_o.fail <= removes;
            over_o.valid <= !removes;
          end
        TRAP:                         // trap_target_i belongs to cause_q now
          if (!trap_halt_i) begin
            state_q <= FAIL;
            {report_o.valid, report_o.fail} <= '1;
          end
        BOOK:                         // the load pipe says done. A CSR has not said shut yet
          if (!book_taken_i) begin
            state_q <= start ? starts_in : ((c.csr && steers_q) || removes) ? TOLD : (c.csr && looks_q) ? LOOK : IDLE;
            if (c.csr && !steers_q && !looks_q) {report_o.valid, report_o.shut} <= '1;
          end
        WAIT: state_q <= LOOK;
        LOOK:
          if (irq_i && run_q.writes)
            state_q <= TOLD;
          else begin
            state_q <= irq_i ? FAIL : IDLE;
            report_o.valid <= 1'b1;
            report_o.done <= !run_q.writes;
            report_o.shut <= !irq_i;
            report_o.fail <= irq_i;
          end
        TOLD:                         // fail must not come before the done
          if (count_q == 3'd3) begin
            state_q <= FAIL;
            {report_o.valid, report_o.fail} <= '1;
          end
        default:                      // FAIL
          if (flush_i.valid) state_q <= IDLE;
      endcase
    end
  always_ff @(posedge clk_i) begin
    count_q <= (state_q == BOOK) ? '0 : count_q + 3'd1;
    if (state_q == EXEC) begin
      if (c.csr || (has_q == '0)) result_q <= c.vset ? vec_vl_i : csr_rdata_i;
      {steers_q, looks_q} <= {csr_steers, csr_looks};
      cause_q  <= exec_cause;
      tval_q   <= exec_tval;
      effect_q <= exec_traps ? TAKE_TRAP : (c.mret || c.sret) ? RETURN : c.sfence ? FLUSH_TLB
                : csr_steers ? WRITE_CSR : NOTHING;
    end
    if (state_q == VLS) effect_q <= NOTHING;
    if (state_q inside {EXEC, VLS}) begin
      next_o.to_head <= 1'b0;
      next_o.pc <= (c.mret || c.sret) ? ret_pc_i : run_q.pc + (run_q.half ? 64'd2 : 64'd4);
      if (run_q.stop && (run_q.what == STOP_IRQ)) next_o <= '{to_head: 1'b1, pc: run_q.pc};
    end
    if (save_mem_result) result_q <= loaded;
    if ((state_q == VEC) && vec_done_i && run_q.writes) result_q <= vec_scalar_i;
    if (traps || (vec_access_o && vec_fault_i)) begin
      cause_q  <= {60'd0, pa_fault_i && pa_fault_page_i, 1'b1, c.mem_write, 1'b1};  // 5, 7, 13, 15
      if (vec_access_o && vec_access_i.misalign) cause_q <= {61'd0, 1'b1, c.mem_write, 1'b0};  // 4, 6
      tval_q   <= {va_o[63:3], vec_access_o ? vec_access_i.low : va_o[2:0]};
      effect_q <= TAKE_TRAP;
    end
    if (state_q == TRAP) next_o <= '{to_head: 1'b0, pc: trap_target_i};
  end

`ifndef SYNTHESIS
  // Is there anything here for which the load or store in place p has to wait, and that
  // lock_o does not name? The core asks for the one in M1.
  logic chk_named_q;                  // run_q is an atomic that has read its address before it started
  always_ff @(posedge clk_i) if (start) chk_named_q <= first.atomic && (ahead_q inside {IN_X, KEPT});
  function automatic logic chk_waits(input rob_t p, input logic is_store);
    chk_waits = run_q.bars && (!is_store || run_q.stores) && !run_mild_q && rob_before(run_q.rob, p) &&
                (((state_q inside {READ, OPND}) && !chk_named_q) || (!run_q.atomic && (state_q inside {HELD, EXEC, MEM, VLS})));
    for (int i = 0; i < int'(HEADQ); i++)
      chk_waits |= valid_q[i] && item_q[i].bars && (!is_store || item_q[i].stores) && rob_before(item_q[i].rob, p) &&
                   !((item_q[i].atomic || mild) && (at_t'(i) == take_q) && (ahead_q == KEPT));
  endfunction
  // What the head promises (docs/VERIFICATION.md) and what it relies on.
  logic        chk_live_q;
  logic [3:0]  chk_booked_q;          // the load pipe reads result_o in 4, 3, 2, 1 cycles,
  logic [3:0]  chk_late_q;            // which the FPU still has to give,
  logic [3:0][63:0] chk_result_q;     // or which is this
  logic        chk_done_q;            // the result of the FPU came in the last cycle
  logic [63:0]      chk_read_q;       // of the last atomic
  logic             chk_told_q;       // report_o said in the last cycle that this one cannot fail any more.
  logic [ROB_W-1:0] chk_told_at_q;    // progress_i does not know yet
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      chk_live_q   <= 1'b1;
      chk_booked_q <= '0;
      chk_told_q   <= 1'b0;
    end else if (chk_live_q) begin
      if (csr_addr_o != (at_first ? first.konst[11:0] : run_q.konst[11:0]))
        $error("slop_ooo_head: wrong CSR number");
      for (int l = 0; l < int'(NUM_LANES); l++)
        if (enters[l] && !flush_i.valid && valid_q[put[l]]) $error("slop_ooo_head: the queue is full");
      if (flush_i.valid && !(state_q inside {IDLE, FAIL}))
        $error("slop_ooo_head: a flush removes the instruction that runs here");
      if (((state_q inside {EXEC, MEM}) && run_q.stop || context_o || ret_o || sfence_o || trap_o) &&
          (progress_i.oldest != run_q.rob))
        $error("slop_ooo_head: a CSR or the TLB changes, but older instructions are left");
      if ((state_q == EXEC) && csr_writes && run_q.status && left_i.load && rob_before(left_i.load_rob, run_q.rob) &&
          (((mstatus_i ^ csr_wdata_o) & (run_q.konst[9] ? MODE : 64'h000C_0000)) != '0))  // sstatus has no MPP and no MPRV
        $error("slop_ooo_head: mstatus changes, but an older load is not over");
      if ((state_q == EXEC) && run_q.status && (progress_i.oldest != run_q.rob) && gets_dirty)
        $error("slop_ooo_head: FS and VS are read, but an older instruction may make them Dirty");
      if ((csr_we_o || req_o || fpu_req_o || vec_set_o || vec_start_o || vec_access_o) &&
          !certain(progress_i.any_other, progress_i.other, run_q.rob) &&
          !(chk_told_q && (progress_i.other[ROB_W-1:0] == chk_told_at_q)))
        $error("slop_ooo_head: an access, flags or a vector of an instruction that can still be removed");
      if (req_o && (left_i.store != run_q.store) && !run_q.atomic)
        $error("slop_ooo_head: an access before the older stores");
      if (accesses && done && !c.sc && !(req_o && rsp_i))
        $error("slop_ooo_head: an instruction is done without its access");
      if (save_mem_result != (done || reads_it))
        $error("slop_ooo_head: the result does not follow the memory response");
      if (writing && !req_o)
        $error("slop_ooo_head: an AMO gives up its access between the two halves");
      if ((writing || (rsp_i && c.amo)) && put_i.valid && put_ready_i)
        $error("slop_ooo_head: a store of the window between the two halves of an AMO");
      if (vec_access_o && vec_over_i && vec_fault_i)
        $error("slop_ooo_head: a vector load or store ends and traps");
      chk_told_q <= report_o.valid && report_o.shut;
      chk_told_at_q <= report_o.at;
      if (rsp_i && !req_o) $error("slop_ooo_head: an answer that nobody waits for");
      if (fpu_last && !fpu_done_i) $error("slop_ooo_head: the FPU takes longer than it may");
      if (access_o && put_i.valid && (!run_q.atomic || (put_i.addr[11:3] == va_q[11:3])))
        $error("slop_ooo_head: a store of the window goes to the cache during an access");
      chk_booked_q <= {chk_booked_q[2:0], book_o.valid && !bets && !book_taken_i};
      chk_result_q <= {chk_result_q[2:0], (state_q != BOOK) ? vec_vl_i : c.fp_op ? fpu_result_i : result_q};
      chk_late_q   <= {chk_late_q[2:0], state_q == FPU};
      chk_done_q   <= fpu_done_i && (state_q == FPU);
      for (int i = 1; i < 4; i++)
        if (chk_done_q && chk_late_q[i-1]) {chk_late_q[i], chk_result_q[i]} <= {1'b0, fpu_result_i};
      if (chk_booked_q[3] && (chk_late_q[3] ? !chk_done_q || (result_o != fpu_result_i) : (result_o != chk_result_q[3])))
        $error("slop_ooo_head: the load pipe reads another result than that of the head");
      if (reads_it) chk_read_q <= loaded;
      if (result_ok_o && (!bet_at_q[3] || (result_o != chk_read_q)))
        $error("slop_ooo_head: the load pipe reads another result than that of the atomic");
      if (start && given && (|bet_at_q[1:0]))
        $error("slop_ooo_head: the next instruction starts before the load pipe has read the result");
      if ((state_q == MEM) && done && given && removes)
        $error("slop_ooo_head: an atomic that removes all behind it has given its result");
    end
`endif
endmodule
`default_nettype wire
