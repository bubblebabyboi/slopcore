// slop_ooo_dcache for its testbench: a port for each field, and a second
// cacheable window ending at 2^56 for full tags, or 2^37 for compact tags.
`default_nettype none
module slop_ooo_dcache_harness
  import slop_ooo_pkg::*;
#(
    parameter int unsigned SETS = 64,
    parameter int unsigned WAYS = 8,
    parameter int unsigned PART = 8,
    parameter int unsigned C1_PA_BITS = 56
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         cache_en_i,
    input  wire         ask_valid_i,
    input  wire  [13:0] ask_offset_i,
    input  wire   [2:0] ask_funct3_i,
    input  wire         ask_ones_i,
    input  wire         page_ok_i,
    input  wire         page_fetch_i,
    input  wire  [43:0] page_i,
    input  wire         page_other_i,
    input  wire  [63:0] page_data_i,
    output wire         hit_o,
    output wire  [63:0] data_o,
    output wire         again_o,
    output wire         comes_o,
    output wire         again_own_o,
    output wire         idle_o,
    input  wire         put_valid_i,
    input  wire  [55:3] put_addr_i,
    input  wire   [7:0] put_bytes_i,
    input  wire  [63:0] put_data_i,
    input  wire [(SETS*WAYS > 512 ? 13 : 11):3] next_i,
    output wire         put_ready_o,
    output wire         joins_o,           // it is for a line that is not there yet
    output wire         whole_o,           // this line was written completely: it goes in with the next cycle
    input  wire         head_req_i,
    input  wire         head_early_i,
    input  wire  [63:0] head_addr_i,
    input  wire   [1:0] head_op_i,
    input  wire   [7:0] head_bytes_i,
    input  wire  [63:0] head_data_i,
    output wire         head_rsp_o,
    output wire         head_works_o,      // the cache works on it: the request has to stay
    input  wire         head_pre_i,
    input  wire  [11:3] head_pre_addr_i,
    input  wire         head_then_i,
    input  wire  [11:3] head_then_addr_i,
    input  wire         walk_req_i,
    input  wire         walk_ok_i,
    input  wire         walk_allow_i,
    input  wire         walk_lock_i,
    input  wire         walk_drop_i,
    input  wire         walk_guess_i,
    input  wire  [63:0] walk_addr_i,
    input  wire         walk_we_i,
    input  wire  [63:0] walk_data_i,
    output wire         walk_grant_o,
    output wire         walk_allowed_o,
    output wire         walk_later_o,
    output wire  [63:0] walk_rdata_o,
    output wire  [63:0] side_data_o,
    output wire         load_o,
    output wire         store_o,
    output wire  [63:0] store_addr_o,
    output wire   [7:0] store_bytes_o,
    output wire  [63:0] store_data_o,
    output wire         miss_o,
    output wire         bus_req_valid_o,
    input  wire         bus_req_ready_i,
    output wire  [63:0] bus_req_addr_o,
    output wire         bus_req_write_o,
    output wire   [7:0] bus_req_len_o,
    output wire  [63:0] bus_req_wdata_o,
    output wire   [7:0] bus_req_be_o,
    output wire         bus_req_last_o,
    input  wire         bus_rsp_valid_i,
    input  wire  [63:0] bus_rsp_rdata_i,
    input  wire         bus_rsp_last_i
);
  cache_ask_t  ask;
  cache_page_t page;
  store_put_t  put;
  cache_tell_t tell;
  assign ask = {ask_offset_i[13:12], ask_valid_i, ask_offset_i[11:0], ask_funct3_i, ask_ones_i};
  assign page = {page_ok_i, page_fetch_i, page_i, page_other_i, page_data_i};
  assign put = {put_valid_i, put_addr_i, put_bytes_i, put_data_i};
  assign {hit_o, data_o, again_o} = {tell.hit, tell.data, tell.again};
  assign {comes_o, again_own_o, idle_o} = {tell.comes, tell.again_own, tell.idle};
  assign head_works_o = (|u_dcache.side_q) && !u_dcache.walker_q;
  assign joins_o = u_dcache.joins;
  assign whole_o = u_dcache.enters;
  localparam logic [63:0] UPPER = 64'd1 << (C1_PA_BITS - 1);
  slop_ooo_dcache #(
      .SETS(SETS), .WAYS(WAYS), .PART(PART),
      .C1_BASE(UPPER), .C1_SIZE(UPPER)
  ) u_dcache (
      .ask_i(ask), .keys_i('0), .page_i(page), .tell_o(tell), .put_i(put), .*);
  if (SETS == 256 && WAYS == 8) begin : g_check_width
    initial begin
      if ($bits(u_dcache.g_tag[0].load_m[0]) != (C1_PA_BITS == 37 ? 24 : 43))
        $error("unexpected resident tag and valid width");
    end
  end
endmodule
`default_nettype wire
