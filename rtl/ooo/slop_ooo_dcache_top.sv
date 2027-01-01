// slop_ooo_dcache alone, with registers in front of it and behind what other
// blocks use in the same cycle, so that a timing tool sees one cycle from
// register to register (#187).
`default_nettype none
module slop_ooo_dcache_top
  import slop_ooo_pkg::*;
#(
    parameter int unsigned SETS = 64,
    parameter int unsigned WAYS = 8,
    parameter int unsigned PART = 8
) (
    input  wire                clk_i,
    input  wire                rst_ni,
    input  wire                cache_en_i,
    input  wire cache_ask_t    ask_i,
    input  wire cache_page_t   page_i,
    output cache_tell_t        tell_o,
    input  wire store_put_t    put_i,
    input  wire [(SETS*WAYS > 512 ? 13 : 11):3] next_i,
    output logic               put_ready_o,
    input  wire                head_req_i,
    input  wire                head_early_i,
    input  wire         [63:0] head_addr_i,
    input  wire          [1:0] head_op_i,
    input  wire          [7:0] head_bytes_i,
    input  wire         [63:0] head_data_i,
    output logic               head_rsp_o,
    input  wire                head_pre_i,
    input  wire         [11:3] head_pre_addr_i,
    input  wire                head_then_i,
    input  wire         [11:3] head_then_addr_i,
    input  wire                walk_req_i,
    input  wire                walk_ok_i,
    input  wire                walk_allow_i,
    input  wire                walk_lock_i,
    input  wire                walk_drop_i,
    input  wire                walk_guess_i,
    input  wire         [63:0] walk_addr_i,
    input  wire                walk_we_i,
    input  wire         [63:0] walk_data_i,
    output logic               walk_grant_o,
    output logic               walk_allowed_o,
    output logic               walk_later_o,
    output logic        [63:0] walk_rdata_o,
    output logic        [63:0] side_data_o,
    output logic               load_o,
    output logic               store_o,
    output wire         [63:0] store_addr_o,
    output wire          [7:0] store_bytes_o,
    output wire         [63:0] store_data_o,
    output wire                miss_o,
    output logic               bus_req_valid_o,
    input  wire                bus_req_ready_i,
    output logic        [63:0] bus_req_addr_o,
    output logic               bus_req_write_o,
    output logic         [7:0] bus_req_len_o,
    output logic        [63:0] bus_req_wdata_o,
    output logic         [7:0] bus_req_be_o,
    output logic               bus_req_last_o,
    input  wire                bus_rsp_valid_i,
    input  wire         [63:0] bus_rsp_rdata_i,
    input  wire                bus_rsp_last_i
);
  cache_ask_t  ask_q;
  cache_page_t page_q;
  store_put_t  put_q;
  cache_tell_t tell;
  logic [(SETS*WAYS > 512 ? 13 : 11):3] next_q;
  logic        head_pre_q, head_then_q;
  logic [11:3] head_pre_addr_q, head_then_addr_q;
  logic        head_early_q;
  logic        head_req_q, walk_req_q, walk_ok_q, walk_allow_q, walk_lock_q, walk_drop_q, walk_guess_q, walk_we_q;
  logic [63:0] head_addr_q, head_data_q, walk_addr_q, walk_data_q, bus_rdata_q;
  logic  [1:0] head_op_q;
  logic  [7:0] head_bytes_q;
  logic        bus_ready_q, bus_rsp_q, bus_last_q;
  logic        put_ready, head_rsp, walk_grant, walk_allowed, walk_later, loads, stores;
  logic        bus_valid, bus_write, bus_last;
  logic [63:0] walk_rdata, side_data, bus_addr, bus_wdata;
  logic  [7:0] bus_len, bus_be;
  always_ff @(posedge clk_i) begin
    ask_q        <= ask_i;
    page_q       <= page_i;
    put_q        <= put_i;
    next_q       <= next_i;
    head_pre_q      <= head_pre_i;
    head_pre_addr_q <= head_pre_addr_i;
    head_then_q      <= head_then_i;
    head_then_addr_q <= head_then_addr_i;
    head_req_q   <= head_req_i;
    head_early_q <= head_early_i;
    head_addr_q  <= head_addr_i;
    head_op_q    <= head_op_i;
    head_bytes_q <= head_bytes_i;
    head_data_q  <= head_data_i;
    walk_req_q   <= walk_req_i;
    walk_ok_q    <= walk_ok_i;
    walk_allow_q <= walk_allow_i;
    walk_lock_q  <= walk_lock_i;
    walk_drop_q  <= walk_drop_i;
    walk_guess_q <= walk_guess_i;
    walk_addr_q  <= walk_addr_i;
    walk_we_q    <= walk_we_i;
    walk_data_q  <= walk_data_i;
    bus_ready_q  <= bus_req_ready_i;
    bus_rsp_q    <= bus_rsp_valid_i;
    bus_rdata_q  <= bus_rsp_rdata_i;
    bus_last_q   <= bus_rsp_last_i;
    tell_o       <= tell;
    put_ready_o  <= put_ready;
    head_rsp_o   <= head_rsp;
    walk_grant_o <= walk_grant;
    walk_allowed_o <= walk_allowed;
    walk_later_o <= walk_later;
    walk_rdata_o <= walk_rdata;
    side_data_o  <= side_data;
    load_o       <= loads;
    store_o      <= stores;
    bus_req_valid_o <= bus_valid;
    bus_req_addr_o  <= bus_addr;
    bus_req_write_o <= bus_write;
    bus_req_len_o   <= bus_len;
    bus_req_wdata_o <= bus_wdata;
    bus_req_be_o    <= bus_be;
    bus_req_last_o  <= bus_last;
  end
  slop_ooo_dcache #(.SETS(SETS), .WAYS(WAYS), .PART(PART)) u_dcache (
      .clk_i, .rst_ni, .cache_en_i, .ask_i(ask_q), .keys_i('0), .page_i(page_q), .tell_o(tell), .put_i(put_q),
      .next_i(next_q), .put_ready_o(put_ready), .head_req_i(head_req_q), .head_early_i(head_early_q), .head_addr_i(head_addr_q),
      .head_op_i(head_op_q), .head_bytes_i(head_bytes_q), .head_data_i(head_data_q),
      .head_rsp_o(head_rsp), .head_pre_i(head_pre_q), .head_pre_addr_i(head_pre_addr_q),
      .head_then_i(head_then_q), .head_then_addr_i(head_then_addr_q), .walk_req_i(walk_req_q), .walk_ok_i(walk_ok_q),
      .walk_allow_i(walk_allow_q), .walk_lock_i(walk_lock_q), .walk_drop_i(walk_drop_q), .walk_guess_i(walk_guess_q),
      .walk_addr_i(walk_addr_q), .walk_we_i(walk_we_q), .walk_data_i(walk_data_q),
      .walk_grant_o(walk_grant), .walk_allowed_o(walk_allowed), .walk_later_o(walk_later), .walk_rdata_o(walk_rdata),
      .side_data_o(side_data), .load_o(loads), .store_o(stores),
      .store_addr_o, .store_bytes_o, .store_data_o, .miss_o, .bus_req_valid_o(bus_valid),
      .bus_req_ready_i(bus_ready_q), .bus_req_addr_o(bus_addr), .bus_req_write_o(bus_write),
      .bus_req_len_o(bus_len), .bus_req_wdata_o(bus_wdata), .bus_req_be_o(bus_be),
      .bus_req_last_o(bus_last), .bus_rsp_valid_i(bus_rsp_q), .bus_rsp_rdata_i(bus_rdata_q),
      .bus_rsp_last_i(bus_last_q));
endmodule
`default_nettype wire
