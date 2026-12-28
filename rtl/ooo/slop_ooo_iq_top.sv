// slop_ooo_iq alone, with registers in front of it and behind what the other
// queues use in the same cycle, so that a timing tool sees one cycle from
// register to register (#187). The fields that the queue only hands through
// are one port, *_data.
`default_nettype none
module slop_ooo_iq_top
  import slop_ooo_pkg::*;
#(
    parameter int DATA_W = OP_W + 1 + 64 + 12 + 64 + 1 + BRANCH_W
) (
    input  wire                                     clk_i,
    input  wire                                     rst_ni,
    input  wire  [NUM_LANES-1:0]                    in_valid_i,
    input  wire unit_e [NUM_LANES-1:0]              in_unit_i,
    input  wire  [NUM_LANES-1:0]                    in_alu_i, 
    input  wire  [NUM_LANES-1:0]                    in_jalr_i,
    input  wire bank_t [NUM_LANES-1:0]              in_lane_i,
    input  wire rob_t [NUM_LANES-1:0]               in_rob_i,
    input  wire source_t [NUM_LANES-1:0][2:0]       in_src_i,
    input  wire  [NUM_LANES-1:0]                    in_writes_i,
    input  wire reg_t [NUM_LANES-1:0]               in_dst_i,
    input  wire  [NUM_LANES-1:0][DATA_W-1:0]        in_data_i,
    input  wire wake_t                              wake_i,
    input  wire                                     flush_i,
    input  wire                                     pause_i,
    input  wire  [NUM_LANES-1:0]                    came_i,
    output wait_t [NUM_LANES-1:0][2:0]              wait_o,
    output places_t                                 places_o,
    output won_t                                    won_o,
    output logic [NUM_LANES-1:0]                    go_valid_o,
    output logic [NUM_LANES-1:0]                    go_branch_o,
    output logic [NUM_LANES-1:0]                    go_jalr_o,
    output logic [NUM_LANES-1:0]                    go_both_o,
    output rob_t [NUM_LANES-1:0]                    go_rob_o,
    output reg_t [NUM_LANES-1:0][1:0]               go_src_o,
    output logic [NUM_LANES-1:0][1:0]               go_bet_o,
    output tag_t [NUM_LANES-1:0]                    go_dst_o,
    output logic [NUM_LANES-1:0][DATA_W-1:0]        go_data_o
);
  uop_t    [NUM_LANES-1:0]      uop, uop_q;
  wake_t                        wake_q;
  flush_t                       flush_q;
  pause_t                       pause_q;
  logic    [NUM_LANES-1:0]      came_q;
  wait_t   [NUM_LANES-1:0][2:0] waits;
  places_t                      places;
  won_t                         won;
  alu_go_t [NUM_LANES-1:0]      go;
  always_comb
    for (int l = 0; l < NUM_LANES; l++) begin
      uop[l] = '0;
      uop[l].d.valid = in_valid_i[l];
      uop[l].d.unit = in_unit_i[l];
      uop[l].d.alu = in_alu_i[l];
      uop[l].d.insn[2] = in_jalr_i[l];
      uop[l].d.writes = in_writes_i[l];
      {uop[l].d.op, uop[l].d.use_konst, uop[l].d.konst, uop[l].d.offset, uop[l].d.target,
       uop[l].d.taken, uop[l].d.branch} = in_data_i[l];
      uop[l].lane = in_lane_i[l];
      uop[l].rob = in_rob_i[l];
      uop[l].src = in_src_i[l];
      uop[l].dst = in_dst_i[l];
      go_valid_o[l] = go[l].valid;
      go_branch_o[l] = go[l].is_branch;
      go_jalr_o[l] = go[l].is_jalr;
      go_both_o[l] = go[l].both;
      go_rob_o[l] = go[l].rob;
      go_src_o[l] = go[l].src;
      go_bet_o[l] = go[l].bet;
      go_dst_o[l] = go[l].dst;
      go_data_o[l] = {go[l].op, go[l].use_konst, go[l].konst, go[l].offset, go[l].target,
                      go[l].taken, go[l].branch};
    end
  always_ff @(posedge clk_i) begin
    uop_q    <= uop;
    wake_q   <= wake_i;
    flush_q  <= '{valid: flush_i, default: '0};
    pause_q  <= '{alu: pause_i, default: '0};
    came_q   <= came_i;
    wait_o   <= waits;
    places_o <= places;
    won_o    <= won;
  end
  slop_ooo_iq u_iq (
      .clk_i, .rst_ni, .uop_i(uop_q), .flush_i(flush_q), .pause_i(pause_q), .came_i(came_q),
      .wake_i(wake_q), .wait_o(waits), .places_o(places), .won_o(won), .go_o(go));
endmodule
`default_nettype wire
