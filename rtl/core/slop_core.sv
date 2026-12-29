// In-house RV64 core (issue #18). Five-stage in-order pipeline
// (IF/ID/EX/MEM/WB) with M/S/U privilege, precise traps,
// interrupts, PMP, and an Sv39+Svnapot MMU, over two
// latency-tolerant request/response memory ports (instruction
// fetch and data) that the L1 caches serve (slop_cpu.sv);
// see docs/CORE.md for the contract and staging plan.
//
// Pipeline policy:
// - Full forwarding to EX (EX/MEM and MEM/WB) plus a WB->ID
//   bypass so an instruction reading a register in the cycle its
//   producer is in WB latches the new value.
// - One bubble on load-use (consumer in ID against a load in EX).
// - IF predicts branches (slop_bpred), direct jumps (the target is in
//   the instruction), indirect jumps and returns (slop_jpred). All
//   control transfers resolve in EX: a wrong or
//   missing prediction, xRET, SFENCE, FENCE.I and a write to satp
//   or the PMP flush IF/ID + ID/EX.
// - CSR writes commit on the EX->MEM edge; CSR reads in EX see
//   all older writes. Privilege changes only via trap entry
//   (WB) and xRET (EX), both of which flush, so priv_o always
//   names the privilege of every instruction in flight.
// - Exceptions travel with their instruction to WB; the
//   trapping instruction and everything younger perform no
//   register, memory, or CSR write. At WB the trap is taken
//   (redirect to the handler) unless trap_halt_i requests the
//   stage-1/2 freeze-and-report behavior for directed TBs.
// - Interrupts are injected in ID as an exception on the next
//   unexecuted instruction, making epc precise by construction.
// - Virtual memory: fetch translates combinationally (TLB hit)
//   or stalls IF while the walker runs; a data miss stalls the
//   whole pipeline with the access parked in MEM. PMP is always
//   checked on physical addresses (port C covers PTE accesses).
// - Memory ports (L1 stage): each port has at most one request
//   in flight and every accepted request gets exactly one
//   response, at the earliest the next cycle (the data port: the
//   same cycle, below). IF holds the PC
//   until its fetch word arrives (a flush or trap marks an
//   outstanding fetch stale and its response is dropped). MEM
//   holds the whole pipeline (mem_stall) until its access
//   responds; a MEM access is only issued when no older
//   instruction is trapping, so it is never abandoned. The
//   page-table walker shares the data port (MEM first); AMOs
//   are a read then a write with the port held in between.
// - D$ hits do not stall (#110): EX's address goes to the D$ as a
//   look-ahead (dpre_*), which reads its arrays while the
//   instruction moves to MEM; MEM's request then compares the tags
//   and completes in its first cycle on a hit. The look-ahead is
//   only a hint: without it the access takes the two-cycle path.
`default_nettype none
module slop_core import slop_pkg::*, slop_cache_pkg::*; #(
    // Cacheable windows, as in the caches (packed vector accesses)
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    input  wire        rst_soon_i,    // 1 from a cycle before a reset: do not read
                                      // the AES tables (slop_fpga_top; else 0)
    input  wire        cache_en_i,
    input  wire [63:0] boot_pc_i,     // reset PC strap (0 for directed TBs); read
                                      // until the first PC update after reset,
                                      // so it must stay stable until then
    // Instruction fetch port: PA of an aligned 32-bit word.
    output logic       ireq_valid_o,
    input  wire        ireq_ready_i,
    output wire [63:0] ireq_addr_o,
    output wire        ireq_spec_o,     // older instructions still in the pipeline
    input  wire        irsp_valid_i,
    input  wire [63:0] irsp_rdata_i,    // aligned doubleword around it
    input  wire        irsp_wide_i,     // both words valid (else the requested one)
    output wire        icache_inval_o,  // FENCE.I: invalidate I$
    // Data port (op: slop_cache_pkg DOP_LOAD/STORE/CLEAN).
    // LOAD returns the aligned 64-bit word; be names the
    // accessed lanes for loads and stores alike.
    output logic       dreq_valid_o,
    input  wire        dreq_ready_i,
    output logic [63:0] dreq_addr_o,
    output logic [1:0] dreq_op_o,
    output logic [63:0] dreq_wdata_o,
    output logic [7:0] dreq_be_o,
    // MEM or the walker may present a request this cycle (from
    // registered state: no permission checks); the request may be
    // answered in its accept cycle (MEM's, never the walker's).
    output wire        dreq_may_o,
    output wire        dreq_fast_o,
    // Look-ahead: the access MEM is expected to make next cycle.
    output wire        dpre_valid_o,
    output wire        dpre_load_o,
    output wire [11:0] dpre_addr_o,
    input  wire        drsp_valid_i,
    input  wire [63:0] drsp_rdata_i,
    // Trap observability: pulses the cycle a trap is taken.
    output wire        trap_o,
    output wire [63:0] trap_cause_o,
    output wire [63:0] trap_pc_o,
    // 1 = freeze on first trap (directed-TB mode), 0 = take trap.
    input  wire        trap_halt_i,
    // Interrupt lines (CLINT/PLIC equivalents in a future SoC).
    input  wire [63:0] time_i,          // platform time (CLINT mtime)
    input  wire        irq_m_timer_i,
    input  wire        irq_m_soft_i,
    input  wire        irq_m_ext_i,
    input  wire        irq_s_timer_i,
    // Events for the counters, one cycle after they happen.
    input  wire        ev_imiss_i,
    input  wire        ev_dmiss_i,
    input  wire        irq_s_ext_i
);

  // Two instructions per cycle (#58, docs/CORE.md "Second lane").
  // +define+SLOP_SINGLE_ISSUE builds the core without the second lane.
`ifdef SLOP_SINGLE_ISSUE
  localparam bit Dual = 1'b0;
`else
  localparam bit Dual = 1'b1;
`endif

  // ------------------------------------------------------------
  // CSR / privileged state (declared first: ID/EX read it)
  // ------------------------------------------------------------
  logic [1:0]  priv;
  // The core consumes mstatus.MPRV/MPP today; satp feeds the MMU.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] csr_mstatus, csr_satp;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        csr_sum, csr_mxr;
  logic [1:0]  eff_priv_data;  // MPRV-adjusted privilege for data
  assign eff_priv_data = (priv == 2'b11 && csr_mstatus[17])
                             ? csr_mstatus[12:11] : priv;

  logic [11:0] csr_addr;
  logic [63:0] csr_rdata, csr_rmw_rdata, csr_wdata, csr_src;
  logic        csr_illegal, csr_we, csr_wr_intent;
  logic        sys_illegal;
  logic [2:0]  sys_op;
  logic [63:0] xret_pc;
  logic        irq_valid;
  logic [63:0] irq_cause;
  logic        trap_fire, trap_take;
  logic [63:0] trap_target;
  logic [1:0]  trap_priv_unused;
  logic        irq_pend_unused;
  logic        pmp_allow_fetch, pmp_allow_data, pmp_allow_walk;
  logic [2:0]  pmp_rdy;           // the verdict is known: fetch, data, walker

  // MMU (instantiated after MEM; signals declared here for IF)
  logic [63:0] mmu_if_pa, mmu_d_pa;
  // *_ok: translated, and the PMP verdict for the address is known.
  logic        mmu_if_xl, mmu_d_xl;   // translated
  logic        mmu_if_ok, mmu_if_fault, mmu_if_fault_page;
  logic        mmu_d_ok, mmu_d_fault, mmu_d_fault_page;
  logic        walk_req, walk_we, walk_grant, walk_abandon, walk_lock, mmu_abort;
  logic [63:0] walk_addr, walk_wdata;
  logic [1:0]  walk_acc;
  // MMU data lookup port (FPGA_TIMING, #53; see g_dl)
  logic [63:0] dl_va;
  logic        dl_write, dl_mem, dl_ld, dl_vld;
  logic        mem_stall;     // MEM waiting (translation or port): hold all regs
  logic        mem_port_done; // MEM's data-port access completes this cycle
  logic        fpu_req, fpu_done;
  logic        muldiv_req, muldiv_done;
  // M unit mode: multi-cycle (default) or, with
  // +define+SLOP_MULDIV_COMB, the legacy single-cycle unit
  // behind the same handshake (done in the issue cycle).
`ifdef SLOP_MULDIV_COMB
  localparam int unsigned MuldivComb = 1;
`else
  localparam int unsigned MuldivComb = 0;
`endif
  logic        ex_mc_busy;    // a multi-cycle EX unit is still working
  logic        ex_hold;       // EX holds (multi-cycle unit / vector WB)
  logic        ex_ir_wait;    // EX holds: minstret access, older ones not counted yet
  logic        ex_advance;    // EX contents move to EX/MEM this cycle
  logic        sfence_fire;   // SFENCE.VMA commits this cycle
  // Forward declarations for signals driven in later
  // stages but read in EX/ID gating (slang synthesis
  // requires declaration before use; Verilator did not).
  logic        vec_ex_stall, vec_fflags_we, mem_exc;
  logic        ex_csr_write;  // a CSR write is in EX
  logic [63:0] load_shifted;

  // ------------------------------------------------------------
  // IF stage
  // ------------------------------------------------------------
  logic        stall, lu_stall, csr_stall;  // ID waits: load-use, CSR write
  logic        mul_stall, cry_stall;        // ... or the result of a multiply, a crypto op
  logic        flush;
  logic [63:0] redirect_pc;
  logic        freeze;
  // slop_fetch (u_fetch, below)
  logic        fetch_fault, fetch_stall;
  logic [63:0] fetch_cause, fetch_tval;
  logic [63:0] fetch_va;
  logic        fencei_block;
  logic [43:0] fpa_q;           // PMP verdict for a whole page
  logic        fpa_allow;
  fetched_t    fetch1, fetch2;
  assign mmu_if_ok = mmu_if_xl && pmp_rdy[0];

  // IF/ID: a queue of two instructions. ID issues the older one, or
  // both; what is left moves up and IF refills the rest. The younger
  // entry never holds a fetch fault.
  logic        ifid1_valid_q;
  logic [63:0] ifid1_pc_q;
  logic [31:0] ifid1_instr_q;
  logic        ifid1_rvc_q;
  logic [15:0] ifid1_parcel_q;
  logic        ifid1_pred_q;
  logic [63:0] ifid1_ptgt_q;
  logic        pair;            // ID issues both
  logic        id_go;           // the older entry leaves ID (or is empty)
  logic        rem0, rem1;      // entries still occupied after this cycle's issue
  logic        if_give1, if_give2;  // IF hands over one, two
  assign id_go = !stall && !ex_hold;
  assign rem0 = id_go ? (ifid1_valid_q && !pair) : (ifid_valid_q || !Dual);
  assign rem1 = !id_go && ifid1_valid_q;

  // IF/ID register
  logic        ifid_valid_q;
  logic [63:0] ifid_pc_q;
  logic [31:0] ifid_instr_q;
  logic        ifid_exc_q;      // fetch fault (access or page)
  logic [63:0] ifid_cause_q;
  logic        ifid_rvc_q;      // instruction was a 16-bit parcel
  logic [15:0] ifid_parcel_q;   // raw parcel (illegal tval)
  logic [63:0] ifid_tval_q;     // fetch-fault address
  logic        ifid_pred_q;     // predicted taken
  logic [63:0] ifid_ptgt_q;     // to here

  // ------------------------------------------------------------
  // ID stage
  // ------------------------------------------------------------
  slop_pkg::ctrl_t id_ctrl;
  logic [63:0] id_imm;
  logic [4:0]  id_rs1, id_rs2, id_rd;
  logic        id_exc;
  logic [63:0] id_cause, id_tval;
  logic        irq_inject;

  slop_decoder u_decoder (
      .instr_i (ifid_instr_q),
      .ctrl_o  (id_ctrl),
      .imm_o   (id_imm),
      .rs1_o   (id_rs1),
      .rs2_o   (id_rs2),
      .rd_o    (id_rd)
  );

  always_comb begin
    if (ifid_exc_q) begin
      id_exc = ifid_valid_q;
      id_cause = ifid_cause_q;          // 1 access / 12 page
      id_tval = ifid_tval_q;
    end else if (id_ctrl.ecall) begin
      id_exc = ifid_valid_q;
      id_cause = (priv == 2'b11) ? 64'd11 :
                 (priv == 2'b01) ? 64'd9 : 64'd8;
      id_tval = 64'd0;
    end else if (id_ctrl.ebreak) begin
      id_exc = ifid_valid_q;
      id_cause = CAUSE_BREAKPOINT;
      id_tval = ifid_pc_q;
    end else if (!id_ctrl.valid) begin
      id_exc = ifid_valid_q;
      id_cause = CAUSE_ILLEGAL_INSTR;
      id_tval = ifid_rvc_q ? {48'd0, ifid_parcel_q}
                           : {32'd0, ifid_instr_q};
    end else begin
      id_exc = 1'b0;
      id_cause = 64'd0;
      id_tval = 64'd0;
    end
  end

  // irq_valid reads the registered CSR state. Behind a write of a
  // privileged CSR the ID instruction waits (csr_stall), so it is
  // judged by the state after that write: an interrupt the write
  // disabled is not taken (#81), and one it enabled is taken before
  // the next instruction, which could disable it again.
  assign irq_inject = irq_valid && ifid_valid_q && !stall && !flush &&
                      !freeze && !mem_stall && !ex_hold;

  // Which sources an ID instruction reads (load-use interlock).
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [1:0] f_uses(input logic [6:0] op,
                                        input slop_pkg::ctrl_t c);
    f_uses[0] = (op != 7'b0110111) && (op != 7'b0010111) && (op != 7'b1101111);
    f_uses[1] = (op == 7'b0110011) ||
                (op == 7'b0111011) ||
                (op == 7'b0100011) ||
                (op == 7'b1100011) ||
                (op == 7'b0101111) ||  // AMO/SC source
                (c.vec && (c.bext_op == VLS_STRIDED)) ||  // stride
                (c.vset && (c.fpu_aux == 2'd2));  // vsetvl vtype
                // (LR's rs2 field is x0; the rd!=0 guard covers it)
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  logic       id_uses_rs1, id_uses_rs2;
  assign {id_uses_rs2, id_uses_rs1} = f_uses(ifid_instr_q[6:0], id_ctrl);

  // The younger ID instruction (#58). A pair needs one plain ALU
  // instruction, which goes to the second lane: that lane cannot trap,
  // redirect or stall. The other one goes to the full pipeline (lane 0)
  // and is an ALU, B-extension, multiply, scalar load/store, branch or
  // jump instruction. Everything else issues alone.
  slop_pkg::ctrl_t id1_ctrl;
  logic [63:0] id1_imm;
  logic [4:0]  id1_rs1, id1_rs2, id1_rd;
  logic        id1_uses_rs1, id1_uses_rs2;
  slop_decoder u_decoder1 (
      .instr_i (ifid1_instr_q),
      .ctrl_o  (id1_ctrl),
      .imm_o   (id1_imm),
      .rs1_o   (id1_rs1),
      .rs2_o   (id1_rs2),
      .rd_o    (id1_rd)
  );
  assign {id1_uses_rs2, id1_uses_rs1} = f_uses(ifid1_instr_q[6:0], id1_ctrl);
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic f_alu(input logic [6:0] op, input slop_pkg::ctrl_t c);
    f_alu = c.valid && !c.muldiv && !c.bext &&
            ((op == 7'b0010011) || (op == 7'b0011011) || (op == 7'b0110011) ||
             (op == 7'b0111011) || (op == 7'b0110111) || (op == 7'b0010111));
  endfunction
  function automatic logic f_pairs(input logic [6:0] op, input slop_pkg::ctrl_t c);
    f_pairs = c.valid && !c.vec && !(c.muldiv && c.funct3[2]) &&
              ((op == 7'b0010011) || (op == 7'b0011011) || (op == 7'b0110011) ||
               (op == 7'b0111011) || (op == 7'b0110111) || (op == 7'b0010111) ||
               (op == 7'b0000011) || (op == 7'b0000111) ||   // loads
               (op == 7'b0100011) || (op == 7'b0100111) ||   // stores
               (op == 7'b1100011) || (op == 7'b1101111) || (op == 7'b1100111));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  logic id_alu, id1_alu, id_dep, stall1, id_swap;
  assign id_alu = f_alu(ifid_instr_q[6:0], id_ctrl);
  assign id1_alu = f_alu(ifid1_instr_q[6:0], id1_ctrl);
  // The younger one reads or writes what the older one writes.
  assign id_dep = id_ctrl.reg_write && (id_rd != 5'd0) &&
                  ((id1_uses_rs1 && (id1_rs1 == id_rd)) ||
                   (id1_uses_rs2 && (id1_rs2 == id_rd)) ||
                   (id1_ctrl.reg_write && (id1_rd == id_rd)));
  assign pair = Dual && ifid_valid_q && ifid1_valid_q && !ifid_exc_q && !irq_valid &&
                f_pairs(ifid_instr_q[6:0], id_ctrl) &&
                f_pairs(ifid1_instr_q[6:0], id1_ctrl) &&
                (id_alu || id1_alu) && !id_dep && !stall1;
  // The older one is the ALU instruction and takes the second lane.
  // Without a pair it goes to lane 0 as always; it then reads no FP
  // register, so the FP read addresses may follow id_swap alone.
  assign id_swap = Dual && ifid1_valid_q && id_alu && !id1_alu;

  // What goes to lane 0.
  slop_pkg::ctrl_t is_ctrl;
  logic        is_from1;
  logic [63:0] is_imm, is_rs1_val, is_rs2_val;
  logic [4:0]  is_rs1, is_rs2, is_rs3, is_rd;
  assign is_from1 = pair && id_swap;
  assign is_ctrl = is_from1 ? id1_ctrl : id_ctrl;
  assign is_imm = is_from1 ? id1_imm : id_imm;
  assign is_rs1 = is_from1 ? id1_rs1 : id_rs1;
  assign is_rs2 = is_from1 ? id1_rs2 : id_rs2;
  assign is_rd = is_from1 ? id1_rd : id_rd;
  assign is_rs3 = id_swap ? ifid1_instr_q[31:27] : ifid_instr_q[31:27];

  // ID/EX register
  logic        idex_valid_q;
  logic [63:0] idex_pc_q;
  slop_pkg::ctrl_t idex_ctrl_q;
  logic [63:0] idex_imm_q;
  logic [31:0] idex_instr_q;  // for illegal-instruction tval in EX
  logic [63:0] idex_rs1_q, idex_rs2_q;
  logic [63:0] idex_frs1_q, idex_frs2_q, idex_frs3_q;
  logic [4:0]  idex_rs1_addr_q, idex_rs2_addr_q, idex_rd_q;
  logic [4:0]  idex_rs3_addr_q;
  logic        idex_exc_q;
  logic [63:0] idex_cause_q, idex_tval_q;
  logic        idex_rvc_q;
  logic        idex_pred_q;
  logic [63:0] idex_ptgt_q;

  // Lane 1 (#58): a plain ALU instruction. valid implies that lane 0
  // is valid in the same stage; old = it comes before lane 0's.
  logic        idex1_valid_q, idex1_old_q;
  logic [63:0] idex1_pc_q, idex1_imm_q, idex1_rs1_q, idex1_rs2_q;
  logic [4:0]  idex1_rs1_addr_q, idex1_rs2_addr_q, idex1_rd_q;
  slop_pkg::alu_op_e idex1_alu_op_q;
  logic        idex1_word_q, idex1_src_imm_q, idex1_a_pc_q;
  logic        exmem1_valid_q, exmem1_old_q;
  logic [63:0] exmem1_result_q;
  logic [4:0]  exmem1_rd_q;
  logic        memwb1_valid_q, memwb1_old_q;
  logic [63:0] memwb1_result_q;
  logic [4:0]  memwb1_rd_q;

  // FP sources of the ID instruction (from the decoder ctrl).
  logic [4:0] id_rs3;
  assign id_rs3 = ifid_instr_q[31:27];
  // One cycle behind a write of a privileged CSR (address bits 9:8
  // are its privilege level; user CSRs cannot change an interrupt).
  assign csr_stall = ifid_valid_q && ex_csr_write && (idex_imm_q[9:8] != 2'b00);
  assign stall = lu_stall || csr_stall || mul_stall || cry_stall;
  // A multiply (#135) has the low half ready at the end of MEM, like a
  // load, so a reader waits one cycle. The high half is ready in WB:
  // its reader waits here until then and takes it through the WB-to-ID
  // bypass, so it never needs forwarding to EX.
  logic idex_mul, exmem_mul, exmem_mulh, memwb_mulh_q;
  assign idex_mul = (MuldivComb == 0) && idex_valid_q && !idex_exc_q &&
                    idex_ctrl_q.muldiv && !idex_ctrl_q.funct3[2];
  assign exmem_mul = (MuldivComb == 0) && exmem_valid_q && !exmem_exc_q &&
                     exmem_ctrl_q.muldiv && !exmem_ctrl_q.funct3[2];
  assign exmem_mulh = exmem_mul && (exmem_ctrl_q.funct3[1:0] != 2'b00);
  // The same for the instructions of slop_crypto_pipe (#207): ready at
  // the end of MEM, or in WB (exmem_cryh).
  logic idex_cry, exmem_cry, exmem_cryh, memwb_cryh_q;
  assign idex_cry = idex_valid_q && !idex_exc_q && idex_ctrl_q.bext &&
                    slop_bext_pkg::bop_pipe(idex_ctrl_q.bext_op[5:0]);
  assign exmem_cry = exmem_valid_q && !exmem_exc_q && exmem_ctrl_q.bext &&
                     slop_bext_pkg::bop_pipe(exmem_ctrl_q.bext_op[5:0]);
  assign exmem_cryh = exmem_cry && slop_bext_pkg::bop_wb(exmem_ctrl_q.bext_op[5:0]);
  // Loads, multiplies and crypto are only ever in lane 0.
  function automatic logic f_hit(input logic [1:0] uses, input logic [4:0] rs1,
                                 input logic [4:0] rs2, input logic [4:0] rd);
    f_hit = (rd != 5'd0) && ((uses[0] && (rd == rs1)) || (uses[1] && (rd == rs2)));
  endfunction
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic f_fp_hit(input slop_pkg::ctrl_t c, input logic [4:0] rs1,
                                    input logic [4:0] rs2, input logic [4:0] rs3,
                                    input logic [4:0] rd);
    f_fp_hit = (c.fp_rs1 && (rd == rs1)) || (c.fp_rs2 && (rd == rs2)) ||
               (c.fp_op && (c.fpu_op >= 5'd12) && (c.fpu_op <= 5'd15) && (rd == rs3));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  logic idex_load;
  assign idex_load = idex_valid_q && idex_ctrl_q.mem_read && !idex_exc_q;
  // What ID reads is written by EX, by MEM (id1: the younger one).
  logic id_hit_ex, id_hit_mem, id1_hit_ex, id1_hit_mem;
  assign id_hit_ex = f_hit({id_uses_rs2, id_uses_rs1}, id_rs1, id_rs2, idex_rd_q);
  assign id_hit_mem = f_hit({id_uses_rs2, id_uses_rs1}, id_rs1, id_rs2, exmem_rd_q);
  assign id1_hit_ex = f_hit({id1_uses_rs2, id1_uses_rs1}, id1_rs1, id1_rs2, idex_rd_q);
  assign id1_hit_mem = f_hit({id1_uses_rs2, id1_uses_rs1}, id1_rs1, id1_rs2, exmem_rd_q);
  assign mul_stall = ifid_valid_q && !ifid_exc_q &&
      ((idex_mul && id_hit_ex) || (exmem_mulh && id_hit_mem));
  assign cry_stall = ifid_valid_q && !ifid_exc_q &&
      ((idex_cry && id_hit_ex) || (exmem_cryh && id_hit_mem));
  assign lu_stall = idex_load && ifid_valid_q && !ifid_exc_q &&
      (idex_ctrl_q.fp_rd ? f_fp_hit(id_ctrl, id_rs1, id_rs2, id_rs3, idex_rd_q)
                         : id_hit_ex);
  // The younger instruction would have to wait: the older issues alone.
  assign stall1 =
      ((idex_mul || idex_cry) && id1_hit_ex) ||
      ((exmem_mulh || exmem_cryh) && id1_hit_mem) ||
      (idex_load &&
       (idex_ctrl_q.fp_rd ? f_fp_hit(id1_ctrl, id1_rs1, id1_rs2, 5'd0, idex_rd_q)
                          : id1_hit_ex));

  // ------------------------------------------------------------
  // EX stage
  // ------------------------------------------------------------
  logic [63:0] ex_rs1, ex_rs2;
  logic [63:0] alu_a, alu_b, alu_result, muldiv_result;
  logic [63:0] ex_result;
  logic        branch_taken;
  logic        ex_misalign, ex_illegal, fp_illegal;
  logic        ex_exc;
  logic [63:0] ex_cause, ex_tval;
  logic        ex_ret, ex_serialize;

  // EX/MEM register
  logic        exmem_valid_q;
  logic [63:0] exmem_pc_q;
  /* verilator lint_off UNUSEDSIGNAL */
  slop_pkg::ctrl_t exmem_ctrl_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] exmem_result_q;
  logic [63:0] exmem_addr_q;
  logic [63:0] exmem_store_data_q;
  logic          exmem_vm_q;        // vector mask-enable bit
  logic [4:0]    exmem_vs2_q;       // index group register (indexed LS)
  logic [63:0]   exmem_vec_stride_q; // stride scalar (strided LS)
  logic [2:0]    exmem_vec_nf_q;    // nf field (whole-register LS)
  logic [4:0]  exmem_rd_q;
  logic        exmem_exc_q;
  logic [63:0] exmem_cause_q, exmem_tval_q;

  // MEM/WB register
  logic        memwb_valid_q;
  logic [63:0] memwb_pc_q;
  logic [63:0] memwb_result_q;
  logic [4:0]  memwb_rd_q;
  logic        memwb_reg_write_q;
  logic        memwb_fp_write_q;
  logic        memwb_exc_q;
  logic [63:0] memwb_cause_q, memwb_tval_q;

  logic        wb_write;
  // A vector arithmetic op holds EX (front stages frozen,
  // bubbles into EX/MEM) from the cycle it reaches EX until
  // the element-serial vector unit reports done; see the
  // vector datapath section below (vec_ex_stall is
  // forward-declared at the top of the module).
  assign wb_write = memwb_valid_q && memwb_reg_write_q && !memwb_exc_q;
  logic [63:0] mul_lo, mul_hi, cry_lo, cry_hi, wb_result;
  assign wb_result = memwb_mulh_q ? mul_hi : memwb_cryh_q ? cry_hi : memwb_result_q;
  logic        wb_fp_write;
  assign wb_fp_write = memwb_valid_q && memwb_fp_write_q &&
                       !memwb_exc_q;
  assign trap_fire = memwb_valid_q && memwb_exc_q;
  // Instructions leaving WB. Lane 1's, if older than a trapping
  // instruction, retires as the trap is taken.
  logic retire0, retire1;
  assign retire0 = memwb_valid_q && !memwb_exc_q && !mem_stall;
  assign retire1 = memwb1_valid_q && (memwb_exc_q ? (memwb1_old_q && trap_take)
                                                  : !mem_stall);
  assign trap_take = trap_fire && !trap_halt_i;
  assign freeze = trap_fire && trap_halt_i;
  assign trap_o = trap_fire;
  assign trap_cause_o = memwb_cause_q;
  assign trap_pc_o = memwb_pc_q;

  // Lane 1 writes back unless it comes after a trapping instruction.
  logic wb1_write;
  assign wb1_write = memwb1_valid_q && (memwb1_old_q || !memwb_exc_q);
  logic [3:0][4:0]  rf_ra;
  logic [3:0][63:0] rf_rd, rf_byp;
  assign rf_ra = {id1_rs2, id1_rs1, id_rs2, id_rs1};
  slop_regfile #(.LVT(FPGA_TIMING)) u_regfile (
      .clk_i   (clk_i),
      .we_i    ({wb1_write, wb_write && !freeze}),
      .waddr_i ({memwb1_rd_q, memwb_rd_q}),
      .wdata_i ({memwb1_result_q, wb_result}),
      .raddr_i (rf_ra),
      .rdata_o (rf_rd)
  );
  // WB-to-ID bypass (the lanes never write the same register at once).
  always_comb begin
    for (int p = 0; p < 4; p++) begin
      if (wb_write && (memwb_rd_q != 5'd0) && (memwb_rd_q == rf_ra[p]))
        rf_byp[p] = wb_result;
      else if (wb1_write && (memwb1_rd_q != 5'd0) && (memwb1_rd_q == rf_ra[p]))
        rf_byp[p] = memwb1_result_q;
      else
        rf_byp[p] = rf_rd[p];
    end
  end
  assign is_rs1_val = is_from1 ? rf_byp[2] : rf_byp[0];
  assign is_rs2_val = is_from1 ? rf_byp[3] : rf_byp[1];

  logic [63:0] frf_rs1, frf_rs2, frf_rs3;
  logic [63:0] id_frs1_val, id_frs2_val, id_frs3_val;
  logic [4:0]  frf_ra1, frf_ra2;
  assign frf_ra1 = id_swap ? id1_rs1 : id_rs1;
  assign frf_ra2 = id_swap ? id1_rs2 : id_rs2;
  slop_fpregfile u_fpregfile (
      .clk_i     (clk_i),
      .we_i      (wb_fp_write && !freeze),
      .waddr_i   (memwb_rd_q),
      .wdata_i   (memwb_result_q),
      .raddr1_i  (frf_ra1),
      .raddr2_i  (frf_ra2),
      .raddr3_i  (is_rs3),
      .rdata1_o  (frf_rs1),
      .rdata2_o  (frf_rs2),
      .rdata3_o  (frf_rs3)
  );
  assign id_frs1_val = (wb_fp_write && (memwb_rd_q == frf_ra1))
                       ? memwb_result_q : frf_rs1;
  assign id_frs2_val = (wb_fp_write && (memwb_rd_q == frf_ra2))
                       ? memwb_result_q : frf_rs2;
  assign id_frs3_val = (wb_fp_write && (memwb_rd_q == is_rs3))
                       ? memwb_result_q : frf_rs3;

  logic [63:0] ex_frs1, ex_frs2, ex_frs3;
  always_comb begin
    if (exmem_valid_q && exmem_ctrl_q.fp_rd &&
        !exmem_ctrl_q.mem_read && !exmem_exc_q &&
        (exmem_rd_q == idex_rs1_addr_q))
      ex_frs1 = exmem_result_q;
    else if (wb_fp_write && (memwb_rd_q == idex_rs1_addr_q))
      ex_frs1 = memwb_result_q;
    else
      ex_frs1 = idex_frs1_q;
    if (exmem_valid_q && exmem_ctrl_q.fp_rd &&
        !exmem_ctrl_q.mem_read && !exmem_exc_q &&
        (exmem_rd_q == idex_rs2_addr_q))
      ex_frs2 = exmem_result_q;
    else if (wb_fp_write && (memwb_rd_q == idex_rs2_addr_q))
      ex_frs2 = memwb_result_q;
    else
      ex_frs2 = idex_frs2_q;
    if (exmem_valid_q && exmem_ctrl_q.fp_rd &&
        !exmem_ctrl_q.mem_read && !exmem_exc_q &&
        (exmem_rd_q == idex_rs3_addr_q))
      ex_frs3 = exmem_result_q;
    else if (wb_fp_write && (memwb_rd_q == idex_rs3_addr_q))
      ex_frs3 = memwb_result_q;
    else
      ex_frs3 = idex_frs3_q;
  end

  // Forwarding to EX, for both lanes' operands, from both lanes in MEM
  // and WB. MEM is the younger stage and wins; within a stage at most
  // one lane matches.
  logic [3:0][4:0]  fw_a;
  logic [3:0][63:0] fw_held, fw_val;
  logic             fw_m0, fw_m1, fw_w0, fw_w1;
  logic [63:0]      ex1_rs1, ex1_rs2, alu1_result;
  assign fw_a = {idex1_rs2_addr_q, idex1_rs1_addr_q, idex_rs2_addr_q, idex_rs1_addr_q};
  assign fw_held = {idex1_rs2_q, idex1_rs1_q, idex_rs2_q, idex_rs1_q};
  assign fw_m0 = exmem_valid_q && exmem_ctrl_q.reg_write && !exmem_ctrl_q.mem_read &&
                 !exmem_exc_q && (exmem_rd_q != 5'd0);
  assign fw_m1 = exmem1_valid_q && (exmem1_rd_q != 5'd0);
  assign fw_w0 = wb_write && (memwb_rd_q != 5'd0);
  assign fw_w1 = wb1_write && (memwb1_rd_q != 5'd0);
  always_comb begin
    for (int p = 0; p < 4; p++) begin
      if (fw_m0 && (exmem_rd_q == fw_a[p]))        fw_val[p] = exmem_result_q;
      else if (fw_m1 && (exmem1_rd_q == fw_a[p]))  fw_val[p] = exmem1_result_q;
      else if (fw_w0 && (memwb_rd_q == fw_a[p]))   fw_val[p] = memwb_result_q;
      else if (fw_w1 && (memwb1_rd_q == fw_a[p]))  fw_val[p] = memwb1_result_q;
      else                                         fw_val[p] = fw_held[p];
    end
  end
  assign {ex1_rs2, ex1_rs1, ex_rs2, ex_rs1} = fw_val;

  slop_alu u_alu1 (
      .op_i      (idex1_alu_op_q),
      .word_op_i (idex1_word_q),
      .a_i       (idex1_a_pc_q ? idex1_pc_q : ex1_rs1),
      .b_i       (idex1_src_imm_q ? idex1_imm_q : ex1_rs2),
      .result_o  (alu1_result)
  );

  assign alu_a = idex_ctrl_q.alu_a_pc ? idex_pc_q : ex_rs1;
  assign alu_b = idex_ctrl_q.alu_src_imm ? idex_imm_q : ex_rs2;

  slop_alu u_alu (
      .op_i      (idex_ctrl_q.alu_op),
      .word_op_i (idex_ctrl_q.word_op),
      .a_i       (alu_a),
      .b_i       (alu_b),
      .result_o  (alu_result)
  );

  logic [2:0]  csr_frm;
  logic [1:0]  csr_fs;
  logic [63:0] fpu_result;
  logic [4:0]  fpu_flags;
  logic [2:0]  fpu_rm;
  assign fpu_rm = (idex_ctrl_q.funct3 == 3'b111) ? csr_frm
                                                 : idex_ctrl_q.funct3;
  // ---- EX-stage multi-cycle units (generic handshake) ----
  // A unit with req && !done holds EX (ex_mc_busy): IF/ID/EX
  // keep their contents, a bubble enters EX/MEM, and older
  // instructions in MEM/WB drain normally. The result is
  // consumed (ack) on the cycle EX advances; a trap squashes
  // the unit (kill). See docs/CORE.md "EX-stage multi-cycle
  // units". A new unit adds its req && !done term to
  // ex_mc_busy and uses the same ack/kill.
  // M unit (slop_muldiv_mc): DIV*/REM* 2 EX cycles (x/0,
  // overflow) or 3..35 (operand-dependent). MUL* do not hold EX
  // (slop_mul_pipe).
  // FPGA_TIMING (#53): the requests drop ex_illegal. For an FP op it
  // equals fp_illegal and for an M op it is 0 (the CSR, system,
  // vector, FP and M decode classes are disjoint), but the netlist
  // form also carries the CSR checks and, through them, MEM's
  // exception/stall verdict into the FPU and M unit.
  if (FPGA_TIMING) begin : g_mc_req
    assign fpu_req = idex_valid_q && idex_ctrl_q.fp_op && !idex_exc_q &&
                     !fp_illegal;
    assign muldiv_req = idex_valid_q && idex_ctrl_q.muldiv && !idex_exc_q &&
                        !idex_mul;
  end else begin : g_mc_req_off
    assign fpu_req = idex_valid_q && idex_ctrl_q.fp_op && !idex_exc_q &&
                     !ex_illegal;
    assign muldiv_req = idex_valid_q && idex_ctrl_q.muldiv && !idex_exc_q &&
                        !idex_mul && !ex_illegal;
  end
  assign ex_mc_busy = (fpu_req && !fpu_done) ||
                      (muldiv_req && !muldiv_done);
  // EX holds for a busy multi-cycle unit or the vector unit.
  // The vector unit keeps its own start/ack handshake. It and
  // a scalar FP op only ever serve the instruction in EX
  // (vector and FP-scalar decodes are disjoint), so the FPU is
  // free for the vector unit's FP sub-steps while it is busy
  // (asserted in simulation after vec_commit).
  // minstret counts in WB. A CSR access to it (or to mcountinhibit)
  // waits in EX until every older instruction has been counted. The
  // block timer (0xCC0) needs no wait: its value is the cycle in which
  // the read leaves EX, and a busy unit or a pending memory access of an
  // older instruction holds it there.
  assign ex_ir_wait = idex_valid_q && idex_ctrl_q.csr && !idex_exc_q &&
                      ((idex_imm_q[11:0] == 12'hB02) || (idex_imm_q[11:0] == 12'hC02) ||
                       (idex_imm_q[11:0] == 12'h320)) &&
                      (exmem_valid_q || memwb_valid_q);
  assign ex_hold = vec_ex_stall || ex_mc_busy || ex_ir_wait;
  // EX contents move to EX/MEM this cycle.
  assign ex_advance = !trap_take && !freeze && !mem_stall && !ex_hold;

  // The vector unit runs its FP element sub-steps on this FPU
  // (vfpu_*): while the unit is busy the FPU serves only it
  // (no scalar FP op can be in EX then), and the vector unit
  // takes each result the cycle it completes.
  logic        vfpu_req, vfpu_fmt_d, vfpu_strm, vfpu_sdone;
  logic [4:0]  vfpu_op;
  logic [2:0]  vfpu_rm;
  logic [63:0] vfpu_a, vfpu_b, vfpu_c, vfpu_result;
  logic [1:0]  vfpu_aux;
  logic        vec_busy;
  logic        vmul_req;
  logic [1:0]  vmul_sgn;
  logic [63:0] vmul_a, vmul_b;
  logic [127:0] vmul_prod;
  slop_fpu u_fpu (
      .clk_i     (clk_i),
      .rst_ni    (rst_ni),
      .req_i     (vec_busy ? vfpu_req : fpu_req),
      .strm_i    (vfpu_strm),
      .strm_done_o (vfpu_sdone),
      .ack_i     (vec_busy || ex_advance),
      .kill_i    (trap_take),
      .done_o    (fpu_done),
      .op_i      (vec_busy ? vfpu_op : idex_ctrl_q.fpu_op),
      .fmt_d_i   (vec_busy ? vfpu_fmt_d : idex_ctrl_q.fmt_d),
      .rm_i      (vec_busy ? vfpu_rm : fpu_rm),
      .a_i       (vec_busy ? vfpu_a :
                  (idex_ctrl_q.fp_rs1 ? ex_frs1 : ex_rs1)),
      .b_i       (vec_busy ? vfpu_b : ex_frs2),
      .c_i       (vec_busy ? vfpu_c : ex_frs3),
      .aux_i     (vec_busy ? vfpu_aux : idex_ctrl_q.fpu_aux),
      .result_o  (fpu_result),
      .late_o    (vfpu_result),
      .flags_o   (fpu_flags)
  );
  // FP instructions need FS != Off; dynamic rounding mode must
  // name a real mode (static bad rms are illegal at decode).
  assign fp_illegal = (idex_ctrl_q.fp && (csr_fs == 2'b00)) ||
                      (idex_ctrl_q.fp_rm &&
                       (idex_ctrl_q.funct3 == 3'b111) &&
                       (csr_frm > 3'd4));
  logic csr_fflags_we, fp_dirty_ex, fp_dirty_mem, fp_dirty;
  // !mem_exc on every EX-committed side effect: an older
  // instruction already carrying an exception in MEM must take
  // its trap before this instruction writes architectural state
  // (OpenSBI's mtvec restore right after a trapping CSR probe
  // otherwise beats the in-flight trap to the vector).
  // fpu_done: flags commit once, on the cycle the FP op leaves EX.
  assign csr_fflags_we = idex_valid_q && idex_ctrl_q.fp_op &&
                         !idex_exc_q && !ex_illegal && !trap_fire &&
                         !mem_exc && !mem_stall && fpu_done;
  // Compares and conversions to integer change only fflags.
  assign fp_dirty_ex = (csr_fflags_we &&
                        (idex_ctrl_q.fp_rd || (fpu_flags != 5'd0))) ||
                       vec_fflags_we;
  assign fp_dirty_mem = exmem_valid_q && exmem_ctrl_q.fp_rd &&
                        exmem_ctrl_q.mem_read && !exmem_exc_q &&
                        !mem_exc && !mem_stall;
  assign fp_dirty = fp_dirty_ex || fp_dirty_mem;
  // The same load seen without the end-of-MEM verdict (registered
  // state only): a CSR op in EX commits only when the load leaves MEM
  // without a trap, and re-reads until then (#82).
  logic fp_load_pend;
  assign fp_load_pend = exmem_valid_q && exmem_ctrl_q.fp_rd &&
                        exmem_ctrl_q.mem_read && !exmem_exc_q;

  // Vector datapath: arithmetic/permutation/mask ops run in
  // the element-serial vector unit (slop_vec) while the
  // instruction holds EX. The unit starts only once every
  // older instruction is known not to trap (the same !mem_exc
  // / !mem_stall / !trap_fire gating as CSR writes) and no
  // vector load/store is in MEM, so its element-by-element
  // VRF writes are precise; front stages freeze and EX/MEM
  // takes bubbles until done, then the op leaves EX and its
  // CSR side effects (vxsat, fflags, vstart := 0, VS dirty)
  // commit in that cycle. Interrupts wait for the op to end
  // (they are injected in ID, which is frozen meanwhile).
  logic [1:0]    csr_vec_vs;
  /* verilator lint_off UNUSEDSIGNAL */  // vtype[62:8] read zero
  logic [63:0]   csr_vtype;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]   csr_vl, csr_vstart, csr_vset_vl;
  logic [63:0]   vec_scalar;
  logic          vec_illegal;
  logic          ex_vstart0_op;  // illegal when vstart != 0
  logic [2:0]    vec_wlmul;
  logic [63:0]   vset_avl, vset_vtype_raw, vec_vlmax;
  logic [1:0]    csr_vxrm;
  logic          vset_en, vec_sat;
  logic [4:0]    vec_fflags;
  logic          vec_unit_op, vec_done, vec_start, vec_commit;
  logic          vls_is;  // MEM holds a vector load/store
  // EX holds an instruction the vector unit executes.
  assign vec_unit_op = idex_valid_q && idex_ctrl_q.vec &&
                       !idex_ctrl_q.vset &&
                       !idex_ctrl_q.mem_read && !idex_ctrl_q.mem_write &&
                       !idex_exc_q && !vec_illegal;
  assign vec_start = vec_unit_op && !vec_busy && !trap_fire &&
                     !mem_exc && !mem_stall && !vls_is;
  // A CSR access or vset in EX is held for as long as a
  // vector load/store occupies MEM (the whole pipeline is
  // frozen by mem_stall until its last cycle anyway; this
  // adds that last cycle), so it observes the vstart/vl
  // updates that commit on the load/store's final edge. So is
  // an op whose legality depends on vstart (ex_vstart0_op): a
  // legal one waits for vec_start anyway, but one judged
  // illegal on the old vstart must not trap on it.
  assign vec_ex_stall = (vec_unit_op && !vec_done) ||
                        (idex_valid_q && !idex_exc_q && vls_is &&
                         (idex_ctrl_q.csr || idex_ctrl_q.vset ||
                          (idex_ctrl_q.vec && ex_vstart0_op)));
  assign vec_commit = vec_unit_op && vec_done && !trap_fire &&
                      !mem_exc && !mem_stall;
`ifndef SYNTHESIS
  // The FPU, the M unit and the vector unit are never in
  // flight together: each serves only the instruction in EX
  // (fp_op, muldiv and vec decodes are disjoint) and returns to
  // idle when that instruction leaves EX or is killed.
  logic vec_busy_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) vec_busy_q <= 1'b0;
    else         vec_busy_q <= vec_busy;
  end
  // Checks are armed by the first reset edge: before reset the
  // state is arbitrary (e.g. under +verilator+rand+reset+2).
  logic chk_armed;
  initial chk_armed = 1'b0;
  always @(posedge clk_i or negedge rst_ni) if (!rst_ni) chk_armed <= 1'b1;
  always_ff @(posedge clk_i) if (chk_armed) begin
    if (vec_busy && fpu_req)
      $error("slop_core: FPU request while the vector unit is busy");
    if (fpu_req && vec_unit_op)
      $error("slop_core: FP and vector op in EX together");
    if (vec_busy && muldiv_req)
      $error("slop_core: M-unit request while the vector unit is busy");
    if (muldiv_req && (vec_unit_op || fpu_req))
      $error("slop_core: M-unit op in EX together with an FP/vector op");
    // Unit state (hierarchical, simulation only): a non-idle
    // unit means an operation is in flight or its result held.
    // The vector unit drives the FPU only while busy.
    if ((u_fpu.state_q != u_fpu.S_IDLE) && muldiv_req)
      $error("slop_core: FPU in flight with the M unit");
    if (vfpu_req && !vec_busy)
      $error("slop_core: vector FPU request while the unit is idle");
    // The FPU is shared: a vector op starts only on an idle FPU,
    // the vector unit always takes its results (never HOLD), and
    // hands the FPU back idle when it finishes.
    if (vec_start && (u_fpu.state_q != u_fpu.S_IDLE))
      $error("slop_core: vector op starts with the FPU busy");
    if (vec_busy && (u_fpu.state_q == u_fpu.S_HOLD))
      $error("slop_core: FPU parked in HOLD while the vector unit is busy");
    if (vec_busy_q && !vec_busy && (u_fpu.state_q != u_fpu.S_IDLE))
      $error("slop_core: vector unit finished with the FPU not idle");
    // The direction predictor counts the branches on their way to EX. One
    // that carries a trap (an interrupt) leaves the count when that is taken.
    if (!ifid_valid_q && !ifid1_valid_q && !idex_valid_q &&
        !(exmem_valid_q && exmem_exc_q) && !trap_fire &&
        (u_fetch.u_bpred.next_q != u_fetch.u_bpred.g_in_order.ex_q))
      $error("slop_core: the predictor waits for a branch that was thrown away");
    // The same for the jump predictor: path, return stack, jump numbers.
    if (!ifid_valid_q && !ifid1_valid_q && !idex_valid_q &&
        !(exmem_valid_q && exmem_exc_q) && !trap_fire && !u_fetch.u_jpred.fresh &&
        (({u_fetch.u_jpred.path, u_fetch.u_jpred.if_q.no} != u_fetch.u_jpred.g_in_order.ex_q) ||
         (u_fetch.u_jpred.g_in_order.if_stack_q != u_fetch.u_jpred.g_in_order.ex_stack_q)))
      $error("slop_core: the jump predictor counts a jump that was thrown away");
  end
  // The multi-cycle M unit's state exists only with COMB = 0 (the
  // legacy single-cycle mode has none). S_IDLE is encoding 0 (the
  // enum item itself is not referenced: Verilator 5.020 fails on a
  // hierarchical enum-item reference inside a generate block).
  if (MuldivComb == 0) begin : g_md_inflight_chk
    always_ff @(posedge clk_i) begin
      if (chk_armed && (|u_muldiv.g_mc.state_q) &&
          (fpu_req || vec_busy || (u_fpu.state_q != u_fpu.S_IDLE)))
        $error("slop_core: M unit in flight with the FPU/vector unit");
    end
  end
  // FPGA_TIMING (#53) step 1: the FP/M requests equal main's form,
  // and a CSR op whose read-only check saw the write intent without
  // csr_we leaves EX only ahead of an older trap (an exception in
  // MEM), which flushes it the next cycle.
  if (FPGA_TIMING) begin : g_fpga_req_chk
    logic csr_intent_only_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) csr_intent_only_q <= 1'b0;
      else csr_intent_only_q <= ex_advance && idex_valid_q &&
                                idex_ctrl_q.csr && !idex_exc_q &&
                                csr_wr_intent && !csr_we;
    end
    always_ff @(posedge clk_i) begin
      if (chk_armed &&
          ((fpu_req != (idex_valid_q && idex_ctrl_q.fp_op && !idex_exc_q &&
                        !ex_illegal)) ||
           (muldiv_req != (idex_valid_q && idex_ctrl_q.muldiv &&
                           !idex_exc_q && !idex_mul && !ex_illegal))))
        $error("slop_core: FP/M request differs from the ex_illegal form");
      if (chk_armed && csr_intent_only_q && !trap_fire)
        $error("slop_core: CSR op left EX on its write intent without a trap");
    end
  end
`endif
  // FP vector ops accrue fflags and dirty FS on commit.
  assign vec_fflags_we = vec_commit &&
      (idex_ctrl_q.bext_op >= VOP_FBIN) &&
      (idex_ctrl_q.bext_op <= VOP_FMVFS);
  // VLMAX for the execution unit (same formula as the CSR
  // vset logic): group bits / SEW.
  always_comb begin
    logic [63:0] group_bits;
    unique case (csr_vtype[2:0])
      3'd1: group_bits = 64'd1024;
      3'd2: group_bits = 64'd2048;
      3'd3: group_bits = 64'd4096;
      3'd5: group_bits = 64'd64;
      3'd6: group_bits = 64'd128;
      3'd7: group_bits = 64'd256;
      default: group_bits = 64'd512;
    endcase
    vec_vlmax = group_bits >> (csr_vtype[5:3] + 3'd3);
  end
  // Legality, judged in EX (ex_vstart0_op: see vec_ex_stall).
  slop_vlegal u_vlegal (
      .ctrl_i    (idex_ctrl_q),
      .instr_i   (idex_instr_q),
      .imm_i     (idex_imm_q[7:0]),
      .rd_i      (idex_rd_q),
      .vill_i    (csr_vtype[63]),
      .sew_i     (csr_vtype[5:3]),
      .lmul_i    (csr_vtype[2:0]),
      .vstart_i  (csr_vstart),
      .vs_i      (csr_vec_vs),
      .fs_i      (csr_fs),
      .frm_i     (csr_frm),
      .illegal_o (vec_illegal),
      .vstart0_o (ex_vstart0_op)
  );
  // RVV vector-scalar FP operand: with SEW=32 an f register that
  // does not hold a NaN-boxed single is read as the canonical NaN
  // (RVV 1.0 sec. 13 / "NaN boxing"), for every .vf form, including
  // the moves, merges and slides that bypass the FPU (vfmv.v.f,
  // vfmv.s.f, vfmerge.vfm, vfslide1up/down.vf).
  logic [63:0] vec_frs1;
  assign vec_frs1 = ((csr_vtype[5:3] == 3'd2) &&
                     (ex_frs1[63:32] != 32'hffff_ffff))
                    ? 64'hffff_ffff_7fc0_0000 : ex_frs1;
  // vmv<nr>r.v register count (log2) for the vector unit.
  assign vec_wlmul = (idex_instr_q[19:15] == 5'd1) ? 3'd1 :
                     (idex_instr_q[19:15] == 5'd3) ? 3'd2 :
                     (idex_instr_q[19:15] == 5'd7) ? 3'd3 : 3'd0;
  assign vset_avl = (idex_ctrl_q.fpu_aux == 2'd1)
      ? {59'd0, idex_instr_q[19:15]} : ex_rs1;
  assign vset_vtype_raw = (idex_ctrl_q.fpu_aux == 2'd0)
      ? {53'd0, idex_instr_q[30:20]} :
      (idex_ctrl_q.fpu_aux == 2'd1)
      ? {54'd0, idex_instr_q[29:20]} : ex_rs2;
  assign vset_en = idex_valid_q && idex_ctrl_q.vset && !idex_exc_q &&
                   !vec_illegal && !trap_fire && !mem_exc && !mem_stall &&
                   !vec_ex_stall;

  // Banked VRF: three synchronous-read word ports and one
  // byte-masked write port, owned by the MEM vector LS
  // sequencer while a vector load/store is in MEM and by the
  // vector unit otherwise (the unit never runs then).
  logic          vrf_re_a, vrf_re_b, vrf_re_c, vrf_we;
  logic [7:0]    vrf_ra_a, vrf_ra_b, vrf_ra_c, vrf_wa, vrf_wbe;
  logic [63:0]   vrf_rd_a, vrf_rd_b, vrf_rd_c, vrf_wd;
  logic [511:0]  vec_v0;
  logic          vu_re_a, vu_re_b, vu_re_c, vu_we;
  logic          vu_ld_a, vu_ld_b, vu_ld_c;
  logic [2:0]    vu_same;
  logic [7:0]    vu_ra_a, vu_ra_b, vu_ra_c, vu_wa, vu_wbe;
  logic [63:0]   vu_wd;
  logic          vls_re_a, vls_re_c, vls_vrf_we;
  logic [7:0]    vls_ra_a, vls_ra_c, vls_vrf_wa, vls_vrf_wbe;
  logic [63:0]   vls_vrf_wd;
  assign vrf_re_a = vls_is ? vls_re_a : vu_re_a;
  assign vrf_ra_a = vls_is ? vls_ra_a : vu_ra_a;
  assign vrf_re_b = vls_is ? 1'b0 : vu_re_b;
  assign vrf_ra_b = vu_ra_b;
  assign vrf_re_c = vls_is ? vls_re_c : vu_re_c;
  assign vrf_ra_c = vls_is ? vls_ra_c : vu_ra_c;
  assign vrf_we = vls_is ? vls_vrf_we : vu_we;
  assign vrf_wa = vls_is ? vls_vrf_wa : vu_wa;
  assign vrf_wbe = vls_is ? vls_vrf_wbe : vu_wbe;
  assign vrf_wd = vls_is ? vls_vrf_wd : vu_wd;
  // VRF output-register loads (VRF_OREG): the LS sequencer never
  // stalls a word in flight (it waits in VLS_RW), so it loads every
  // cycle; the vector unit drives its own.

  slop_vregfile u_vregfile (
      .clk_i     (clk_i),
      .re_a_i    (vrf_re_a),
      .raddr_a_i (vrf_ra_a),
      .rdata_a_o (vrf_rd_a),
      .re_b_i    (vrf_re_b),
      .raddr_b_i (vrf_ra_b),
      .rdata_b_o (vrf_rd_b),
      .re_c_i    (vrf_re_c),
      .raddr_c_i (vrf_ra_c),
      .rdata_c_o (vrf_rd_c),
      .ld_a_i    (vls_is || vu_ld_a),
      .ld_b_i    (vls_is || vu_ld_b),
      .ld_c_i    (vls_is || vu_ld_c),
      .v0_o      (vec_v0),
      .same_i    (vls_is ? 3'd0 : vu_same),  // slop_vls never reads and writes in one cycle
      .we_i      (vrf_we),
      .waddr_i   (vrf_wa),
      .wbe_i     (vrf_wbe),
      .wdata_i   (vrf_wd)
  );

  slop_vec u_vec (
      .clk_i     (clk_i),
      .rst_ni    (rst_ni),
      .kill_i    (trap_take),
      .start_i   (vec_start),
      .ack_i     (!freeze && !mem_stall),
      .op_i      (idex_ctrl_q.bext_op),
      .form_i    (idex_ctrl_q.fpu_aux),
      .sew_i     (csr_vtype[5:3]),
      .vl_i      (csr_vl),
      .vstart_i  (csr_vstart),
      .vlmax_i   (vec_vlmax),
      .vta_i     (csr_vtype[6]),
      .vma_i     (csr_vtype[7]),
      .vm_i      (idex_instr_q[25]),
      .vs2_i     (idex_instr_q[24:20]),
      .vs1_i     (idex_instr_q[19:15]),
      .vd_i      (idex_rd_q),
      .nreg_i    (4'd1 << vec_wlmul),
      // FP vector .vf forms read the scalar from the FP
      // register file (NaN-box checked, vec_frs1); integer
      // .vx forms use the GPR value.
      .scalar_i  (idex_ctrl_q.fp_rs1 ? vec_frs1 : ex_rs1),
      .imm_i     (idex_imm_q),
      .vxrm_i    (csr_vxrm),
      .frm_i     (csr_frm),
      .ld_a_o    (vu_ld_a),
      .ld_b_o    (vu_ld_b),
      .ld_c_o    (vu_ld_c),
      .re_a_o    (vu_re_a),
      .raddr_a_o (vu_ra_a),
      .rdata_a_i (vrf_rd_a),
      .re_b_o    (vu_re_b),
      .raddr_b_o (vu_ra_b),
      .rdata_b_i (vrf_rd_b),
      .re_c_o    (vu_re_c),
      .raddr_c_o (vu_ra_c),
      .rdata_c_i (vrf_rd_c),
      .same_o    (vu_same),
      .v0_i      (vec_v0),
      .we_o      (vu_we),
      .waddr_o   (vu_wa),
      .wbe_o     (vu_wbe),
      .wdata_o   (vu_wd),
      .busy_o    (vec_busy),
      .done_o    (vec_done),
      .scalar_o  (vec_scalar),
      .sat_o     (vec_sat),
      .fflags_o  (vec_fflags),
      .fpu_req_o    (vfpu_req),
      .fpu_strm_o   (vfpu_strm),
      .fpu_sdone_i  (vfpu_sdone),
      .mul_req_o    (vmul_req),
      .mul_sgn_o    (vmul_sgn),
      .mul_a_o      (vmul_a),
      .mul_b_o      (vmul_b),
      .mul_prod_i   (vmul_prod),
      .fpu_op_o     (vfpu_op),
      .fpu_fmt_d_o  (vfpu_fmt_d),
      .fpu_rm_o     (vfpu_rm),
      .fpu_a_o      (vfpu_a),
      .fpu_b_o      (vfpu_b),
      .fpu_c_o      (vfpu_c),
      .fpu_aux_o    (vfpu_aux),
      .fpu_done_i   (fpu_done),
      .fpu_result_i (vfpu_result),
      .fpu_flags_i  (fpu_flags)
  );

  logic [63:0] bext_result;
  slop_bext u_bext (
      .op_i      (idex_ctrl_q.bext_op[5:0]),
      .a_i       (ex_rs1),
      .b_i       (idex_ctrl_q.alu_src_imm ? idex_imm_q : ex_rs2),
      .result_o  (bext_result)
  );

  // Multi-cycle M unit on the generic EX handshake (see
  // ex_mc_busy above); operands are sampled when it accepts.
  slop_muldiv_mc #(.COMB(MuldivComb), .MUL(0)) u_muldiv (
      .clk_i     (clk_i),
      .rst_ni    (rst_ni),
      .req_i     (muldiv_req),
      .ack_i     (ex_advance),
      .kill_i    (trap_take),
      .funct3_i  (idex_ctrl_q.funct3),
      .word_op_i (idex_ctrl_q.word_op),
      .a_i       (ex_rs1),
      .b_i       (ex_rs2),
      .done_o    (muldiv_done),
      .result_o  (muldiv_result)
  );

  // While the vector unit holds EX, MEM and WB drain and its integer
  // multiplies use the stages (#112).
  // Multiplies move with the pipeline: sampled here, low half
  // ready in MEM, high half in WB.
  slop_mul_pipe u_mul (
      .clk_i     (clk_i),
      .en_i      (vec_busy || (!freeze && !mem_stall)),
      .mul_i     (vec_busy ? vmul_req : (idex_mul && !ex_hold)),
      .funct3_i  (vec_busy ? vmul_sgn : idex_ctrl_q.funct3[1:0]),
      .word_op_i (!vec_busy && idex_ctrl_q.word_op),
      .a_i       (vec_busy ? vmul_a : ex_rs1),
      .b_i       (vec_busy ? vmul_b : ex_rs2),
      .lo_o      (mul_lo),
      .hi_o      (mul_hi),
      .prod_o    (vmul_prod)
  );

  // Crypto, byte lookup and bit counting, at the same two points.
  slop_crypto_pipe #(.FPGA_TIMING(FPGA_TIMING)) u_crypto (
      .clk_i     (clk_i),
      .en_i      (!freeze && !mem_stall),
      .req_i     (idex_cry && !rst_soon_i),
      .op_i      (idex_ctrl_q.bext_op[5:0]),
      .a_i       (ex_rs1),
      .b_i       (idex_ctrl_q.alu_src_imm ? idex_imm_q : ex_rs2),
      .lo_o      (cry_lo),
      .hi_o      (cry_hi)
  );

  // CSR execution in EX.
  assign csr_addr = idex_imm_q[11:0];
  assign csr_src = idex_ctrl_q.csr_imm ? {59'd0, idex_rs1_addr_q} : ex_rs1;
  always_comb begin
    unique case (idex_ctrl_q.funct3[1:0])
      2'b01:   csr_wdata = csr_src;                       // CSRRW(I)
      2'b10:   csr_wdata = csr_rmw_rdata | csr_src;       // CSRRS(I)
      default: csr_wdata = csr_rmw_rdata & ~csr_src;      // CSRRC(I)
    endcase
  end
  // !mem_stall: a CSR write must not commit while an older
  // instruction is parked in MEM (it could still page-fault).
  assign csr_wr_intent = (idex_ctrl_q.funct3[1:0] == 2'b01) ||
                         (idex_rs1_addr_q != 5'd0);
  assign csr_we = idex_valid_q && idex_ctrl_q.csr && !idex_exc_q &&
                  !trap_fire && !mem_exc && !mem_stall && !vec_ex_stall &&
                  !ex_ir_wait && csr_wr_intent;
  assign ex_csr_write = idex_valid_q && idex_ctrl_q.csr && !idex_exc_q &&
                        csr_wr_intent;
  assign sfence_fire = idex_valid_q && idex_ctrl_q.sfence &&
                       !idex_exc_q && !sys_illegal && !mem_stall;
  assign sys_op = idex_ctrl_q.mret   ? 3'd1 :
                  idex_ctrl_q.sret   ? 3'd2 :
                  idex_ctrl_q.wfi    ? 3'd3 :
                  idex_ctrl_q.sfence ? 3'd4 : 3'd0;
  assign ex_ret = idex_valid_q && (idex_ctrl_q.mret || idex_ctrl_q.sret) &&
                  !idex_exc_q && !sys_illegal;
  // FENCE.I (MISC-MEM funct3=001; decodes as a NOP) serializes
  // like SFENCE: younger instructions are refetched after it
  // has cleaned the D$ and invalidated the I$ in MEM.
  logic ex_fencei;
  assign ex_fencei = idex_valid_q && !idex_exc_q && !idex_rvc_q &&
                     (idex_instr_q[6:0] == 7'b0001111) &&
                     (idex_instr_q[14:12] == 3'b001);
  // A write to satp or the PMP: IF and ID hold instructions, or fetch
  // faults, found under the old state (#231).
  logic ex_ctx_write;
  assign ex_ctx_write = ex_csr_write &&
                        ((idex_imm_q[11:0] == 12'h180) ||  // satp
                         (idex_imm_q[11:7] == 5'b00111));  // 380-3FF: PMP
  // These, SFENCE, FENCE.I and xRET serialize: redirect and flush.
  assign ex_serialize = ex_ret || ex_fencei || ex_ctx_write ||
                        (idex_valid_q && idex_ctrl_q.sfence &&
                         !idex_exc_q && !sys_illegal);
  assign ex_illegal = (idex_ctrl_q.csr ? csr_illegal :
                      ((idex_ctrl_q.mret || idex_ctrl_q.sret ||
                        idex_ctrl_q.wfi || idex_ctrl_q.sfence) && sys_illegal)) ||
                      fp_illegal || vec_illegal;

  always_comb begin
    if (idex_ctrl_q.jal || idex_ctrl_q.jalr) ex_result = idex_pc_q + (idex_rvc_q ? 64'd2 : 64'd4);
    else if (idex_ctrl_q.vset)               ex_result = csr_vset_vl;
    else if (idex_ctrl_q.vec)                ex_result = vec_scalar;
    else if (idex_ctrl_q.csr)                ex_result = csr_rdata;
    else if (idex_ctrl_q.muldiv)             ex_result = muldiv_result;
    else if (idex_ctrl_q.fp_op)              ex_result = fpu_result;
    else if (idex_ctrl_q.bext)               ex_result = bext_result;
    else                                     ex_result = alu_result;
  end

  always_comb begin
    unique case (idex_ctrl_q.funct3)
      3'b000:  branch_taken = (ex_rs1 == ex_rs2);
      3'b001:  branch_taken = (ex_rs1 != ex_rs2);
      3'b100:  branch_taken = ($signed(ex_rs1) < $signed(ex_rs2));
      3'b101:  branch_taken = ($signed(ex_rs1) >= $signed(ex_rs2));
      3'b110:  branch_taken = (ex_rs1 < ex_rs2);
      3'b111:  branch_taken = (ex_rs1 >= ex_rs2);
      default: branch_taken = 1'b0;
    endcase
  end

  // With IALIGN=16 a control target is misaligned only if
  // bit 0 is set, which no encodable target can be (branch
  // and JAL immediates are even, JALR clears bit 0); the
  // check is retained in that form for completeness.
  logic jump_misalign;
  logic [63:0] jalr_target;
  assign jump_misalign = idex_valid_q && !idex_exc_q && !ex_illegal &&
      (idex_ctrl_q.jal || idex_ctrl_q.jalr ||
       (idex_ctrl_q.branch && branch_taken)) && redirect_pc[0];

  // IF went on at idex_ptgt_q (idex_pred_q) or at the next
  // instruction. A direct target cannot differ; that of a JALR can.
  logic ex_taken, ex_mispredict;
  assign ex_taken = idex_ctrl_q.jal || idex_ctrl_q.jalr ||
                    (idex_ctrl_q.branch && branch_taken);
  assign ex_mispredict = (ex_taken != idex_pred_q) ||
                         (idex_ctrl_q.jalr && (jalr_target != idex_ptgt_q));
  assign jalr_target = (ex_rs1 + idex_imm_q) & ~64'd1;
  assign flush = idex_valid_q && !idex_exc_q && !ex_illegal &&
                 !jump_misalign && (ex_mispredict || ex_serialize);
  always_comb begin
    if (ex_ret)                  redirect_pc = xret_pc;
    else if (idex_ctrl_q.sfence || ex_fencei || ex_ctx_write)
                                 redirect_pc = idex_pc_q + (idex_rvc_q ? 64'd2 : 64'd4);
    else if (idex_ctrl_q.jalr)   redirect_pc = jalr_target;
    else if (idex_ctrl_q.branch && !branch_taken)   // predicted taken
                                 redirect_pc = idex_pc_q + (idex_rvc_q ? 64'd2 : 64'd4);
    else                         redirect_pc = idex_pc_q + idex_imm_q;
  end

  always_comb begin
    ex_misalign = 1'b0;
    // Vector LS alignment is checked per element in MEM
    // (masked-off and vl=0 forms access nothing).
    if ((idex_ctrl_q.mem_read || idex_ctrl_q.mem_write) &&
        !idex_ctrl_q.vec) begin
      unique case (idex_ctrl_q.funct3[1:0])
        2'b01:   ex_misalign = alu_result[0];
        2'b10:   ex_misalign = |alu_result[1:0];
        2'b11:   ex_misalign = |alu_result[2:0];
        default: ex_misalign = 1'b0;
      endcase
    end
  end

  always_comb begin
    if (idex_exc_q) begin
      ex_exc = idex_valid_q;
      ex_cause = idex_cause_q;
      ex_tval = idex_tval_q;
    end else if (ex_illegal) begin
      ex_exc = idex_valid_q;
      ex_cause = CAUSE_ILLEGAL_INSTR;
      ex_tval = {32'd0, idex_instr_q};
    end else if (jump_misalign) begin
      ex_exc = 1'b1;
      ex_cause = 64'd0;  // instruction address misaligned
      ex_tval = redirect_pc;
    end else if (ex_misalign) begin
      ex_exc = idex_valid_q;
      ex_cause = idex_ctrl_q.mem_write ? CAUSE_STORE_MISALIGN
                                       : CAUSE_LOAD_MISALIGN;
      ex_tval = alu_result;
    end else begin
      ex_exc = 1'b0;
      ex_cause = 64'd0;
      ex_tval = 64'd0;
    end
  end

  // ------------------------------------------------------------
  // MEM stage
  // ------------------------------------------------------------
  logic [63:0] load_data;
  logic [63:0] mem_result;
  logic        data_access, data_xlate, mem_uses_port;
  logic        mem_pmp_fault, mem_trans_fault;
  logic [63:0] mem_cause, mem_tval;

  // ---- Vector load/store sequencer (slop_vls) ----
  // It uses the MEM datapath (MMU/PMP/D$ port); an element is held in
  // MEM across D-TLB misses. It gives mem_va its next address one cycle
  // early (vls_next), for the look-ahead of the D$ and the D-side.
  logic        vls_done, vls_fault, vls_ff_trim;
  logic [9:0]  vls_elem;
  logic [8:0]  vls_vstart;
  logic [2:0]  vls_low;
  logic        vls_acc, vls_wide, vls_misalign, vls_packed, vls_unpack, vls_next;
  /* verilator lint_off UNUSEDSIGNAL */ // FPGA_TIMING only
  logic        vls_late;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] vls_addr, vls_wdata;
  logic [7:0]  vls_be;
  logic [63:0] mem_va, mem_fault_va;
  assign vls_is = exmem_valid_q && !exmem_exc_q && exmem_ctrl_q.vec &&
                  (exmem_ctrl_q.mem_read || exmem_ctrl_q.mem_write);
  assign mem_va = vls_is ? vls_addr : exmem_addr_q;
  // A vector access may begin in front of the element that traps.
  assign mem_fault_va = {mem_va[63:3], vls_is ? vls_low : mem_va[2:0]};
  slop_vls #(
      .C0_BASE (C0_BASE),
      .C0_SIZE (C0_SIZE),
      .C1_BASE (C1_BASE),
      .C1_SIZE (C1_SIZE)
  ) u_vls (
      .clk_i       (clk_i),
      .rst_ni      (rst_ni),
      .cache_en_i  (cache_en_i),
      .valid_i     (vls_is),
      .kill_i      (trap_fire),
      .ctl_i       (slop_vec_pkg::vls_ctl(exmem_ctrl_q.mem_read, exmem_ctrl_q.bext_op,
                                          exmem_ctrl_q.funct3, exmem_vm_q, exmem_vec_nf_q,
                                          csr_vtype[5:3], csr_vtype[2:0], csr_vl[9:0], csr_vstart[8:0])),
      .vs2_i       (exmem_vs2_q),
      .vd_i        (exmem_rd_q),
      .base_i      (exmem_addr_q),
      .stride_i    (exmem_vec_stride_q),
      .v0_i        (vec_v0),
      .done_o      (vls_done),
      .trim_o      (vls_ff_trim),
      .fault_o     (vls_fault),
      .elem_o      (vls_elem),
      .low_o       (vls_low),
      .vstart_o    (vls_vstart),
      .re_a_o      (vls_re_a),
      .raddr_a_o   (vls_ra_a),
      .rdata_a_i   (vrf_rd_a),
      .hold_i      (1'b0),
      .re_c_o      (vls_re_c),
      .raddr_c_o   (vls_ra_c),
      .rdata_c_i   (vrf_rd_c),
      .we_o        (vls_vrf_we),
      .waddr_o     (vls_vrf_wa),
      .wbe_o       (vls_vrf_wbe),
      .wdata_o     (vls_vrf_wd),
      .acc_o       (vls_acc),
      .addr_o      (vls_addr),
      .wide_o      (vls_wide),
      .mem_be_o    (vls_be),
      .mem_wdata_o (vls_wdata),
      .misalign_o  (vls_misalign),
      .packed_o    (vls_packed),
      .unpack_o    (vls_unpack),
      .next_o      (vls_next),
      .late_o      (vls_late),
      /* verilator lint_off PINCONNECTEMPTY */ // for the D$ of the out-of-order core
      .then_o      (),
      /* verilator lint_on PINCONNECTEMPTY */
      .wait_i      (data_xlate && !mmu_d_ok && !mmu_d_fault),
      .pa_ok_i     (mmu_d_ok),
      .pa_i        (mmu_d_pa),
      .allow_i     (pmp_allow_data),
      .fault_i     (mem_trans_fault || mem_pmp_fault),
      .mem_done_i  (mem_port_done),
      .mem_rdata_i (drsp_rdata_i)
  );

  // A translation miss parks the access in MEM (pipeline hold);
  // a translation fault or a PMP denial on the PA excepts it.
  assign data_access = exmem_valid_q && !exmem_exc_q &&
                       (exmem_ctrl_q.mem_read || exmem_ctrl_q.mem_write) &&
                       (!vls_is || vls_acc);
  // Accesses that need their translation. A misaligned vector element
  // traps without it (misaligned ranks above page and access faults):
  // it neither waits for a walk (the off sequencer would restart at
  // element 0 meanwhile and never get there, #79) nor starts one, whose
  // A/D update would mark a page for a store never performed (#80).
  assign data_xlate = data_access && !vls_misalign;
  assign mem_trans_fault = data_access && mmu_d_fault;
  assign mmu_d_ok = mmu_d_xl && pmp_rdy[1];
  // PMP denial, or a physical address outside the 56-bit map.
  assign mem_pmp_fault = data_access && mmu_d_ok &&
                         (!pmp_allow_data || |mmu_d_pa[63:56]) &&
                         !vls_packed;   // then vls_unpack
  assign mem_uses_port = data_access && mmu_d_ok && !mem_pmp_fault &&
                         !vls_misalign && !vls_unpack;

  // ---- Data-port controller ----
  // One request in flight, owned by MEM or by the page-table
  // walker (dq_walk_q). MEM has priority; the walker only gets
  // the port while MEM does not need it, except for an A/D
  // update (walk_lock: from the leaf PTE read to its write-back
  // the walker keeps the port, so an older store to that PTE
  // cannot land in between and be overwritten). A MEM access issues
  // only when no older instruction is trapping (trap_fire) so it
  // always completes; a walker request abandoned by an MMU
  // flush/abort, or by the MMU itself (walk_abandon: a data miss
  // preempting a fetch walk), is marked stale (dq_drop_q) and its
  // response is swallowed. AMOs are a LOAD (value saved in
  // slop_amo) then a STORE of the combined value; the port stays
  // MEM's between the two. A failing SC performs no access. FENCE.I
  // issues a CLEAN (D$ write-back) and invalidates the I$ on its
  // response.
  logic        dq_pend_q, dq_walk_q, dq_drop_q;
  logic        amo_wr;          // AMO read phase done; write next
  logic        exmem_fencei_q;
  logic        mem_fencei, mem_needs_port, mem_issue, mem_rsp;
  logic        mem_write_phase, walk_issue, walk_skip, walk_rsp;
  logic        sc_success;
  assign mem_fencei = exmem_valid_q && !exmem_exc_q && exmem_fencei_q;
  assign mem_needs_port = (mem_uses_port &&
                           !(exmem_ctrl_q.sc && !sc_success)) ||
                          mem_fencei;
  assign mem_write_phase = exmem_ctrl_q.mem_write &&
                           (!exmem_ctrl_q.amo || amo_wr);
  assign mem_issue = mem_needs_port && !walk_lock && !dq_pend_q &&
                     !trap_fire && !freeze;
  // A response with nothing in flight answers the request MEM presents
  // in this very cycle (a look-ahead hit; never the walker's).
  assign mem_rsp = drsp_valid_i && !(dq_pend_q && dq_walk_q);
  // Walker: PMP-denied PTE accesses complete at once with no
  // memory access (the MMU turns them into access faults).
  // The data-port payload is MEM's when MEM issues. FPGA_TIMING (#53)
  // step 6: it is MEM's whenever MEM holds a translated data access
  // or FENCE.I (from flops), so the request address no longer waits
  // for MEM's PMP verdict and port arbitration; the walker then waits
  // a cycle while MEM holds an access it does not issue (PMP denial,
  // misaligned element, failing SC), which leaves MEM that cycle.
  // The walker's A/D lock (walk_lock, from MMU state flops) overrides
  // it: MEM waits for the write-back (mem_issue), so the payload is
  // the walker's for the whole lock and the walker never waits on MEM.
  // Unmasked, a FENCE.I in MEM during the lock hangs the core (a
  // translated access leaves the walker the replay cycle after each
  // grant; FENCE.I has no translation): ptw_lock_fencei_directed.
  logic mem_port_sel;
  if (FPGA_TIMING) begin : g_port_sel
    assign mem_port_sel = ((data_access && mmu_d_ok) || mem_fencei) &&
                          !walk_lock;
  end else begin : g_port_sel_off
    assign mem_port_sel = mem_issue;
  end
  assign walk_issue = walk_req && pmp_rdy[2] && pmp_allow_walk && !dq_pend_q &&
                      (!mem_needs_port || walk_lock) && !trap_fire && !freeze &&
                      !(FPGA_TIMING && mem_port_sel);
  assign walk_skip = walk_req && pmp_rdy[2] && !pmp_allow_walk && !dq_pend_q &&
                     (!mem_needs_port || walk_lock) && !trap_fire && !freeze;
  assign walk_rsp = drsp_valid_i && dq_pend_q && dq_walk_q && !dq_drop_q;
  assign walk_grant = walk_skip || walk_rsp;
  assign dreq_valid_o = mem_issue || walk_issue;
  assign dreq_may_o = data_access || mem_fencei || walk_req;
  assign dreq_fast_o = mem_port_sel;

  // D$ look-ahead (#110). Normally EX's access, captured by the D$ as
  // the instruction moves to MEM. While MEM keeps the pipeline for
  // itself it names MEM's own next access: a vector element about to
  // be accessed (RD with elements left, RW), or an AMO's write phase
  // during its read phase. The set index lies inside the page offset,
  // so the virtual address is enough.
  logic        pre_amo;
  logic [11:0] pre_ex_addr;
  assign pre_amo = data_access && exmem_ctrl_q.amo && !amo_wr;
  assign pre_ex_addr = ex_rs1[11:0] + idex_imm_q[11:0];
  assign dpre_valid_o = vls_next || pre_amo ||
                        (idex_valid_q && !idex_exc_q &&
                         (idex_ctrl_q.mem_read || idex_ctrl_q.mem_write));
  assign dpre_load_o = vls_next ? exmem_ctrl_q.mem_read
                     : !pre_amo && idex_ctrl_q.mem_read && !idex_ctrl_q.sc;
  assign dpre_addr_o = (vls_next || pre_amo) ? mem_va[11:0] : pre_ex_addr;
  assign fencei_block = mem_fencei;
  assign icache_inval_o = mem_fencei && mem_rsp;

  // MEM stalls on a translation miss, on its own port access
  // until the final response, and while a vector LS sequences.
  assign mem_stall = (data_xlate && !mmu_d_ok && !mmu_d_fault) ||
                     (mem_needs_port && !vls_is && !mem_port_done) ||
                     (vls_is && !vls_done && !vls_fault);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dq_pend_q <= 1'b0;
      dq_walk_q <= 1'b0;
      dq_drop_q <= 1'b0;
    end else begin
      if (drsp_valid_i) begin
        dq_pend_q <= 1'b0;
        dq_drop_q <= 1'b0;
      end
      if (dreq_valid_o && dreq_ready_i && !drsp_valid_i) begin
        dq_pend_q <= 1'b1;
        dq_walk_q <= !mem_issue;
        dq_drop_q <= 1'b0;
      end
      // MMU flush/abort kills the walk that owns the port, and the
      // MMU abandons a walk itself (walk_abandon) when a data miss
      // preempts a fetch walk. A walker read in flight, or issued in
      // this cycle (the data miss frees the port in the cycle it
      // preempts), then belongs to no walk: dropping it keeps the
      // next walk (the preempting data walk) from taking it as its
      // own PTE.
      if ((sfence_fire || mmu_abort || walk_abandon) &&
          ((dq_pend_q && dq_walk_q && !drsp_valid_i) ||
           (walk_issue && dreq_ready_i))) begin
        dq_drop_q <= 1'b1;
      end
    end
  end

  // A MEM access in flight is never abandoned: nothing older can
  // trap while it waits (WB is frozen behind mem_stall).
`ifndef SYNTHESIS
  // Low until reset: pre-reset state is arbitrary under
  // +verilator+rand+reset+2. A plain always, not always_ff, so the
  // initial block may also write it (IEEE 1800 9.2.2.4: an
  // always_ff variable has no other writer; a declaration
  // initialiser trips Verilator's PROCASSINIT instead).
  logic chk_live_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) chk_live_q <= 1'b0;
    else chk_live_q <= 1'b1;
  end
  a_mem_kept: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (dq_pend_q && !dq_walk_q) |-> (!trap_take && mem_needs_port))
    else $error("core: MEM data access abandoned in flight");
  a_port_sel: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      dreq_valid_o |-> (mem_port_sel == mem_issue))
    else $error("core: data-port payload owner differs from the issuing side");
  a_drsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      drsp_valid_i |-> (dq_pend_q || (mem_issue && dreq_ready_i)))
    else $error("core: data response with no request");
  a_tb_cached: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      u_fetch.tb_alloc |->
      pma_cacheable(mmu_if_pa, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE))
    else $error("core: uncached code in the target buffer");
  a_vl_max: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (!vls_ff_trim || (vls_elem <= 10'd512)) && (csr_vset_vl <= 64'd512))
    else $error("core: vl above VLMAX");
  a_vstart_max: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      vls_fault |-> !vls_elem[9])
    else $error("core: vstart does not fit in 9 bits");
  a_vmul: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      vmul_req |-> !mem_stall && !exmem_valid_q && !memwb_mulh_q)
    else $error("core: vector multiply while older instructions use the multiplier");
  // No instruction in EX reads a result that is still in slop_mul_pipe
  // or slop_crypto_pipe. chk_uses_q: the registers it reads.
  logic [1:0] chk_uses_q;
  always_ff @(posedge clk_i)
    if (!freeze && !mem_stall && !ex_hold)
      chk_uses_q <= is_from1 ? {id1_uses_rs2, id1_uses_rs1} : {id_uses_rs2, id_uses_rs1};
  a_mul_fwd: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (idex_valid_q && !idex_exc_q) |->
      !((exmem_mul || exmem_cry) &&
        f_hit(chk_uses_q, idex_rs1_addr_q, idex_rs2_addr_q, exmem_rd_q)) &&
      !(wb_write && (memwb_mulh_q || memwb_cryh_q) &&
        f_hit(chk_uses_q, idex_rs1_addr_q, idex_rs2_addr_q, memwb_rd_q)))
    else $error("core: a result still in a pipelined unit was needed in EX");
  a_vls_pack: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (mem_issue && vls_is && u_vls.vls_pack_q) |->
      ((dreq_be_o != 8'd0) && dreq_be_o[vls_low] &&
       pma_cacheable(dreq_addr_o, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE)))
    else $error("core: packed vector access outside cacheable memory or its lanes");
  a_pre_addr: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (idex_valid_q && !idex_exc_q &&
       (idex_ctrl_q.mem_read || idex_ctrl_q.mem_write)) |->
      (pre_ex_addr == alu_result[11:0]))
    else $error("core: look-ahead address differs from EX's");
  a_lane1: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (!ifid1_valid_q || ifid_valid_q) && (!idex1_valid_q || idex_valid_q) &&
      (!exmem1_valid_q || exmem_valid_q) && (!memwb1_valid_q || memwb_valid_q))
    else $error("slop_core: lane 1 valid without lane 0");
  a_lane1_hold: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      idex1_valid_q |-> !ex_hold)
    else $error("slop_core: EX holds with a pair in it");
  a_lane1_waw: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (wb_write && wb1_write && (memwb_rd_q != 5'd0)) |-> (memwb_rd_q != memwb1_rd_q))
    else $error("slop_core: both lanes write one register");
  logic [1:0] chk_uses1;
  assign chk_uses1 = {!idex1_src_imm_q,
                      !idex1_a_pc_q && (idex1_alu_op_q != slop_pkg::ALU_COPY_B)};
  a_lane1_mul: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      idex1_valid_q |->
      !((exmem_mul || exmem_cry) &&
        f_hit(chk_uses1, idex1_rs1_addr_q, idex1_rs2_addr_q, exmem_rd_q)) &&
      !(wb_write && (memwb_mulh_q || memwb_cryh_q) &&
        f_hit(chk_uses1, idex1_rs1_addr_q, idex1_rs2_addr_q, memwb_rd_q)))
    else $error("slop_core: lane 1 reads a result still in a pipelined unit");
  // The walker takes only the response to its own request: when a
  // response reaches it (walk_rsp) it still presents the PTE
  // address and kind it issued. A walk that takes the read of a
  // walk it replaced (issue #73) fails here.
  /* verilator coverage_off */
  logic [63:0] chk_walk_addr_q;
  logic        chk_walk_we_q;
  always_ff @(posedge clk_i) begin
    if (walk_issue && dreq_ready_i) begin
      chk_walk_addr_q <= walk_addr;
      chk_walk_we_q <= walk_we;
    end
  end
  /* verilator coverage_on */
  a_walk_rsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      walk_rsp |-> ((walk_addr == chk_walk_addr_q) &&
                    (walk_we == chk_walk_we_q)))
    else $error("core: walker took the response to another walk's request");
  // Stronger, at every cycle: a walker request still live on the
  // port (in flight, not dropped) belongs to the walk the walker
  // is doing now. A walk that moves off its PTE without arming
  // dq_drop_q fails here at once, whether or not a later walk
  // takes the response.
  a_walk_live: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (dq_pend_q && dq_walk_q && !dq_drop_q) |->
      (walk_req && (walk_addr == chk_walk_addr_q) &&
       (walk_we == chk_walk_we_q)))
    else $error("core: walker left a live PTE request without dropping it");
  // The A/D lock never splits an AMO's read and write.
  a_walk_lock_amo: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      walk_lock |-> !amo_wr)
    else $error("core: walker A/D lock inside an AMO");
`endif

  // Atomics: the two phases of an AMO, LR/SC reservation.
  logic [63:0] mem_rdata;  // (load_shifted is forward-declared)
  logic [63:0] eff_store_data;
  logic        mem_completes;
  assign mem_completes = data_access && !mem_stall && !mem_exc && !freeze;
  assign load_shifted = mem_rdata >> {mem_va[2:0], 3'b000};
  slop_amo u_amo (
      .clk_i      (clk_i),
      .rst_ni     (rst_ni),
      .ctrl_i     (exmem_ctrl_q),
      .pa_i       (mmu_d_pa),
      .offset_i   (mem_va[2:0]),
      .rs2_i      (exmem_store_data_q),
      .rsp_i      (mem_rsp),
      .rdata_i    (drsp_rdata_i),
      .done_o     (mem_port_done),
      .write_o    (amo_wr),
      .wdata_o    (eff_store_data),
      .rdata_o    (mem_rdata),
      .complete_i (mem_completes),
      .trap_i     (trap_take),
      .store_i    (1'b0),
      .store_pa_i ('0),
      .store_bytes_i ('0),
      .sc_ok_o    (sc_success)
  );

  // PMP checks both words of an 8-byte access.
  logic pmp_wide_data;
  assign pmp_wide_data = vls_is ? vls_wide
                                : (exmem_ctrl_q.funct3[1:0] == 2'b11);
`ifndef SYNTHESIS
  // slop_vls relies on it for vls_wide.
  if (FPGA_TIMING) begin : g_pa_off
    always_ff @(posedge clk_i) begin
      if (chk_armed && data_access && mmu_d_ok && (mmu_d_pa[2:0] != mem_va[2:0]))
        $error("slop_core: registered PA byte offset differs from MEM's VA");
    end
  end
`endif

  // Data-port request payload. be names the accessed lanes for
  // loads too (an uncached I/O load sees its exact width).
  always_comb begin
    logic [7:0]  be;
    logic [63:0] wdata;
    unique case (exmem_ctrl_q.funct3[1:0])
      2'b00: begin
        be = 8'h01 << mem_va[2:0];
        wdata = {8{eff_store_data[7:0]}};
      end
      2'b01: begin
        be = 8'h03 << {mem_va[2:1], 1'b0};
        wdata = {4{eff_store_data[15:0]}};
      end
      2'b10: begin
        be = 8'h0F << {mem_va[2], 2'b00};
        wdata = {2{eff_store_data[31:0]}};
      end
      default: begin
        be = 8'hFF;
        wdata = eff_store_data;
      end
    endcase
    if (vls_is) begin
      // Store data read from the VRF in RD.
      be = vls_be;
      wdata = vls_wdata;
    end
    if (!mem_port_sel) begin
      // PTE read, or A/D writeback of the leaf PTE.
      dreq_addr_o = walk_addr;
      dreq_op_o = walk_we ? DOP_STORE : DOP_LOAD;
      dreq_be_o = 8'hFF;
      dreq_wdata_o = walk_wdata;
    end else if (mem_fencei) begin
      dreq_addr_o = 64'd0;
      dreq_op_o = DOP_CLEAN;
      dreq_be_o = 8'h00;
      dreq_wdata_o = 64'd0;
    end else begin
      dreq_addr_o = mmu_d_pa;
      dreq_op_o = mem_write_phase ? DOP_STORE : DOP_LOAD;
      dreq_be_o = be;
      dreq_wdata_o = wdata;
    end
  end

  always_comb begin
    unique case (exmem_ctrl_q.funct3)
      3'b000:  load_data = {{56{load_shifted[7]}}, load_shifted[7:0]};
      3'b001:  load_data = {{48{load_shifted[15]}}, load_shifted[15:0]};
      3'b010:  load_data = {{32{load_shifted[31]}}, load_shifted[31:0]};
      3'b011:  load_data = load_shifted;
      3'b100:  load_data = {56'd0, load_shifted[7:0]};
      3'b101:  load_data = {48'd0, load_shifted[15:0]};
      3'b110:  load_data = {32'd0, load_shifted[31:0]};
      default: load_data = 64'd0;
    endcase
  end

  assign mem_result = exmem_ctrl_q.sc ? (sc_success ? 64'd0 : 64'd1)
                    : exmem_ctrl_q.mem_read ?
                        ((exmem_ctrl_q.fp_rd && !exmem_ctrl_q.fmt_d) ?
                            {32'hFFFF_FFFF, load_shifted[31:0]} :
                            load_data)
                    : exmem_result_q;
  always_comb begin
    if (exmem_exc_q) begin
      mem_exc = exmem_valid_q;
      mem_cause = exmem_cause_q;
      mem_tval = exmem_tval_q;
    end else if (vls_misalign && !vls_ff_trim) begin
      mem_exc = 1'b1;
      mem_cause = exmem_ctrl_q.mem_write ? 64'd6 : 64'd4;
      mem_tval = mem_fault_va;
    end else if (mem_trans_fault && !vls_ff_trim) begin
      mem_exc = 1'b1;
      mem_cause = exmem_ctrl_q.mem_write
          ? (mmu_d_fault_page ? 64'd15 : 64'd7)
          : (mmu_d_fault_page ? 64'd13 : 64'd5);
      mem_tval = mem_fault_va;
    end else if (mem_pmp_fault && !vls_ff_trim) begin
      mem_exc = 1'b1;
      mem_cause = exmem_ctrl_q.mem_write ? 64'd7 : 64'd5;
      mem_tval = mem_fault_va;
    end else begin
      mem_exc = 1'b0;
      mem_cause = 64'd0;
      mem_tval = 64'd0;
    end
  end

  // ------------------------------------------------------------
  // CSR / privileged unit
  // ------------------------------------------------------------
  // ---- events for mhpmcounter3-10 (#161) ----
  // Registered: a counter sees an event a few cycles late. The numbers
  // are the mhpmevent values (regs/slop_csrs.rdl). slop_perf.svh compares
  // the pulses with its own counters' in simulation.
  logic [5:0]  exmem_ev, memwb_ev_q;  // what retires: vec fp store load jump branch
  logic [25:1] ev_q, ev;
  logic        itlb_wait, dtlb_wait, itlb_wait_q, dtlb_wait_q, mmu_tlb2_hit;
  logic ev_ls;
  assign ev_ls = !(exmem_ctrl_q.vec || exmem_ctrl_q.amo || exmem_ctrl_q.lr || exmem_ctrl_q.sc);
  assign exmem_ev = {exmem_ctrl_q.vec,
                     exmem_ctrl_q.fp_op && !exmem_ctrl_q.vec,
                     ev_ls && exmem_ctrl_q.mem_write && !exmem_ctrl_q.mem_read,
                     ev_ls && exmem_ctrl_q.mem_read,
                     exmem_ctrl_q.jal || exmem_ctrl_q.jalr,
                     exmem_ctrl_q.branch};
  assign itlb_wait = !mmu_if_xl && !mmu_if_fault;
  assign dtlb_wait = HAS_MMU && data_access && !mmu_d_xl && !mmu_d_fault;
  logic ev_move;  // the pipeline moves
  assign ev_move = !trap_fire && !mem_stall;
  always_comb begin
    ev = '0;
    ev[1] = retire0 && memwb_ev_q[0];                            // branches
    ev[2] = ev_move && flush && idex_ctrl_q.branch;              // wrong guesses
    ev[3] = retire0 && memwb_ev_q[1];                            // jumps
    ev[4] = ev_move && flush && (idex_ctrl_q.jal || idex_ctrl_q.jalr);
    ev[5] = retire0 && memwb_ev_q[2];                            // loads
    ev[6] = retire0 && memwb_ev_q[3];                            // stores
    ev[7] = retire0 && memwb_ev_q[4];                            // FP
    ev[8] = retire0 && memwb_ev_q[5];                            // vector
    ev[9] = retire1;                                             // second lane
    ev[10] = fetch_stall;
    ev[11] = mem_stall;
    ev[12] = ev_move && lu_stall && !ex_hold;
    ev[13] = muldiv_req && !muldiv_done;
    ev[14] = fpu_req && !fpu_done;
    ev[15] = vec_ex_stall;
    ev[16] = ireq_valid_o && ireq_ready_i;
    ev[18] = dreq_valid_o && dreq_ready_i && (dreq_op_o == DOP_LOAD);
    ev[19] = dreq_valid_o && dreq_ready_i && (dreq_op_o == DOP_STORE);
    ev[21] = itlb_wait && !itlb_wait_q;                          // TLB misses
    ev[22] = dtlb_wait && !dtlb_wait_q;
    ev[23] = trap_take && !memwb_cause_q[63];
    ev[24] = trap_take && memwb_cause_q[63];
    ev[25] = mmu_tlb2_hit;
    // 17 and 20, cache misses, come registered from the caches.
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ev_q <= '0;
      itlb_wait_q <= 1'b0;
      dtlb_wait_q <= 1'b0;
    end else begin
      ev_q <= ev;
      itlb_wait_q <= itlb_wait;
      dtlb_wait_q <= dtlb_wait;
    end
  end
  logic [25:0] hw_ev;
  assign hw_ev = {ev_q, 1'b0} | (26'(ev_imiss_i) << 17) | (26'(ev_dmiss_i) << 20);

  slop_csr #(.FPGA_TIMING(FPGA_TIMING), .HAS_V(HAS_V), .HAS_MMU(slop_pkg::HAS_MMU)) u_csr (
      .ev_i          (hw_ev),
      .ev_two_i      ('0),          // lane 1 has none of the counted kinds
      .clk_i         (clk_i),
      .rst_ni        (rst_ni),
      .addr_i        (csr_addr),
      .rdata_o       (csr_rdata),
      .rmw_rdata_o   (csr_rmw_rdata),
      .illegal_o     (csr_illegal),
      .wr_en_i       (csr_we),  // module itself suppresses illegal writes
      .wr_intent_i   (csr_wr_intent),
      .frm_o         (csr_frm),
      .fs_o          (csr_fs),
      .fflags_we_i   (csr_fflags_we || vec_fflags_we),
      .fflags_i      (vec_fflags_we ? vec_fflags : fpu_flags),
      .fp_dirty_i    (fp_dirty),
      .fp_load_pend_i(fp_load_pend),
      .vec_vs_o      (csr_vec_vs),
      .vtype_o       (csr_vtype),
      .vl_o          (csr_vl),
      .vstart_o      (csr_vstart),
      .vset_vl_o     (csr_vset_vl),
      /* verilator lint_off PINCONNECTEMPTY */
      .vset_vill_o   (),
      /* verilator lint_on PINCONNECTEMPTY */
      .vset_en_i     (vset_en),
      .vset_avl_i    (vset_avl),
      .vset_vtype_i  (vset_vtype_raw),
      .vset_keep_vl_i(idex_ctrl_q.vset &&
                      (idex_ctrl_q.fpu_aux != 2'd1) &&
                      (idex_rd_q == 5'd0) &&
                      (idex_rs1_addr_q == 5'd0)),
      .vset_vlmax_i  (idex_ctrl_q.vset &&
                      (idex_ctrl_q.fpu_aux != 2'd1) &&
                      (idex_rd_q != 5'd0) &&
                      (idex_rs1_addr_q == 5'd0)),
      // Without a destination register (a store, for one) only
      // vstart can change.
      .vec_dirty_i   ((vec_commit && (idex_ctrl_q.vec_rd ||
                                     (csr_vstart != 64'd0))) ||
                      (vls_is && !trap_fire &&
                       (vls_fault ||
                        (vls_done && (exmem_ctrl_q.mem_read ||
                                      (csr_vstart != 64'd0)))))),
      // Every vector instruction resets vstart when it
      // completes; a faulting vector load/store sets it to
      // the faulting element index.
      .vstart_we_i   (vec_commit ||
                      (vls_is && !trap_fire && (vls_done || vls_fault))),
      .vstart_wdata_i(vls_vstart),
      .vl_we_i       (vls_ff_trim && !trap_fire),
      .vl_wdata_i    (vls_elem),
      .vxrm_o        (csr_vxrm),
      .vxsat_set_i   (vec_sat && vec_commit),
      .wdata_i       (csr_wdata),
      .sys_illegal_o (sys_illegal),
      .sys_op_i      (sys_op),
      .ret_en_i      (ex_ret && !trap_fire && !mem_exc && !mem_stall),
      .trap_take_i   (trap_take),
      .trap_cause_i  (memwb_cause_q),
      .trap_pc_i     (memwb_pc_q),
      .trap_tval_i   (memwb_tval_q),
      .trap_target_o (trap_target),
      .trap_priv_o   (trap_priv_unused),
      .irq_pend_o    (irq_pend_unused),
      .irq_valid_o   (irq_valid),
      .irq_cause_o   (irq_cause),
      .time_i        (time_i),
      .irq_m_timer_i (irq_m_timer_i),
      .irq_m_soft_i  (irq_m_soft_i),
      .irq_m_ext_i   (irq_m_ext_i),
      .irq_s_timer_i (irq_s_timer_i),
      .irq_s_ext_i   (irq_s_ext_i),
      .priv_o        (priv),
      .sum_o         (csr_sum),
      .mxr_o         (csr_mxr),
      .satp_o        (csr_satp),
      .mstatus_o     (csr_mstatus),
      .xret_pc_o     (xret_pc),
      .retire_i      ({retire1, retire0}),
      .pmp_vld_i     ({walk_req, data_access && mmu_d_xl, mmu_if_xl}),
      .pmp_rdy_o     (pmp_rdy),
      .pmp_addr_a_i  (mmu_if_pa),
      .pmp_acc_a_i   (2'd2),
      .pmp_priv_a_i  (priv),
      .pmp_allow_a_o (pmp_allow_fetch),
      .pmp_page_d_i  (fpa_q),
      .pmp_allow_d_o (fpa_allow),
      .pmp_addr_b_i  (mmu_d_pa),
      .pmp_acc_b_i   (exmem_ctrl_q.mem_write ? 2'd1 : 2'd0),
      .pmp_priv_b_i  (eff_priv_data),
      .pmp_wide_b_i  (pmp_wide_data),
      .pmp_allow_b_o (pmp_allow_data),
      /* verilator lint_off PINCONNECTEMPTY */
      .pmp_page_b_o  (),
      .pmp_big_b_o   (),
      /* verilator lint_on PINCONNECTEMPTY */
      .pmp_addr_c_i  (walk_addr),
      .pmp_acc_c_i   (walk_acc),
      .pmp_priv_c_i  (2'b01),  // implicit PTE accesses check as S
      .pmp_wide_c_i  (1'b1),   // 8-byte PTE read / A/D write-back
      .pmp_allow_c_o (pmp_allow_walk)
  );

  // ------------------------------------------------------------
  // MMU (Sv39 + Svnapot TLB and walker)
  // ------------------------------------------------------------
  // FPGA_TIMING (#53) step 5: registered data translation. The MMU's
  // D outputs (mmu_d_*) are its register of a lookup on the dl_* port,
  // so MEM's PMP check, request and exception logic start from flops.
  // The port serves, by a select from flops only:
  // - MEM, while its access waits for a usable translation (miss,
  //   walk in progress, or a capture invalidated by a TLB update):
  //   the register reloads with MEM's own lookup every cycle (replay;
  //   +1 cycle per data walk);
  // - MEM, for a vector load/store element about to be accessed (RD
  //   with elements left, RW): the element address comes from flops,
  //   so non-indexed elements cost no cycle. An indexed element's
  //   address needs the index read, so its RD/RW capture is not
  //   valid and ACC replays once (+1 cycle per active element);
  // - otherwise EX: its address from a dedicated adder (equal to
  //   alu_result for every memory op) in EX's translation context,
  //   captured on the EX->MEM edge. Context is unchanged until MEM
  //   is done with it: CSR writes (EX) wait for !mem_stall, xRET and
  //   SFENCE flush younger instructions, and traps flush everything.
  // A port that served MEM always holds MEM (mem_stall), so the EX
  // capture is never lost.
  if (FPGA_TIMING) begin : g_dl
    logic [63:0] agu;
    assign agu = ex_rs1 + idex_imm_q;
    assign dl_mem = (data_xlate && !mmu_d_ok && !mmu_d_fault) ||
                    vls_next;
    assign dl_va = dl_mem ? mem_va : agu;
    assign dl_write = dl_mem ? exmem_ctrl_q.mem_write : idex_ctrl_q.mem_write;
    assign dl_ld = dl_mem || (!trap_take && !freeze && !mem_stall);
    assign dl_vld = !(dl_mem && vls_is && vls_late);
`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
      if (chk_armed && idex_valid_q &&
          (idex_ctrl_q.mem_read || idex_ctrl_q.mem_write) &&
          (agu != alu_result))
        $error("slop_core: memory-op AGU differs from alu_result");
      if (chk_armed && dl_mem && !trap_take && !freeze && !mem_stall)
        $error("slop_core: MEM moved on while the D port served it");
    end
`endif
  end else begin : g_dl_off
    assign dl_va = 64'd0;
    assign dl_write = 1'b0;
    assign dl_mem = 1'b0;
    assign dl_ld = 1'b0;
    assign dl_vld = 1'b0;
  end

  // A satp write can keep the ASID and change the root, which the MMU
  // cannot tell from its tags: it stops a running walk like a trap. (No
  // data walk is running then: it would stall MEM.)
  assign mmu_abort = trap_take || (ex_ctx_write && !mem_stall);

  // Keep the simulation probes available in both builds.
`ifndef SYNTHESIS
  /* verilator lint_off UNUSEDSIGNAL */
  wire mmu_is_data;
  wire [63:0] mmu_va;
  wire [1:0] mmu_level;
  wire [1:0] mmu_state;
  wire mmu_miss_d;
  wire mmu_miss_f;
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  if (slop_pkg::MMU > 1) begin : g_invalid_mmu
    $error("SLOP_MMU must be 0 or 1");
  end
  if (slop_pkg::HAS_MMU) begin : g_mmu
    slop_mmu #(.FPGA_TIMING(FPGA_TIMING), .TLB2_SETS(TLB2_SETS)) u_mmu (
        .tlb2_hit_o       (mmu_tlb2_hit),
        .clk_i            (clk_i),
        .rst_ni           (rst_ni),
        .satp_i           (csr_satp),
        .sum_i            (csr_sum),
        .mxr_i            (csr_mxr),
        .flush_i          (sfence_fire),
        .flush_one_i      (idex_rs1_addr_q != 5'd0),
        .flush_va_i       (ex_rs1),
        .abort_i          (mmu_abort),
        .if_va_i          (fetch_va),
        .if_priv_i        (priv),
        .if_pa_o          (mmu_if_pa),
        .if_ok_o          (mmu_if_xl),
        .if_fault_o       (mmu_if_fault),
        .if_fault_page_o  (mmu_if_fault_page),
        // This core does not ask: a walk on a wrong path reads any table (docs/CORE.md).
        .if_first_i       (1'b1),
        .walk_later_i     (1'b0),
        .d_va_i           (mem_va),
        .d_write_i        (exmem_ctrl_q.mem_write),
        .d_priv_i         (eff_priv_data),
        .d_valid_i        (data_xlate),
        .d_walk_i         (1'b1),
        .d_done_i         (!freeze && !mem_stall),
        .d_look_i         (1'b0),
        .d_must_i         (data_xlate),
        .d_pa_o           (mmu_d_pa),
        .d_ok_o           (mmu_d_xl),
        .d_fault_o        (mmu_d_fault),
        .d_fault_page_o   (mmu_d_fault_page),
        /* verilator lint_off PINCONNECTEMPTY */
        .d_needs_sum_o    (),
        .d_needs_mxr_o    (),
        .d_big_o          (),
        .d_none_o         (),
        .d_miss_o         (),
        .walk_guess_o     (),
        /* verilator lint_on PINCONNECTEMPTY */
        .dl_va_i          (dl_va),
        .dl_write_i       (dl_write),
        .dl_mem_i         (dl_mem),
        .dl_ld_i          (dl_ld),
        .dl_vld_i         (dl_vld),
        .walk_req_o       (walk_req),
        .walk_abandon_o   (walk_abandon),
        .walk_lock_o      (walk_lock),
        .walk_addr_o      (walk_addr),
        .walk_we_o        (walk_we),
        .walk_wdata_o     (walk_wdata),
        .walk_acc_o       (walk_acc),
        .walk_grant_i     (walk_grant),
        .walk_rdata_i     (drsp_rdata_i),
        // A read that comes back was allowed when it was sent.
        .walk_pmp_allow_i (pmp_allow_walk || !pmp_rdy[2])
    );
`ifndef SYNTHESIS
    assign mmu_is_data = u_mmu.req_is_data_q;
    assign mmu_va = u_mmu.req_va_q;
    assign mmu_level = u_mmu.level_q;
    assign mmu_state = u_mmu.state_q;
    assign mmu_miss_d = u_mmu.miss_d;
    assign mmu_miss_f = u_mmu.miss_f;
`endif
  end else begin : g_bare
    wire unused_mmu = &{1'b0, csr_sum, csr_mxr, csr_satp, dl_va, dl_write, dl_mem, dl_ld, dl_vld, mmu_abort};
    // Pass full physical addresses to PMP. The FPGA data port still samples
    // the lookahead address so the access and its protection check line up.
    assign mmu_if_pa = fetch_va;
    assign mmu_if_xl = 1'b1;
    assign mmu_if_fault = 1'b0;
    assign mmu_if_fault_page = 1'b0;
    if (FPGA_TIMING) begin : g_registered
      logic valid_q, changed_q;
      always_ff @(posedge clk_i or negedge rst_ni)
        if (!rst_ni) begin
          mmu_d_pa <= '0;
          valid_q <= 1'b0;
          changed_q <= 1'b0;
        end else begin
          changed_q <= sfence_fire || mmu_abort;
          if (dl_ld) begin
            mmu_d_pa <= dl_va;
            valid_q <= dl_vld;
          end
        end
      assign mmu_d_xl = valid_q && !changed_q;
    end else begin : g_direct
      assign mmu_d_pa = mem_va;
      assign mmu_d_xl = 1'b1;
    end
    assign mmu_d_fault = 1'b0;
    assign mmu_d_fault_page = 1'b0;
    assign mmu_tlb2_hit = 1'b0;
    assign walk_req = 1'b0;
    assign walk_abandon = 1'b0;
    assign walk_lock = 1'b0;
    assign walk_addr = '0;
    assign walk_we = 1'b0;
    assign walk_wdata = '0;
    assign walk_acc = '0;
`ifndef SYNTHESIS
    assign mmu_is_data = '0;
    assign mmu_va = '0;
    assign mmu_level = '0;
    assign mmu_state = '0;
    assign mmu_miss_d = '0;
    assign mmu_miss_f = '0;
`endif
  end

  // ------------------------------------------------------------
  // PC and pipeline registers
  // ------------------------------------------------------------
  logic ex_done, ex_link_rd, ex_link_rs1;
  assign ex_done = idex_valid_q && !idex_exc_q && !ex_illegal && !trap_take &&
                   !freeze && !mem_stall && !ex_hold;
  assign ex_link_rd  = (idex_rd_q == 5'd1) || (idex_rd_q == 5'd5);
  assign ex_link_rs1 = (idex_rs1_addr_q == 5'd1) || (idex_rs1_addr_q == 5'd5);
  outcome_t ex_outcome;
  assign ex_outcome = '{
      done:    ex_done,
      branch:  idex_ctrl_q.branch,
      taken:   branch_taken,
      jumped:  ex_taken,
      to:      redirect_pc[38:1],
      call:    (idex_ctrl_q.jal || idex_ctrl_q.jalr) && ex_link_rd,
      ret:     idex_ctrl_q.jalr && ex_link_rs1 && !ex_link_rd,
      ind:     idex_ctrl_q.jalr && !(ex_link_rs1 && !ex_link_rd),
      guessed: idex_pred_q,
      wrong:   ex_mispredict
  };

  slop_fetch #(.DUAL(Dual)) u_fetch (
      .clk_i         (clk_i),
      .rst_ni        (rst_ni),
      .boot_pc_i     (boot_pc_i),
      .go_i          (!freeze && !mem_stall),
      .room1_i       (Dual ? !rem1 : !rem0),   // without lane 1 only the older entry is used
      .room2_i       (!rem0),
      .give1_o       (if_give1),
      .instr1_o      (fetch1),
      .give2_o       (if_give2),
      .instr2_o      (fetch2),
      .fault_o       (fetch_fault),
      .cause_o       (fetch_cause),
      .tval_o        (fetch_tval),
      .stall_o       (fetch_stall),
      .trap_i        (trap_take),
      .trap_pc_i     (trap_target),
      .flush_i       (flush),
      .flush_pc_i    (redirect_pc),
      .flush_jump_i  (idex_ctrl_q.branch || idex_ctrl_q.jal || idex_ctrl_q.jalr),
      .outcome_i     (ex_outcome),
      .mem_pc_i      (exmem_pc_q[6:1]),
      .priv_i        (priv),
      .satp_i        (csr_we && !csr_illegal && (csr_addr == 12'h180)),
      .va_o          (fetch_va),
      .pa_ok_i       (mmu_if_ok),
      .pa_i          (mmu_if_pa),
      .fault_i       (mmu_if_fault),
      .fault_page_i  (mmu_if_fault_page),
      .allow_i       (pmp_allow_fetch),
      .page_o        (fpa_q),
      .page_allow_i  (fpa_allow),
      .inval_i       (icache_inval_o),
      .block_i       (fencei_block),
      .ireq_valid_o  (ireq_valid_o),
      .ireq_ready_i  (ireq_ready_i),
      .ireq_addr_o   (ireq_addr_o),
      .irsp_valid_i  (irsp_valid_i),
      .irsp_rdata_i  (irsp_rdata_i),
      .irsp_wide_i   (irsp_wide_i)
  );
  // An uncacheable fetch may have side effects, so it is only made
  // for an instruction that will execute: it waits (slop_icache)
  // until no older instruction is left that could redirect or trap.
  assign ireq_spec_o = ifid_valid_q || idex_valid_q || exmem_valid_q || memwb_valid_q;

  // FENCE.I marker travelling with EX/MEM (qualified by
  // exmem_valid_q; same update condition as the EX/MEM register).
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      exmem_fencei_q <= 1'b0;
    end else if (!trap_take && !freeze && !mem_stall) begin
      exmem_fencei_q <= ex_fencei;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ifid_valid_q <= 1'b0;
      idex_valid_q <= 1'b0;
      exmem_valid_q <= 1'b0;
      memwb_valid_q <= 1'b0;
      ifid1_valid_q <= 1'b0;
      idex1_valid_q <= 1'b0;
      exmem1_valid_q <= 1'b0;
      memwb1_valid_q <= 1'b0;
      ifid_pc_q <= 64'd0;
      ifid_pred_q <= 1'b0;
      ifid_ptgt_q <= 64'd0;
      ifid_instr_q <= 32'd0;
      ifid_exc_q <= 1'b0;
      ifid_cause_q <= 64'd0;
      ifid_rvc_q <= 1'b0;
      ifid_parcel_q <= 16'd0;
      ifid_tval_q <= 64'd0;
      idex_rvc_q <= 1'b0;
      idex_pc_q <= 64'd0;
      idex_pred_q <= 1'b0;
      idex_ptgt_q <= 64'd0;
      idex_ctrl_q <= '0;
      idex_imm_q <= 64'd0;
      idex_instr_q <= 32'd0;
      idex_rs1_q <= 64'd0;
      idex_rs2_q <= 64'd0;
      idex_rs1_addr_q <= 5'd0;
      idex_rs2_addr_q <= 5'd0;
      idex_rd_q <= 5'd0;
      idex_exc_q <= 1'b0;
      idex_cause_q <= 64'd0;
      idex_tval_q <= 64'd0;
      exmem_pc_q <= 64'd0;
      exmem_ctrl_q <= '0;
      exmem_result_q <= 64'd0;
      exmem_addr_q <= 64'd0;
      exmem_store_data_q <= 64'd0;
      exmem_rd_q <= 5'd0;
      exmem_exc_q <= 1'b0;
      exmem_cause_q <= 64'd0;
      exmem_tval_q <= 64'd0;
      memwb_pc_q <= 64'd0;
      memwb_result_q <= 64'd0;
      memwb_rd_q <= 5'd0;
      memwb_mulh_q <= 1'b0;
      memwb_cryh_q <= 1'b0;
      memwb_reg_write_q <= 1'b0;
      memwb_exc_q <= 1'b0;
      memwb_cause_q <= 64'd0;
      memwb_tval_q <= 64'd0;
      ifid1_pc_q <= 64'd0;
      ifid1_instr_q <= 32'd0;
      ifid1_rvc_q <= 1'b0;
      ifid1_parcel_q <= 16'd0;
      ifid1_pred_q <= 1'b0;
      ifid1_ptgt_q <= 64'd0;
      idex1_old_q <= 1'b0;
      idex1_pc_q <= 64'd0;
      idex1_imm_q <= 64'd0;
      idex1_rs1_q <= 64'd0;
      idex1_rs2_q <= 64'd0;
      idex1_rs1_addr_q <= 5'd0;
      idex1_rs2_addr_q <= 5'd0;
      idex1_rd_q <= 5'd0;
      idex1_alu_op_q <= slop_pkg::ALU_ADD;
      idex1_word_q <= 1'b0;
      idex1_src_imm_q <= 1'b0;
      idex1_a_pc_q <= 1'b0;
      exmem1_old_q <= 1'b0;
      exmem1_result_q <= 64'd0;
      exmem1_rd_q <= 5'd0;
      memwb1_old_q <= 1'b0;
      memwb1_result_q <= 64'd0;
      memwb1_rd_q <= 5'd0;
    end else if (trap_take) begin
      // Precise trap entry: empty the pipeline.
      ifid_valid_q <= 1'b0;
      idex_valid_q <= 1'b0;
      exmem_valid_q <= 1'b0;
      memwb_valid_q <= 1'b0;
      ifid1_valid_q <= 1'b0;
      idex1_valid_q <= 1'b0;
      exmem1_valid_q <= 1'b0;
      memwb1_valid_q <= 1'b0;
      ifid_exc_q <= 1'b0;
    end else if (!freeze && !mem_stall) begin
      // (mem_stall holds every pipeline register; the parked
      // MEM access retries once its translation resolves.)
      memwb_valid_q <= exmem_valid_q;
      memwb_pc_q <= exmem_pc_q;
      memwb_result_q <= exmem_mul ? mul_lo : exmem_cry ? cry_lo : mem_result;
      memwb_rd_q <= exmem_rd_q;
      memwb_mulh_q <= exmem_mulh;
      memwb_cryh_q <= exmem_cryh;
      memwb_reg_write_q <= exmem_ctrl_q.reg_write;
      memwb_ev_q <= exmem_ev;
      memwb_fp_write_q <= exmem_ctrl_q.fp_rd;
      memwb_exc_q <= mem_exc;
      memwb_cause_q <= mem_cause;
      memwb_tval_q <= mem_tval;

      memwb1_valid_q <= exmem1_valid_q;
      memwb1_old_q <= exmem1_old_q;
      memwb1_result_q <= exmem1_result_q;
      memwb1_rd_q <= exmem1_rd_q;
      // A redirect by lane 0 squashes lane 1 if that is the younger.
      exmem1_valid_q <= idex1_valid_q && !(flush && !idex1_old_q);
      exmem1_old_q <= idex1_old_q;
      exmem1_result_q <= alu1_result;
      exmem1_rd_q <= idex1_rd_q;

      exmem_valid_q <= idex_valid_q && !ex_hold;
      exmem_pc_q <= idex_pc_q;
      exmem_ctrl_q <= idex_ctrl_q;
      exmem_result_q <= ex_result;
      exmem_addr_q <= alu_result;
      exmem_store_data_q <= idex_ctrl_q.fp_rs2 ? ex_frs2 : ex_rs2;
      exmem_vm_q <= idex_instr_q[25];
      exmem_vs2_q <= idex_instr_q[24:20];
      exmem_vec_stride_q <= ex_rs2;
      exmem_vec_nf_q <= idex_instr_q[31:29];
      exmem_rd_q <= idex_rd_q;
      exmem_exc_q <= ex_exc;
      exmem_cause_q <= ex_cause;
      exmem_tval_q <= ex_tval;

      if (ex_hold) begin
        // Hold the EX instruction (a vector op re-executes next
        // cycle against the updated VRF; a multi-cycle unit keeps
        // working). Refresh its source operands with this
        // cycle's forwarded values: the producers keep draining
        // through MEM/WB and would fall out of forwarding range.
        idex_rs1_q <= ex_rs1;
        idex_rs2_q <= ex_rs2;
        idex_frs1_q <= ex_frs1;
        idex_frs2_q <= ex_frs2;
        idex_frs3_q <= ex_frs3;
      end else if (stall || flush) begin
        idex_valid_q <= 1'b0;
        idex1_valid_q <= 1'b0;
      end else if (irq_inject) begin
        idex1_valid_q <= 1'b0;
        // The fetched instruction has not executed; epc will
        // point at it so it re-executes after the handler.
        idex_valid_q <= 1'b1;
        idex_pc_q <= ifid_pc_q;
        idex_ctrl_q <= '0;
        idex_imm_q <= 64'd0;
        idex_instr_q <= 32'd0;
        idex_rvc_q <= 1'b0;
        idex_pred_q <= 1'b0;
        idex_rs1_q <= 64'd0;
        idex_rs2_q <= 64'd0;
        idex_rs1_addr_q <= 5'd0;
        idex_rs2_addr_q <= 5'd0;
        idex_rd_q <= 5'd0;
        idex_exc_q <= 1'b1;
        idex_cause_q <= irq_cause;
        idex_tval_q <= 64'd0;
      end else begin
        idex_valid_q <= ifid_valid_q;
        idex_pc_q <= is_from1 ? ifid1_pc_q : ifid_pc_q;
        idex_ctrl_q <= ifid_exc_q ? '0 : is_ctrl;
        idex_imm_q <= is_imm;
        idex_instr_q <= is_from1 ? (ifid1_rvc_q ? {16'b0, ifid1_parcel_q} : ifid1_instr_q)
                                 : (ifid_rvc_q ? {16'b0, ifid_parcel_q} : ifid_instr_q);
        idex_rvc_q <= is_from1 ? ifid1_rvc_q : ifid_rvc_q;
        idex_pred_q <= is_from1 ? ifid1_pred_q : ifid_pred_q;
        idex_ptgt_q <= is_from1 ? ifid1_ptgt_q : ifid_ptgt_q;
        idex_rs1_q <= is_rs1_val;
        idex_rs2_q <= is_rs2_val;
        idex_frs1_q <= id_frs1_val;
        idex_frs2_q <= id_frs2_val;
        idex_frs3_q <= id_frs3_val;
        idex_rs3_addr_q <= is_rs3;
        idex_rs1_addr_q <= is_rs1;
        idex_rs2_addr_q <= is_rs2;
        idex_rd_q <= is_rd;
        idex_exc_q <= id_exc;
        idex_cause_q <= id_cause;
        idex_tval_q <= id_tval;
        // Lane 1: the older instruction if id_swap, else the younger
        // (contents do not matter without a pair).
        idex1_valid_q <= pair;
        idex1_old_q <= id_swap;
        idex1_pc_q <= id_swap ? ifid_pc_q : ifid1_pc_q;
        idex1_imm_q <= id_swap ? id_imm : id1_imm;
        idex1_rs1_q <= id_swap ? rf_byp[0] : rf_byp[2];
        idex1_rs2_q <= id_swap ? rf_byp[1] : rf_byp[3];
        idex1_rs1_addr_q <= id_swap ? id_rs1 : id1_rs1;
        idex1_rs2_addr_q <= id_swap ? id_rs2 : id1_rs2;
        idex1_rd_q <= id_swap ? id_rd : id1_rd;
        idex1_alu_op_q <= id_swap ? id_ctrl.alu_op : id1_ctrl.alu_op;
        idex1_word_q <= id_swap ? id_ctrl.word_op : id1_ctrl.word_op;
        idex1_src_imm_q <= id_swap ? id_ctrl.alu_src_imm : id1_ctrl.alu_src_imm;
        idex1_a_pc_q <= id_swap ? id_ctrl.alu_a_pc : id1_ctrl.alu_a_pc;
      end

      // IF/ID (the queue of two).
      if (flush) begin
        ifid_valid_q <= 1'b0;
        ifid1_valid_q <= 1'b0;
        ifid_exc_q <= 1'b0;
      end else begin
        if (!rem0) begin
          ifid_valid_q <= if_give1;
          ifid_exc_q <= if_give1 && fetch_fault;
          if (if_give1) begin
            ifid_pc_q <= fetch1.pc;
            ifid_instr_q <= fetch_fault ? 32'd0 : fetch1.instr;
            ifid_cause_q <= fetch_cause;
            ifid_rvc_q <= fetch1.rvc && !fetch_fault;
            ifid_pred_q <= fetch1.pred;
            ifid_ptgt_q <= fetch1.ptgt;
            ifid_parcel_q <= fetch1.parcel;
            ifid_tval_q <= fetch_tval;
          end
        end else if (id_go) begin
          // The younger one moves up.
          ifid_exc_q <= 1'b0;
          ifid_pc_q <= ifid1_pc_q;
          ifid_instr_q <= ifid1_instr_q;
          ifid_rvc_q <= ifid1_rvc_q;
          ifid_pred_q <= ifid1_pred_q;
          ifid_ptgt_q <= ifid1_ptgt_q;
          ifid_parcel_q <= ifid1_parcel_q;
        end
        if (!rem1) begin
          ifid1_valid_q <= rem0 ? if_give1 : if_give2;
          ifid1_pc_q <= rem0 ? fetch1.pc : fetch2.pc;
          ifid1_instr_q <= rem0 ? fetch1.instr : fetch2.instr;
          ifid1_rvc_q <= rem0 ? fetch1.rvc : fetch2.rvc;
          ifid1_pred_q <= rem0 ? fetch1.pred : fetch2.pred;
          ifid1_ptgt_q <= rem0 ? fetch1.ptgt : fetch2.ptgt;
          ifid1_parcel_q <= rem0 ? fetch1.parcel : fetch2.parcel;
        end
      end
    end
  end

`ifndef SYNTHESIS
  // ------------------------------------------------------------
  // Commit trace (simulation only, issue #8)
  // ------------------------------------------------------------
  // With the plusarg +slop_trace=<file>, every retired
  // instruction and every trap taken is written to <file>, one
  // line each, to compare with Spike and with the other core (format in
  // docs/VERIFICATION.md):
  //   I <cycle> <priv> <pc> <insn> [x<n>=<v>] [f<n>=<v>]
  //     [c<csr>=<v>] [m<va>:<bytes>=<v>] [v<n>=<VLEN bits>]...
  //   E <cycle> <priv> <epc> <cause> <tval>
  // An instruction retires in WB on the minstret condition
  // (memwb_valid_q && !memwb_exc_q && !mem_stall). What MEM/WB
  // does not carry (instruction bits, privilege, and the CSR,
  // fflags, store and VRF side effects) rides along in shadow
  // registers loaded under the pipeline registers' own update
  // conditions. Nothing here feeds back into the design; without
  // the plusarg nothing is written. The plusarg is read only in builds
  // with +define+SLOP_COMMIT_TRACE (core_tb, sim/Makefile): Verilator
  // aborts a $value$plusargs call in a harness that never called
  // commandArgs (e.g. fpga_ocl_tb).
  int          tr_fd;
  initial begin
    tr_fd = 0;
`ifdef SLOP_COMMIT_TRACE
    begin
      string path;
      if ($value$plusargs("slop_trace=%s", path)) begin
        tr_fd = $fopen(path, "w");
        if (tr_fd == 0) $error("slop_core: cannot open trace file %s", path);
      end
    end
`endif
  end
  final if (tr_fd != 0) $fclose(tr_fd);

  logic [63:0] tr_cycle_q;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) tr_cycle_q <= 64'd0;
    else         tr_cycle_q <= tr_cycle_q + 64'd1;
  end

  // Shadow of the VRF: every write (vector unit or MEM
  // sequencer), byte-masked, so a retiring vector instruction
  // can log the whole registers it wrote.
  logic [63:0] tr_vrf_q [256];
  initial for (int i = 0; i < 256; i++) tr_vrf_q[i] = 64'd0;
  always @(posedge clk_i) begin
    if (vrf_we) begin
      for (int b = 0; b < 8; b++) begin
        if (vrf_wbe[b]) tr_vrf_q[vrf_wa][b*8 +: 8] <= vrf_wd[b*8 +: 8];
      end
    end
  end
  // VRF rows (registers) written this cycle, by owner: the
  // vector unit serves the instruction in EX, the load/store
  // sequencer the one in MEM (never both in one cycle).
  logic [31:0] tr_vu_row, tr_vls_row;
  assign tr_vu_row = (vrf_we && !vls_is) ? (32'd1 << vrf_wa[7:3]) : 32'd0;
  assign tr_vls_row = (vrf_we && vls_is) ? (32'd1 << vrf_wa[7:3]) : 32'd0;

  // Scalar store issued by the instruction in MEM (its final,
  // write phase for an AMO; a failing SC issues none).
  logic tr_st_fire;
  assign tr_st_fire = mem_issue && dreq_ready_i && mem_write_phase &&
                      !mem_fencei && !vls_is;
  logic [4:0] tr_ff_flags;
  assign tr_ff_flags = vec_fflags_we ? vec_fflags : fpu_flags;
  // The pipeline registers advance (EX->MEM->WB) at this edge.
  logic tr_adv;
  assign tr_adv = !trap_take && !freeze && !mem_stall;

  // Lane 1: pc and raw instruction (rd and result are in MEM/WB).
  logic [63:0] tr1_m_pc_q, tr1_w_pc_q;
  logic [31:0] tr1_x_instr_q, tr1_m_instr_q, tr1_w_instr_q;
  logic        tr1_x_rvc_q, tr1_m_rvc_q, tr1_w_rvc_q;
  always @(posedge clk_i) begin
    if (tr_adv) begin
      tr1_w_pc_q <= tr1_m_pc_q;
      tr1_w_instr_q <= tr1_m_instr_q;
      tr1_w_rvc_q <= tr1_m_rvc_q;
      tr1_m_pc_q <= idex1_pc_q;
      tr1_m_instr_q <= tr1_x_instr_q;
      tr1_m_rvc_q <= tr1_x_rvc_q;
      if (!ex_hold) begin
        tr1_x_rvc_q <= id_swap ? ifid_rvc_q : ifid1_rvc_q;
        tr1_x_instr_q <= id_swap
            ? (ifid_rvc_q ? {16'b0, ifid_parcel_q} : ifid_instr_q)
            : (ifid1_rvc_q ? {16'b0, ifid1_parcel_q} : ifid1_instr_q);
      end
    end
  end
  task automatic tr1_write;
    if (tr1_w_rvc_q)
      $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, tr_w_priv_q, tr1_w_pc_q,
              tr1_w_instr_q[15:0]);
    else
      $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, tr_w_priv_q, tr1_w_pc_q, tr1_w_instr_q);
    if (memwb1_rd_q != 5'd0) $fwrite(tr_fd, " x%0d=%h", memwb1_rd_q, memwb1_result_q);
    $fwrite(tr_fd, "\n");
  endtask

  logic [31:0] tr_x_vregs_q;  // rows the EX instruction wrote so far
  logic [31:0] tr_m_instr_q, tr_w_instr_q;
  logic        tr_m_rvc_q, tr_w_rvc_q;
  logic [1:0]  tr_m_priv_q, tr_w_priv_q;
  logic        tr_m_csr_q, tr_w_csr_q;
  logic [11:0] tr_w_csr_addr_q;
  logic [63:0] tr_w_csr_val_q;
  logic        tr_m_ff_q, tr_w_ff_q;
  logic [4:0]  tr_m_ffv_q, tr_w_ffv_q;
  logic [31:0] tr_m_vregs_q, tr_w_vregs_q;
  logic        tr_m_st_q, tr_w_st_q;
  logic [63:0] tr_m_st_addr_q, tr_w_st_addr_q;
  logic [63:0] tr_m_st_data_q, tr_w_st_data_q;
  logic [1:0]  tr_m_st_size_q, tr_w_st_size_q;
  always @(posedge clk_i) begin
    if (trap_take || ex_advance) tr_x_vregs_q <= 32'd0;
    else                         tr_x_vregs_q <= tr_x_vregs_q | tr_vu_row;
    if (tr_adv) begin
      // MEM -> WB. A CSR write committed at the previous edge
      // (EX->MEM), so the CSR unit's trace read mux now shows
      // the written CSR's new value.
      tr_w_instr_q <= tr_m_instr_q;
      tr_w_rvc_q <= tr_m_rvc_q;
      tr_w_priv_q <= tr_m_priv_q;
      tr_w_csr_q <= tr_m_csr_q;
      tr_w_csr_addr_q <= u_csr.trace_waddr_q;
      tr_w_csr_val_q <= u_csr.trace_wval;
      tr_w_ff_q <= tr_m_ff_q;
      tr_w_ffv_q <= tr_m_ffv_q;
      tr_w_vregs_q <= tr_m_vregs_q | tr_vls_row;
      // (A store that hits issues and leaves MEM in the same cycle.)
      tr_w_st_q <= tr_m_st_q || tr_st_fire;
      tr_w_st_addr_q <= tr_st_fire ? mem_va : tr_m_st_addr_q;
      tr_w_st_data_q <= tr_st_fire ? eff_store_data : tr_m_st_data_q;
      tr_w_st_size_q <= tr_st_fire ? exmem_ctrl_q.funct3[1:0] : tr_m_st_size_q;
      // EX -> MEM (privilege as executed: xRET changes it at
      // this very edge).
      tr_m_instr_q <= idex_instr_q;
      tr_m_rvc_q <= idex_rvc_q;
      tr_m_priv_q <= priv;
      tr_m_csr_q <= csr_we;
      tr_m_ff_q <= (csr_fflags_we || vec_fflags_we) && (tr_ff_flags != 5'd0);
      tr_m_ffv_q <= u_csr.fflags_q | tr_ff_flags;
      tr_m_vregs_q <= tr_x_vregs_q | tr_vu_row;
      tr_m_st_q <= 1'b0;
    end else begin
      // MEM holds (its access is in flight): collect its effects.
      tr_m_vregs_q <= tr_m_vregs_q | tr_vls_row;
      if (tr_st_fire) begin
        tr_m_st_q <= 1'b1;
        tr_m_st_addr_q <= mem_va;
        tr_m_st_data_q <= eff_store_data;
        tr_m_st_size_q <= exmem_ctrl_q.funct3[1:0];
      end
    end
  end

  // The rows the WB instruction wrote, captured as it enters WB
  // (with this edge's VRF write merged in). The shadow itself can
  // change before the instruction retires: a younger vector load
  // in MEM stalls retirement while it writes the VRF, possibly the
  // same registers.
  function automatic logic [63:0] tr_merge(input logic [63:0] old_w,
                                           input logic [63:0] wd,
                                           input logic [7:0] be);
    logic [63:0] w;
    w = old_w;
    for (int b = 0; b < 8; b++) if (be[b]) w[b*8 +: 8] = wd[b*8 +: 8];
    return w;
  endfunction
  logic [31:0] tr_w_rows_next;
  assign tr_w_rows_next = tr_m_vregs_q | tr_vls_row;
  // Packed: Verilator 5.020 rejects delayed assignments to an
  // unpacked array inside a for loop (BLKLOOPINIT).
  logic [255:0][63:0] tr_w_vsnap_q;
  initial for (int i = 0; i < 256; i++) tr_w_vsnap_q[i] = 64'd0;
  always @(posedge clk_i) begin
    if (tr_adv && (tr_w_rows_next != 32'd0)) begin
      for (int i = 0; i < 256; i++) begin
        if (tr_w_rows_next[i / 8]) begin
          tr_w_vsnap_q[i] <= (vrf_we && (vrf_wa == 8'(i)))
                             ? tr_merge(tr_vrf_q[i], vrf_wd, vrf_wbe)
                             : tr_vrf_q[i];
        end
      end
    end
  end

  always @(posedge clk_i) begin
    if ((tr_fd != 0) && chk_live_q) begin
      if (retire1 && memwb1_old_q) tr1_write();
      if (memwb_valid_q && !memwb_exc_q && !mem_stall && !freeze) begin
        if (tr_w_rvc_q) begin
          $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, tr_w_priv_q,
                  memwb_pc_q, tr_w_instr_q[15:0]);
        end else begin
          $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, tr_w_priv_q,
                  memwb_pc_q, tr_w_instr_q);
        end
        if (memwb_reg_write_q && (memwb_rd_q != 5'd0))
          $fwrite(tr_fd, " x%0d=%h", memwb_rd_q, wb_result);
        if (memwb_fp_write_q)
          $fwrite(tr_fd, " f%0d=%h", memwb_rd_q, memwb_result_q);
        if (tr_w_csr_q)
          $fwrite(tr_fd, " c%h=%h", tr_w_csr_addr_q, tr_w_csr_val_q);
        if (tr_w_ff_q)
          $fwrite(tr_fd, " c001=%h", {59'd0, tr_w_ffv_q});
        if (tr_w_st_q)
          $fwrite(tr_fd, " m%h:%0d=%h", tr_w_st_addr_q,
                  4'd1 << tr_w_st_size_q, tr_w_st_data_q);
        for (int r = 0; r < 32; r++) begin
          if (tr_w_vregs_q[r]) begin
            $fwrite(tr_fd, " v%0d=", r);
            for (int w = 7; w >= 0; w--) begin
              $fwrite(tr_fd, "%h", tr_w_vsnap_q[8'(r * 8 + w)]);
            end
          end
        end
        $fwrite(tr_fd, "\n");
      end
      if (retire1 && !memwb1_old_q) tr1_write();
      if (trap_take) begin
        $fwrite(tr_fd, "E %0d %0d %h %h %h\n", tr_cycle_q, tr_w_priv_q,
                memwb_pc_q, memwb_cause_q, memwb_tval_q);
      end
    end
  end
`endif
endmodule
`default_nettype wire
