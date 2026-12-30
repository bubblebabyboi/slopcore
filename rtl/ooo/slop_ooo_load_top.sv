// The way of a load through the blocks, joined as in slop_ooo_core: ALU queues,
// registers and ALUs, memory queue, store queue, data cache. In M2 the answer of the
// cache reaches all of them in the same cycle, so this says how long that is
// (make -C sim ooo-levels). Registers stand for the other blocks.
`default_nettype none
module slop_ooo_load_top
  import slop_ooo_pkg::*;
(
    input  wire                               clk_i,
    input  wire                               rst_ni,
    input  wire uop_t    [NUM_LANES-1:0]      uop_i,
    input  wire flush_t                       flush_i,
    input  wire progress_t                    progress_i,
    input  wire commit_t [NUM_LANES-1:0]      commit_i,
    input  wire pause_t                       pause_i,
    input  wire hold_t                        hold_i,
    input  wire                               unlock_i,
    input  wire lock_t   [NUM_LOCKS-1:0]      lock_i,
    input  wire before_t                      before_i,
    output logic                              none_o,
    input  wire book_t   [1:0]                book_i,
    input  wire  [1:0][63:0]                  book_data_i,
    input  wire                               book_bet_i,
    input  wire                               book_ok_i,
    input  wire page_t                        page_i,
    input  wire page_end_t                    page_end_i,
    input  wire                               head_req_i,
    input  wire                               head_early_i,
    input  wire         [63:0]                head_addr_i,
    input  wire          [1:0]                head_op_i,
    input  wire          [7:0]                head_bytes_i,
    input  wire         [63:0]                head_data_i,
    input  wire                               head_pre_i,
    input  wire         [11:3]                head_pre_addr_i,
    input  wire                               head_then_i,
    input  wire         [11:3]                head_then_addr_i,
    input  wire                               walk_req_i,
    input  wire                               walk_ok_i,
    input  wire                               walk_allow_i,
    input  wire                               walk_lock_i,
    input  wire                               walk_drop_i,
    input  wire         [63:0]                walk_addr_i,
    input  wire                               walk_we_i,
    input  wire                               bus_req_ready_i,
    input  wire                               bus_rsp_valid_i,
    input  wire         [63:0]                bus_rsp_rdata_i,
    input  wire                               bus_rsp_last_i,
    output wire                               bus_req_valid_o,
    output wire         [63:0]                bus_req_addr_o,
    output wire         [63:0]                bus_req_wdata_o,
    output wait_t   [NUM_LANES-1:0][2:0]      wait_o,
    output places_t                           places_o,
    output logic                              gone_o,
    output report_t [NUM_LANES+1:0]           report_o,
    output resolve_t                          resolve_o
);
  uop_t    [NUM_LANES-1:0]      uop_q;
  flush_t                       flush_q;
  progress_t                    progress_q;
  commit_t [NUM_LANES-1:0]      commit_q;
  pause_t                       pause_q;
  hold_t                        hold_q;
  logic                         unlock_q;
  lock_t   [NUM_LOCKS-1:0]      lock_q;
  before_t                      before_q;
  book_t   [1:0]                book_q;
  logic    [1:0][63:0]          book_data_q;
  logic                         book_bet_q, book_ok_q;
  page_t                        page_q;
  page_end_t                    page_end_q;
  store_t                       store_left;
  wait_t   [NUM_LANES-1:0][2:0] waits;
  places_t                      places;
  wake_t                        wake;
  alu_go_t [NUM_LANES-1:0]      alu_go;
  mem_go_t                      mem_go;
  data_go_t                     data_go, data_came;
  won_t                         won;
  came_t                        came;
  logic                         m2_ok;
  cache_ask_t                   ask;
  cache_page_t                  cache_page;
  cache_keys_t                  cache_keys;
  cache_tell_t                  tell;
  write_t                       load_write;
  search_t                      search;
  found_t                       found;
  leave_t                       leave;
  store_put_t                   put;
  logic                         put_ready, gone;
  logic    [11:3]               put_next;
  /* verilator lint_off UNUSEDSIGNAL */  // the third is for FP
  logic    [2:0][63:0]          opnd;
  /* verilator lint_on UNUSEDSIGNAL */
  always_ff @(posedge clk_i) begin
    uop_q       <= uop_i;
    flush_q     <= flush_i;
    progress_q  <= progress_i;
    commit_q    <= commit_i;
    pause_q     <= pause_i;
    hold_q      <= hold_i;
    unlock_q    <= unlock_i;
    lock_q      <= lock_i;
    before_q    <= before_i;
    book_q      <= book_i;
    book_data_q <= book_data_i;
    book_bet_q  <= book_bet_i;
    book_ok_q   <= book_ok_i;
    page_q      <= page_i;
    page_end_q  <= page_end_i;
    wait_o      <= waits;
    places_o    <= places;
    gone_o      <= gone;
  end
  /* verilator lint_off PINCONNECTEMPTY */
  slop_ooo_iq u_iq (
      .clk_i, .rst_ni, .uop_i(uop_q), .flush_i(flush_q), .pause_i(pause_q), .came_i(came.alu), .wake_i(wake),
      .wait_o(waits), .places_o(places), .won_o(won), .go_o(alu_go));
  slop_ooo_exec u_exec (
      .clk_i, .rst_ni, .flush_i(flush_q), .uop_i(uop_q), .alu_go_i(alu_go), .slow_go_i('0),
      .mem_go_i(mem_go), .data_go_i(data_go), .head_go_i('0), .wake_i(wake), .cache_tell_i(tell),
      .m2_ok_i(m2_ok), .load_write_i(load_write), .came_o(came), .slow_opnd_o(), .opnd_o(opnd), .write_o(), .report_o(report_o[1:0]),
      .resolve_o);
  slop_ooo_mem u_mem (
      .clk_i, .rst_ni, .flush_i(flush_q), .forget_i(1'b1), .mode_i('0), .progress_i(progress_q), .uop_i(uop_q),
      .wait_i({waits[1][1:0], waits[0][1:0]}), .places_i(places), .won_i(won), .pause_i(pause_q), .hold_i(hold_q),
      .unlock_i(unlock_q), .book_i(book_q), .book_bet_i(book_bet_q), .book_ok_i(book_ok_q), .no_bets_i(1'b0), .go_o(mem_go), .data_go_o(data_go), .came_i(came.mem), .data_came_i(came.data), .base_i(opnd[0]), .ask_o(ask), .search_o(search),
      .found_i(found), .book_data_i(book_data_q), .keys_o(cache_keys), .cache_page_o(cache_page), .cache_tell_i(tell),
      .leave_o(leave), .gone_o(gone), .m2_ok_o(m2_ok), .wake_o(wake), .write_o(load_write), .report_o(report_o[2]),
      .page_ask_o(), .page_ahead_o(), .page_end_i(page_end_q), .page_i(page_q),
      .store_left_i(store_left), .left_o());
  always_comb begin
    data_came = data_go;
    data_came.valid = data_go.valid && came.data;
  end
  slop_ooo_sq u_sq (
      .clk_i, .rst_ni, .search_i(search), .leave_i(leave), .data_go_i(data_came), .commit_i(commit_q),
      .flush_i(flush_q), .lock_i(lock_q), .before_i(before_q), .none_o, .data_i(opnd[1]), .put_ready_i(put_ready), .found_o(found),
      .report_o(report_o[3]), .put_o(put), .next_o(put_next), .left_o(store_left));
  slop_ooo_dcache #(.EARLY_PICK(1'b1)) u_dcache (
      .clk_i, .rst_ni, .cache_en_i(1'b1), .ask_i(ask), .keys_i(cache_keys), .page_i(cache_page), .tell_o(tell), .put_i(put),
      .next_i(put_next), .put_ready_o(put_ready), .head_req_i, .head_early_i, .head_addr_i, .head_op_i, .head_bytes_i,
      .head_data_i, .head_rsp_o(), .head_pre_i, .head_pre_addr_i, .head_then_i, .head_then_addr_i, .walk_req_i, .walk_ok_i, .walk_allow_i,
      .walk_lock_i, .walk_drop_i, .walk_guess_i(1'b0), .walk_later_o(), .walk_addr_i, .walk_we_i, .walk_data_i(head_data_i), .walk_grant_o(),
      .walk_allowed_o(), .walk_rdata_o(), .side_data_o(), .load_o(),
      .store_o(), .store_addr_o(), .store_bytes_o(), .store_data_o(), .miss_o(), .bus_req_valid_o,
      .bus_req_ready_i, .bus_req_addr_o, .bus_req_write_o(), .bus_req_len_o(), .bus_req_wdata_o,
      .bus_req_be_o(), .bus_req_last_o(), .bus_rsp_valid_i, .bus_rsp_rdata_i, .bus_rsp_last_i);
  /* verilator lint_on PINCONNECTEMPTY */
endmodule
`default_nettype wire
