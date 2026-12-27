// slop_ooo_rob alone, with registers in front of it, so that a timing tool
// sees one cycle from register to register, and with a port for each field
// that it uses, so that a testbench needs no layout of the structs (#188).
`default_nettype none
module slop_ooo_rob_top
  import slop_ooo_pkg::*;
#(
    parameter int unsigned PLACES = WINDOW
) (
    input  wire                             clk_i,
    input  wire                             rst_ni,
    input  wire  [NUM_LANES-1:0]            in_valid_i,
    input  wire  [NUM_LANES-1:0][ROB_W:0]   in_rob_i,
    input  wire  [NUM_LANES-1:0][2:0]       in_unit_i,
    input  wire  [NUM_LANES-1:0]            in_safe_i,
    input  wire  [NUM_LANES-1:0]            in_writes_i,
    input  wire  [NUM_LANES-1:0]            in_fpd_i,
    input  wire  [NUM_LANES-1:0][4:0]       in_rd_i,
    input  wire  [NUM_LANES-1:0][63:0]      in_pc_i,
    input  wire  [NUM_LANES-1:0][31:0]      in_insn_i,
    input  wire  [NUM_LANES+2:0]            rep_valid_i,
    input  wire  [NUM_LANES+2:0][ROB_W-1:0] rep_at_i,
    input  wire  [NUM_LANES+2:0]            rep_done_i,
    input  wire  [NUM_LANES+2:0]            rep_shut_i,
    input  wire  [NUM_LANES+2:0]            rep_fail_i,
    input  wire                             runs_valid_i,
    input  wire  [ROB_W:0]                  runs_rob_i,
    input  wire                             next_to_head_i,
    input  wire  [63:0]                     next_pc_i,
    output logic [NUM_LANES-1:0]            com_valid_o,
    output logic [NUM_LANES-1:0]            com_writes_o,
    output logic [NUM_LANES-1:0]            com_fpd_o,
    output logic [NUM_LANES-1:0][4:0]       com_rd_o,
    output logic [NUM_LANES-1:0]            com_is_store_o,
    output logic [NUM_LANES-1:0]            com_is_branch_o,
    output logic [NUM_LANES-1:0]            com_is_load_o,
    output logic [NUM_LANES-1:0]            com_is_call_o,
    output wire                             flush_valid_o,
    output wire                             flush_steer_o,
    output wire  [63:0]                     flush_pc_o,
    output wire                             flush_to_head_o,
    output wire                             any_open_o,
    output wire  [ROB_W:0]                  open_o,
    output wire                             any_other_o,
    output wire  [ROB_W:0]                  other_o,
    output wire  [ROB_W:0]                  oldest_o
);
  uop_t    [NUM_LANES-1:0] uop, uop_q;
  report_t [NUM_LANES+2:0] report, report_q;
  head_runs_t              head_runs_q;
  head_next_t              head_next_q;
  commit_t [NUM_LANES-1:0] commit;
  flush_t                  flush;
  progress_t               progress;
  always_comb begin
    uop = '0;
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      uop[l].d.valid  = in_valid_i[l];
      uop[l].d.unit   = unit_e'(in_unit_i[l]);
      uop[l].d.safe   = in_safe_i[l];
      uop[l].d.writes = in_writes_i[l];
      uop[l].d.fpd    = in_fpd_i[l];
      uop[l].d.rd     = in_rd_i[l];
      uop[l].d.pc     = in_pc_i[l];
      uop[l].d.insn   = in_insn_i[l];
      uop[l].rob      = in_rob_i[l];
      com_valid_o[l]     = commit[l].valid;
      com_writes_o[l]    = commit[l].writes;
      com_fpd_o[l]       = commit[l].fpd;
      com_rd_o[l]        = commit[l].rd;
      com_is_store_o[l]  = commit[l].is_store;
      com_is_branch_o[l] = commit[l].is_branch;
      com_is_load_o[l]   = commit[l].is_load;
      com_is_call_o[l]   = commit[l].is_call;
    end
    for (int k = 0; k < int'(NUM_LANES) + 3; k++) begin
      report[k] = '{valid: rep_valid_i[k], at: rep_at_i[k], done: rep_done_i[k],
                    shut: rep_shut_i[k], fail: rep_fail_i[k]};
      // Only lane 0, the load pipe and the head say that something failed, and
      // the store queue says only done.
      if ((k != 0) && (k != int'(NUM_LANES)) && (k != int'(NUM_LANES) + 2)) report[k].fail = 1'b0;
      if (k == int'(NUM_LANES) + 1) report[k].shut = 1'b0;
    end
  end
  always_ff @(posedge clk_i) begin
    uop_q       <= uop;
    report_q    <= report;
    head_runs_q <= '{valid: runs_valid_i, rob: runs_rob_i};
    head_next_q <= '{to_head: next_to_head_i, pc: next_pc_i};
  end
  slop_ooo_rob #(.PLACES(PLACES)) u_rob (
      .clk_i, .rst_ni, .uop_i(uop_q), .report_i(report_q), .head_runs_i(head_runs_q),
      .head_next_i(head_next_q), .commit_o(commit), .flush_o(flush), .progress_o(progress));
  assign flush_valid_o   = flush.valid;
  assign flush_steer_o   = flush.steer;
  assign flush_pc_o      = flush.pc;
  assign flush_to_head_o = flush.to_head;
  assign any_open_o      = progress.any_open;
  assign open_o          = progress.open;
  assign any_other_o     = progress.any_other;
  assign other_o         = progress.other;
  assign oldest_o        = progress.oldest;
endmodule
`default_nettype wire
