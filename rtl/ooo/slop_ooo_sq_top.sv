// slop_ooo_sq alone, with registers in front of it, so that a timing tool
// sees one cycle from register to register, and with a port for each field
// that it uses, so that a testbench needs no layout of the structs (#191).
`default_nettype none
module slop_ooo_sq_top
  import slop_ooo_pkg::*;
#(
    parameter int unsigned PLACES = NUM_STORES
) (
    input  wire                         clk_i,
    input  wire                         rst_ni,
    input  wire                         search_valid_i,
    input  wire                         search_is_store_i,
    input  wire  [STORE_W:0]            search_store_i,
    input  wire  [ROB_W:0]              search_rob_i,
    input  wire  [11:0]                 search_offset_i,
    input  wire  [7:0]                  search_bytes_i,
    input  wire                         leave_valid_i,
    input  wire  [1:0]                  leave_answer_i,
    input  wire  [43:0]                 leave_page_i,
    input  wire                         go_valid_i,
    input  wire  [STORE_W:0]            go_store_i,
    input  wire  [63:0]                 data_i,
    input  wire  [NUM_LANES-1:0]        com_valid_i,
    input  wire  [NUM_LANES-1:0]        com_is_store_i,
    input  wire                         flush_i,
    input  wire lock_t [NUM_LOCKS-1:0]  lock_i,
    input  wire before_t                before_i,
    output logic                        none_o,
    input  wire                         put_ready_i,
    output wire                         overlap_o,
    output wire                         covers_o,
    output wire  [43:0]                 page_o,
    output wire  [63:0]                 data_o,
    output wire                         rep_valid_o,
    output wire  [ROB_W-1:0]            rep_at_o,
    output wire                         rep_done_o,
    output wire                         rep_shut_o,
    output wire                         rep_fail_o,
    output wire                         put_valid_o,
    output wire  [55:3]                 put_addr_o,
    output wire  [7:0]                  put_bytes_o,
    output wire  [63:0]                 put_data_o,
    output wire  [11:3]                 next_o,
    output wire  [STORE_W:0]            left_o
);
  search_t                 search_q;
  leave_t                  leave_q;
  data_go_t                data_go_q;
  commit_t [NUM_LANES-1:0] commit, commit_q;
  flush_t                  flush_q;
  logic    [63:0]          data_q;
  logic                    put_ready_q;
  lock_t   [NUM_LOCKS-1:0] lock_q;
  before_t                 before_q;
  found_t                  found;
  report_t                 report;
  store_put_t              put;
  always_comb begin
    commit = '0;
    for (int l = 0; l < int'(NUM_LANES); l++) begin
      commit[l].valid    = com_valid_i[l];
      commit[l].is_store = com_is_store_i[l];
    end
  end
  always_ff @(posedge clk_i) begin
    search_q    <= '{valid: search_valid_i, is_store: search_is_store_i, store: search_store_i,
                     rob: search_rob_i, offset: search_offset_i, bytes: search_bytes_i};
    leave_q     <= '{valid: leave_valid_i, at: '0, answer: answer_e'(leave_answer_i),
                     known: leave_answer_i == M_DATA, page: leave_page_i};
    data_go_q   <= '{valid: go_valid_i, store: go_store_i, default: '0};
    data_q      <= data_i;
    commit_q    <= commit;
    flush_q     <= '{valid: flush_i, steer: 1'b0, pc: '0, to_head: 1'b0};
    put_ready_q <= put_ready_i;
    lock_q      <= lock_i;
    before_q    <= before_i;
  end
  slop_ooo_sq #(.PLACES(PLACES)) u_sq (
      .clk_i, .rst_ni, .search_i(search_q), .found_o(found), .leave_i(leave_q),
      .data_go_i(data_go_q), .commit_i(commit_q), .flush_i(flush_q), .lock_i(lock_q), .before_i(before_q), .none_o, .data_i(data_q),
      .report_o(report), .put_o(put), .put_ready_i(put_ready_q), .next_o,
      .left_o);
  assign overlap_o   = found.overlap;
  assign covers_o    = found.covers;
  assign page_o      = found.page;
  assign data_o      = found.data;
  assign rep_valid_o = report.valid;
  assign rep_at_o    = report.at;
  assign rep_done_o  = report.done;
  assign rep_shut_o  = report.shut;
  assign rep_fail_o  = report.fail;
  assign put_valid_o = put.valid;
  assign put_addr_o  = put.addr;
  assign put_bytes_o = put.bytes;
  assign put_data_o  = put.data;
endmodule
`default_nettype wire
