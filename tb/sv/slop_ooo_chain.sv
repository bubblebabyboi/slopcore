// The ALU queues, registers and ALUs of the out-of-order core (#190),
// connected as in the core, for tb/cpp/ooo_chain_tb.cpp. All instructions are
// additions.
`default_nettype none
module slop_ooo_chain
  import slop_ooo_pkg::*;
(
    input  wire                              clk_i,
    input  wire                              rst_ni,
    // What rename says, the older instruction first
    input  wire  [NUM_LANES-1:0]             valid_i,
    input  wire bank_t [NUM_LANES-1:0]       queue_i,
    input  wire rob_t [NUM_LANES-1:0]        rob_i,
    input  wire tag_t [NUM_LANES-1:0]        dst_i,
    input  wire source_t [NUM_LANES-1:0][1:0] src_i,
    input  wire  [NUM_LANES-1:0][63:0]       konst_i,      // if there is no second operand
    output places_t                          places_o,
    output logic [NUM_LANES-1:0]             valid_o,
    output tag_t [NUM_LANES-1:0]             tag_o,
    output logic [NUM_LANES-1:0][63:0]       data_o
);
  uop_t    [NUM_LANES-1:0] uop;
  alu_go_t [NUM_LANES-1:0] go;
  write_t  [NUM_LANES-1:0] write;
  /* verilator lint_off UNUSEDSIGNAL */
  came_t                   came;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb
    for (int l = 0; l < NUM_LANES; l++) begin
      uop[l]             = '0;
      uop[l].d.valid     = valid_i[l];
      uop[l].d.unit      = U_ALU;
      uop[l].d.alu       = 1'b1;
      uop[l].d.op        = OP_W'(OP_ADD);
      uop[l].d.writes    = 1'b1;
      uop[l].d.use_konst = !src_i[l][1].used;
      uop[l].d.konst     = konst_i[l];
      uop[l].lane        = queue_i[l];
      uop[l].rob         = rob_i[l];
      uop[l].src[1:0]    = src_i[l];
      uop[l].dst         = '{fp: 1'b0, bank: queue_i[l], tag: dst_i[l]};
      valid_o[l]         = write[l].valid;
      tag_o[l]           = write[l].tag;
      data_o[l]          = write[l].data;
    end
  /* verilator lint_off PINCONNECTEMPTY */
  slop_ooo_iq u_iq (
      .clk_i, .rst_ni, .uop_i(uop), .flush_i('0), .pause_i('0), .came_i(came.alu), .wake_i('0),
      .wait_o(), .places_o, .won_o(), .go_o(go));
  slop_ooo_exec u_exec (
      .clk_i, .rst_ni, .flush_i('0), .uop_i(uop), .alu_go_i(go), .slow_go_i('0), .mem_go_i('0),
      .data_go_i('0), .head_go_i('0), .wake_i('0), .cache_tell_i('0), .m2_ok_i(1'b0),
      .load_write_i('0), .came_o(came), .slow_opnd_o(), .opnd_o(), .write_o(write), .report_o(), .resolve_o());
  /* verilator lint_on PINCONNECTEMPTY */
endmodule
`default_nettype wire
