// Head exception ordering (#192). The ROB supplies flush. We check how the
// head acts on it, not that the right instruction is oldest or retires.
`default_nettype none
module fv_ooo_head_effects import slop_ooo_pkg::*; (
    input wire                                clk_i, rst_ni,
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
    input wire                                vec_fault_i,
    input wire [1:0]                          example_i,
    input wire [3:0]                          cycle_i,
    output logic                              ok, stimulus, reached
);
  slop_ooo_head dut (
      .clk_i, .rst_ni, .flush_i, .uop_i, .ctrl_i, .wait_i, .places_i, .won_i, .wake_i,
      .progress_i, .left_i, .opnd_i, .book_taken_i, .none_before_i, .csr_rdata_i, .csr_rmw_rdata_i,
      .mstatus_i, .csr_illegal_i, .sys_illegal_i, .ret_pc_i, .priv_i, .irq_i, .irq_pend_i,
      .irq_cause_i, .trap_target_i, .trap_halt_i, .pa_ok_i, .pa_i, .pa_fault_i, .pa_fault_page_i,
      .pa_allow_i, .pte_written_i, .pa_cached_i, .rsp_i, .rsp_data_i, .put_i, .put_ready_i,
      .fpu_done_i, .fpu_result_i, .frm_i, .vec_illegal_i, .vec_done_i, .vec_scalar_i,
      .vec_vl_i, .vec_access_i, .vec_req_i, .vec_over_i, .vec_fault_i);

  // Slang cannot import the local enums of slop_ooo_head.
  localparam logic [3:0] IDLE = 0, EXEC = 4, MEM = 5, TRAP = 9, FAIL = 14;
  localparam logic [2:0] NONE = 0, TAKE_TRAP = 1, RETURN = 2, SFENCE = 3, WRITE_CSR = 4;
  wire [3:0] state = dut.state_q;
  wire [2:0] effect = dut.effect_q;
  wire report_t report = dut.report_o;
  wire rob_t rob = dut.run_q.rob;
  wire [63:0] pc = dut.run_q.pc;
  wire [63:0] va = dut.va_q;

  // An interrupt marker carries the bits of the interrupted instruction.
  // It must discard its controls, even if that instruction would write a CSR.
  logic safe;
  wire cancel = state == EXEC && dut.run_q.stop && dut.run_q.what == STOP_IRQ &&
                dut.run_q.c == '0 && !irq_i;
  // A translation fault has no valid PA. A completed translation can still
  // be refused by PMP or be too wide. No assumption on unrelated replies.
  wire denied = state == MEM && !dut.run_q.stop && dut.run_q.c.mem_write && !dut.run_q.c.vec &&
                (pa_ok_i ? (!pa_allow_i || |pa_i[63:56]) : pa_fault_i);
  wire flush = state == FAIL && flush_i.valid;
  always_comb begin
    safe = dut.trap_o == (flush && effect == TAKE_TRAP) &&
           dut.ret_o == (flush && effect == RETURN) &&
           dut.sfence_o == (flush && effect == SFENCE) &&
           dut.context_o == (flush && effect == WRITE_CSR) &&
           dut.trap_halted_o == (state == TRAP && trap_halt_i && progress_i.oldest == rob);
    for (int l = 0; l < int'(NUM_LANES); l++)
      if (uop_i[l].d.valid && uop_i[l].d.unit == U_STOP && uop_i[l].d.op[1:0] == STOP_IRQ)
        safe &= dut.in[l].c == '0;
    // Non-steering CSR writes in EXEC are not deferred.
    if (cancel || denied || state == TRAP || state == FAIL)
      safe &= !dut.gone_o && !dut.req_o && dut.csr_we_o == dut.context_o;
  end

  // Check one transition from any state. TRAP may stall, then FAIL must
  // hold its redirect and pending effect for any number of cycles.
  logic safe_q, cancel_q, denied_q, page_q, trap_q, halt_q, fail_q, flush_q;
  logic [2:0] effect_q;
  logic [63:0] pc_q, va_q, cause_q, tval_q, target_q;
  head_next_t next_q;
  rob_t rob_q;
  always_ff @(posedge clk_i) begin
    safe_q <= safe;
    cancel_q <= cancel;
    denied_q <= denied;
    page_q <= pa_fault_i && pa_fault_page_i;
    trap_q <= state == TRAP;
    halt_q <= trap_halt_i;
    fail_q <= state == FAIL;
    flush_q <= flush_i.valid;
    effect_q <= effect;
    rob_q <= rob;
    pc_q <= pc;
    va_q <= va;
    cause_q <= dut.trap_cause_o;
    tval_q <= dut.trap_tval_o;
    target_q <= trap_target_i;
    next_q <= dut.next_o;
  end
  always_comb begin
    ok = safe_q;
    if (cancel_q || denied_q || trap_q || fail_q) begin
      ok &= !dut.over_o.valid && rob == rob_q && pc == pc_q && dut.trap_pc_o == pc_q;
      if (cancel_q || (trap_q && !halt_q))
        ok &= report.valid && report.fail && !report.done && !report.shut &&
              report.at == rob_q[ROB_W-1:0] && state == FAIL;
      else
        ok &= !report.valid;
    end
    if (cancel_q)
      ok &= effect == NONE && dut.next_o.to_head && dut.next_o.pc == pc_q;
    if (denied_q)
      ok &= state == TRAP && effect == TAKE_TRAP && dut.trap_tval_o == va_q &&
            dut.trap_cause_o == (page_q ? 64'd15 : 64'd7);
    if (trap_q || fail_q) begin
      ok &= effect == effect_q && dut.trap_cause_o == cause_q && dut.trap_tval_o == tval_q;
      if (trap_q)
        ok &= halt_q ? state == TRAP : (!dut.next_o.to_head && dut.next_o.pc == target_q);
      else
        ok &= flush_q ? state == IDLE : (state == FAIL && dut.next_o == next_q);
    end
  end

  // Only the reset witnesses and deliberate faults use this stimulus.
  // Send one interrupted or retried SD, hold TRAP for a cycle, delay flush.
  localparam logic [1:0] IRQ = 0, PMP = 1, HIGH = 2, PAGE = 3;
  wire marker = example_i == IRQ;
  wire reply = cycle_i == 6 && !marker;
  uop_t [NUM_LANES-1:0] offered;
  slop_pkg::ctrl_t [NUM_LANES-1:0] controls;
  always_comb begin
    offered = '0;
    controls = '0;
    if (cycle_i == 1) begin
      offered[0].rob = rob_t'(5);
      offered[0].d.pc = 64'h8000_0000;
      offered[0].d.target = 64'h8000_0004;
      offered[0].d.insn = 32'h0000_b023; // sd x0,0(x1)
      offered[0].d.valid = 1'b1;
      offered[0].d.unit = marker ? U_STOP : U_HEAD;
      offered[0].d.op = marker ? OP_W'(STOP_IRQ) : OP_W'(3);
      offered[0].d.bars = !marker;
      offered[0].d.uses1 = !marker;
      offered[0].d.rs1 = 5'd1;
      offered[0].src[0].used = !marker;
      offered[0].src[0].from.tag = tag_t'(1);
      controls[0].valid = 1'b1;
      controls[0].mem_write = 1'b1;
      controls[0].alu_src_imm = 1'b1;
      controls[0].funct3 = 3;
    end
    stimulus = uop_i == offered && ctrl_i == controls && wait_i == '0 && left_i == '0 &&
               !progress_i.any_other && progress_i.oldest == rob_t'(5) &&
               !rsp_i && !put_i.valid && !pte_written_i && opnd_i[0] == 64'h1234_5000 &&
               irq_i == (marker && cycle_i == 1) && trap_halt_i == (cycle_i == 7) &&
               trap_target_i == 64'h8000_0100 && flush_i.valid == (cycle_i == 10) &&
               (!flush_i.valid || (flush_i.steer && flush_i.to_head == marker &&
                flush_i.pc == (marker ? 64'h8000_0000 : trap_target_i))) &&
               pa_ok_i == (reply && example_i != PAGE) && pa_allow_i == (example_i != PMP) &&
               pa_fault_i == (reply && example_i == PAGE) && pa_fault_page_i == pa_fault_i &&
               pa_i == (example_i == HIGH ? 64'h0100_0000_1234_5000 : 64'h1234_5000);
    reached = 1'b1;
    case (cycle_i)
      2: reached = dut.gone_o;
      5: reached = marker ? cancel : state == EXEC;
      6: reached = marker ? report.fail && report.valid : denied;
      7: reached = marker ? state == FAIL : dut.trap_halted_o;
      8: reached = marker ? state == FAIL : state == TRAP;
      9: reached = state == FAIL && (marker ? !report.valid : report.valid && report.fail);
      10: reached = flush && !report.valid && dut.trap_o == !marker;
      11: reached = state == IDLE && !dut.trap_o;
      default: ;
    endcase
  end
endmodule
`default_nettype wire
