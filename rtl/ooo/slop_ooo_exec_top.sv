// slop_ooo_exec alone: its inputs in plain pieces for the testbench, and
// registers in front of them, so that a timing tool sees one cycle from
// register to register (#187). In the core flush_i, uop_i, wake_i and
// load_write_i do come from registers, the ..._go_i from a queue (one or two
// levels more), and m2_data_i and m2_ok_i are the ends of the longest paths of the
// data cache and the load pipe.
`default_nettype none
module slop_ooo_exec_top import slop_ooo_pkg::*; (
    input  wire                              clk_i,
    input  wire                              rst_ni,
    input  wire                              flush_i,
    // New registers
    input  wire  [NUM_LANES-1:0]             new_valid_i,
    input  wire  [NUM_LANES-1:0]             new_fp_i,
    input  wire  [NUM_LANES-1:0][REG_W-1:0]  new_tag_i,
    // ALUs and branches
    input  wire  [NUM_LANES-1:0]             alu_valid_i,
    input  wire  [NUM_LANES-1:0][ROB_W:0]    alu_rob_i,
    input  wire  [NUM_LANES-1:0]             alu_branch_i,
    input  wire  [NUM_LANES-1:0]             alu_jalr_i,
    input  wire  [NUM_LANES-1:0]             alu_both_i,
    input  wire  [NUM_LANES-1:0][OP_W-1:0]   alu_op_i,
    input  wire  [NUM_LANES-1:0][REG_W-1:0]  alu_dst_i,
    input  wire  [NUM_LANES-1:0]             alu_use_konst_i,
    input  wire  [NUM_LANES-1:0][63:0]       alu_konst_i,
    input  wire  [11:0]                      offset_i,
    input  wire  [63:0]                      target_i,
    input  wire                              guess_i,
    input  wire  [BRANCH_W-1:0]              branch_i,
    // Everybody else: slow units, load or store, data of a store, head
    input  wire                              slow_valid_i,
    input  wire                              mem_valid_i,
    input  wire                              data_valid_i,
    input  wire                              head_valid_i,
    // What they read: two for each lane, two for slow units, address, data, three for the head
    input  wire  [2*NUM_LANES+6:0]            src_fp_i,
    input  wire  [2*NUM_LANES+6:0][BANK_W-1:0] src_bank_i,
    input  wire  [2*NUM_LANES+6:0][REG_W-1:0] src_tag_i,
    input  wire  [2*NUM_LANES+6:0]            src_bet_i,      // not for slow units and the head
    // Load pipe
    input  wire                              bet_i,
    input  wire                              bet_fp_i,
    input  wire  [REG_W-1:0]                 bet_tag_i,
    input  wire  [63:0]                      m2_data_i,
    input  wire                              m2_ok_i,
    input  wire                              load_valid_i,
    input  wire                              load_fp_i,
    input  wire  [REG_W-1:0]                 load_tag_i,
    input  wire  [63:0]                      load_data_i,
    // The answers in G: the lanes, address, data of a store
    output logic [NUM_LANES+1:0]             came_o,
    // Operands
    output wire  [1:0][63:0]                 slow_opnd_o,
    output wire  [2:0][63:0]                 opnd_o,
    // Results
    output logic [NUM_LANES-1:0]             res_valid_o,
    output logic [NUM_LANES-1:0][REG_W-1:0]  res_tag_o,
    output logic [NUM_LANES-1:0][63:0]       res_data_o,
    output logic [NUM_LANES-1:0]             rep_valid_o,
    output logic [NUM_LANES-1:0][ROB_W-1:0]  rep_at_o,
    output logic [NUM_LANES-1:0]             rep_done_o,
    output logic [NUM_LANES-1:0]             rep_shut_o,
    output logic [NUM_LANES-1:0]             rep_fail_o,
    output wire                              br_valid_o,
    output wire  [BRANCH_W-1:0]              br_branch_o,
    output wire                              br_taken_o,
    output wire  [63:0]                      br_pc_o,
    output wire                              br_redirect_o
);
  localparam int SLOW = 2 * NUM_LANES;
  flush_t                  flush_q;
  uop_t    [NUM_LANES-1:0] uop_q;
  alu_go_t [NUM_LANES-1:0] alu_go_q;
  slow_go_t                slow_go_q;
  mem_go_t                 mem_go_q;
  data_go_t                data_go_q;
  head_go_t                head_go_q;
  wake_t                   wake_q;
  cache_tell_t             cache_tell_q;
  write_t                  load_write_q;
  logic                    m2_ok_q;
  reg_t [2*NUM_LANES+6:0]  src;
  always_comb
    for (int s = 0; s < 2 * NUM_LANES + 7; s++)
      src[s] = '{fp: src_fp_i[s], bank: src_bank_i[s], tag: src_tag_i[s]};

  always_ff @(posedge clk_i) begin
    flush_q       <= '0;
    flush_q.valid <= flush_i;
    uop_q         <= '0;
    alu_go_q      <= '0;
    for (int l = 0; l < NUM_LANES; l++) begin
      uop_q[l].d.valid      <= new_valid_i[l];
      uop_q[l].d.writes     <= new_valid_i[l];
      uop_q[l].dst.fp       <= new_fp_i[l];
      uop_q[l].dst.tag      <= new_tag_i[l];
      alu_go_q[l].valid     <= alu_valid_i[l];
      alu_go_q[l].rob       <= alu_rob_i[l];
      alu_go_q[l].is_branch <= alu_branch_i[l];
      alu_go_q[l].is_jalr   <= alu_jalr_i[l];
      alu_go_q[l].both      <= alu_both_i[l];
      alu_go_q[l].op        <= alu_op_i[l];
      alu_go_q[l].src       <= src[2*l+:2];
      alu_go_q[l].bet       <= src_bet_i[2*l+:2];
      alu_go_q[l].dst       <= alu_dst_i[l];
      alu_go_q[l].use_konst <= alu_use_konst_i[l];
      alu_go_q[l].konst     <= alu_konst_i[l];
      alu_go_q[l].offset    <= offset_i;
      alu_go_q[l].target    <= target_i;
      alu_go_q[l].taken     <= guess_i;
      alu_go_q[l].branch    <= branch_i;
    end
    slow_go_q         <= '0;
    slow_go_q.valid   <= slow_valid_i;
    slow_go_q.src     <= src[SLOW+:2];
    mem_go_q          <= '0;
    mem_go_q.valid    <= mem_valid_i;
    mem_go_q.base     <= src[SLOW+2];
    mem_go_q.bet      <= src_bet_i[SLOW+2];
    data_go_q         <= '0;
    data_go_q.valid   <= data_valid_i;
    data_go_q.src     <= src[SLOW+3];
    data_go_q.bet     <= src_bet_i[SLOW+3];
    head_go_q         <= '{valid: head_valid_i, src: src[SLOW+4+:3]};
    wake_q            <= '0;
    wake_q.bet        <= bet_i;
    wake_q.bet_fp     <= bet_fp_i;
    wake_q.bet_tag    <= bet_tag_i;
    cache_tell_q      <= '0;
    cache_tell_q.data <= m2_data_i;
    m2_ok_q           <= m2_ok_i;
    load_write_q      <= '{valid: load_valid_i, fp: load_fp_i, tag: load_tag_i, data: load_data_i};
  end

  write_t   [NUM_LANES-1:0] write;
  report_t  [NUM_LANES-1:0] report;
  resolve_t                 resolve;
  came_t                    came;
  slop_ooo_exec u_exec (
      .clk_i, .rst_ni, .flush_i(flush_q), .uop_i(uop_q), .alu_go_i(alu_go_q),
      .slow_go_i(slow_go_q), .mem_go_i(mem_go_q), .data_go_i(data_go_q), .head_go_i(head_go_q),
      .wake_i(wake_q), .cache_tell_i(cache_tell_q), .m2_ok_i(m2_ok_q),
      .load_write_i(load_write_q), .came_o(came), .slow_opnd_o, .opnd_o, .write_o(write),
      .report_o(report), .resolve_o(resolve));
  always_comb
    for (int l = 0; l < NUM_LANES; l++) begin
      res_valid_o[l] = write[l].valid;
      res_tag_o[l]   = write[l].tag;
      res_data_o[l]  = write[l].data;
      rep_valid_o[l] = report[l].valid;
      rep_at_o[l]    = report[l].at;
      rep_done_o[l]  = report[l].done;
      rep_shut_o[l]  = report[l].shut;
      rep_fail_o[l]  = report[l].fail;
    end
  always_ff @(posedge clk_i) came_o <= {came.data, came.mem, came.alu};
  assign br_valid_o    = resolve.valid;
  assign br_branch_o   = resolve.branch;
  assign br_taken_o    = resolve.taken;
  assign br_pc_o       = resolve.pc;
  assign br_redirect_o = resolve.redirect;
endmodule
`default_nettype wire
