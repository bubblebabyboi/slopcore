// slop_ooo_mem alone, with registers in front of it and behind what other
// blocks use in the same cycle, so that a timing tool sees one cycle from
// register to register (#187).
`default_nettype none
module slop_ooo_mem_top
  import slop_ooo_pkg::*;
#(
    parameter int unsigned EARLY = 32'(LINES_EARLY)
) (
    input  wire                               clk_i,
    input  wire                               rst_ni,
    input  wire flush_t                       flush_i,
    input  wire                               forget_i,
    input  wire  [3:0]                        mode_i,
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
    output wire search_t                      search_o,
    input  wire found_t                       found_i,
    input  wire  [1:0][63:0]                  book_data_i,
    output cache_page_t                       cache_page_o,
    input  wire cache_tell_t                  cache_tell_i,
    output leave_t                            leave_o,
    output logic                              gone_o,
    output logic                              m2_ok_o,
    output wire wake_t                        wake_o,
    output wire write_t                       write_o,
    output wire report_t                      report_o,
    output page_ask_t                         page_ask_o,
    output page_ahead_t                       page_ahead_o,
    input  wire page_end_t                    page_end_i,
    input  wire store_t                       store_left_i,
    input  wire page_t                        page_i,
    output wire mem_left_t                    left_o
);
  flush_t                       flush_q;
  progress_t                    progress_q;
  uop_t    [NUM_LANES-1:0]      uop_q;
  wait_t   [NUM_LANES-1:0][1:0] wait_q;
  places_t                      places_q;
  won_t                         won_q;
  pause_t                       pause_q;
  hold_t                        hold_q;
  logic                         unlock_q;
  book_t   [1:0]                book_q;
  logic    [63:0]               base_q;
  found_t                       found_q;
  logic    [1:0][63:0]          book_data_q;
  cache_tell_t                  cache_tell_q;
  page_t                        page_q;
  page_ask_t                    page_ask;
  page_ahead_t                  page_ahead;
  page_end_t                    page_end_q;
  store_t                       store_left_q;
  mem_go_t                      go;
  data_go_t                     data_go;
  cache_ask_t                   ask;
  cache_page_t                  cache_page;
  leave_t                       leave;
  logic                         gone;
  logic                         m2_ok;
  logic                         no_bets_q, book_bet_q, book_ok_q, came_q, data_came_q, forget_q;
  logic                   [3:0] mode_q;
  always_ff @(posedge clk_i) begin
    flush_q      <= flush_i;
    forget_q     <= forget_i;
    mode_q       <= mode_i;
    progress_q   <= progress_i;
    uop_q        <= uop_i;
    wait_q       <= wait_i;
    places_q     <= places_i;
    won_q        <= won_i;
    pause_q      <= pause_i;
    hold_q       <= hold_i;
    unlock_q     <= unlock_i;
    book_q       <= book_i;
    base_q       <= base_i;
    found_q      <= found_i;
    book_data_q  <= book_data_i;
    cache_tell_q <= cache_tell_i;
    page_q       <= page_i;
    page_ask_o   <= page_ask;
    page_ahead_o <= page_ahead;
    page_end_q   <= page_end_i;
    store_left_q <= store_left_i;
    go_o         <= go;
    data_go_o    <= data_go;
    ask_o        <= ask;
    cache_page_o <= cache_page;
    leave_o      <= leave;
    gone_o       <= gone;
    m2_ok_o      <= m2_ok;
    no_bets_q    <= no_bets_i;
    book_bet_q   <= book_bet_i;
    book_ok_q    <= book_ok_i;
    came_q       <= came_i;
    data_came_q  <= data_came_i;
  end
  cache_keys_t unused_keys;
  slop_ooo_mem #(.EARLY(EARLY)) u_mem (
      .clk_i, .rst_ni, .flush_i(flush_q), .forget_i(forget_q), .mode_i(mode_q), .progress_i(progress_q), .uop_i(uop_q), .wait_i(wait_q),
      .places_i(places_q), .won_i(won_q), .pause_i(pause_q), .hold_i(hold_q), .unlock_i(unlock_q), .book_i(book_q),
      .book_bet_i(book_bet_q), .book_ok_i(book_ok_q), .no_bets_i(no_bets_q), .go_o(go), .data_go_o(data_go), .came_i(came_q), .data_came_i(data_came_q),
      .base_i(base_q), .ask_o(ask), .search_o, .found_i(found_q), .book_data_i(book_data_q),
      .keys_o(unused_keys), .cache_page_o(cache_page), .cache_tell_i(cache_tell_q), .leave_o(leave), .gone_o(gone),
      .m2_ok_o(m2_ok), .wake_o, .write_o, .report_o, .page_ask_o(page_ask),
      .page_ahead_o(page_ahead), .page_end_i(page_end_q), .page_i(page_q), .store_left_i(store_left_q), .left_o);
endmodule
`default_nettype wire
