// Memory queue, load pipe and store queue of the out-of-order core
// (#191), connected as in the core, for tb/cpp/ooo_pair_tb.cpp.
`default_nettype none
module slop_ooo_pair
  import slop_ooo_pkg::*;
#(
    parameter int unsigned EARLY = 32'(LINES_EARLY)
) (
    input  wire                               clk_i,
    input  wire                               rst_ni,
    input  wire flush_t                       flush_i,
    input  wire                               forget_i,
    input  wire  [3:0]                        mode_i,
    // As in slop_ooo_mem
    input  wire progress_t                    progress_i,
    input  wire uop_t    [NUM_LANES-1:0]      uop_i,
    input  wire wait_t   [NUM_LANES-1:0][1:0] wait_i,
    input  wire places_t                      places_i,
    input  wire won_t                         won_i,
    input  wire pause_t                       pause_i,
    input  wire hold_t                        hold_i,
    input  wire                               unlock_i,
    input  wire book_t   [1:0]                book_i,
    input  wire                               book_bet_i,
    input  wire                               book_ok_i,
    input  wire                               no_bets_i,
    output mem_go_t                           go_o,
    output data_go_t                          data_go_o,
    input  wire                               came_i,
    input  wire                               data_came_i,
    input  wire  [63:0]                       base_i,
    output cache_ask_t                        ask_o,
    output search_t                           search_o,
    input  wire  [1:0][63:0]                  book_data_i,
    output cache_page_t                       cache_page_o,
    input  wire cache_tell_t                  cache_tell_i,
    output leave_t                            leave_o,
    output logic                              gone_o,
    output logic                              m2_ok_o,
    output wake_t                             wake_o,
    output write_t                            write_o,
    output report_t                           report_o,
    output page_ask_t                         page_ask_o,
    output page_ahead_t                       page_ahead_o,
    input  wire page_end_t                    page_end_i,
    input  wire page_t                        page_i,
    output mem_left_t                         left_o,
    // As in slop_ooo_sq
    input  wire commit_t [NUM_LANES-1:0]      commit_i,
    input  wire lock_t   [NUM_LOCKS-1:0]      lock_i,
    input  wire before_t                      before_i,
    output logic                              none_o,
    input  wire  [63:0]                       data_i,
    input  wire                               put_ready_i,
    output found_t                            found_o,
    output report_t                           store_report_o,
    output store_put_t                        put_o,
    output wire                        [11:3] next_o,
    output store_t                            store_left_o
);
  data_go_t data_came;                            // if it has started
  always_comb begin
    data_came = data_go_o;
    data_came.valid = data_go_o.valid && data_came_i;
  end
  cache_keys_t unused_keys;
  slop_ooo_mem #(.EARLY(EARLY)) u_mem (.keys_o(unused_keys), .found_i(found_o), .store_left_i(store_left_o), .*);
  slop_ooo_sq u_sq (.search_i(search_o), .leave_i(leave_o), .data_go_i(data_came),
                    .report_o(store_report_o), .left_o(store_left_o), .*);
endmodule
`default_nettype wire
