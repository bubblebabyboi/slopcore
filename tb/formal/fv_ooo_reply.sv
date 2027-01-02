// Check both consumers of quick_slot against the original tries-qualified
// expression. Tags, requests, alignment and the read-ahead state are free.
`default_nettype none
module fv_ooo_reply import slop_cache_pkg::*; #(
    parameter int unsigned SETS = 256, WAYS = 8, PART = 8
) (
    input wire clk_i, rst_ni, head_req_i, walk_lock_i,
    input wire [63:0] head_addr_i,
    input wire [1:0] head_op_i,
    output wire ok
);
  slop_ooo_dcache #(.SETS(SETS), .WAYS(WAYS), .PART(PART), .EARLY_PICK(1'b1)) dut (
      .clk_i, .rst_ni, .head_req_i, .walk_lock_i, .head_addr_i, .head_op_i);

  localparam int AT_W = $clog2(SETS) + $clog2(WAYS);
  wire load = head_op_i == DOP_LOAD;
  wire store = head_op_i == DOP_STORE;
  wire tries = dut.ready_q && !dut.tried_q && (!load || dut.read_q || dut.guess2_q);
  wire slot = (dut.side_q == 3'd0) && !walk_lock_i && tries && !dut.tags_move &&
              (head_addr_i[3+:AT_W] == dut.ahead_at_q);
  wire [WAYS-1:0] ways = {WAYS{slot && store}} | (dut.w_way_q & {WAYS{slot && load && dut.guess2_q}});
  wire ready = |(ways & dut.head_match);
  wire quick = head_req_i && (ready || (slot && load && dut.read_q && !dut.stale && (|dut.head_match)));
  wire later = ((dut.side_q == 3'd2) || (dut.side_q == 3'd5)) && !dut.walker_q;

  assign ok = (dut.tries == tries) && (dut.quick == quick) && (dut.reply_ways == ways) &&
              (dut.now_ready == ready) && (dut.head_rsp_o == (later || (head_req_i && ready)));
endmodule
`default_nettype wire
