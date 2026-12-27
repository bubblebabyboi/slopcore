// slop_ooo_decode alone, with registers in front of it, so that a timing tool
// sees one cycle from register to register, and with a port for each field
// that it uses (#188). As in slop_fetch, a short instruction is made 32 bits
// long before it comes here. For a test slop_rvc does that; it is not part of
// the circuit.
`default_nettype none
module slop_ooo_decode_top import slop_ooo_pkg::*; (
    input  wire                                clk_i,
    input  wire                                rst_ni,
    output wire                                room_o,
    input  wire             [NUM_LANES-1:0]    give_i,
    input  wire                                take_back_i,
    input  wire       [NUM_LANES-1:0][31:0]    bits_i,       // from memory; 16 of them count if it is a short one
    input  wire       [NUM_LANES-1:0][63:0]    pc_i,
    input  wire             [NUM_LANES-1:0]    pred_i,
    input  wire       [NUM_LANES-1:0][63:0]    ptgt_i,
    input  wire branch_t    [NUM_LANES-1:0]    branch_i,
    input  wire                                fault_i,
    input  wire                                fault_page_i,
    input  wire                      [63:0]    fault_addr_i,
    input  wire                                flush_valid_i,
    input  wire                                flush_steer_i,
    input  wire                                resolve_valid_i,
    input  wire                                resolve_redirect_i,
    input  wire                      [63:0]    steer_pc_i,
    input  wire                       [1:0]    fs_i,
    input  wire                       [1:0]    vs_i,
    input  wire slower_t                       slower_i,
    input  wire             [NUM_LANES-1:0]    take_i,
    input  wire                                alone_i,
    output wire dec_t       [NUM_LANES-1:0]    dec_o,
    output wire slop_pkg::ctrl_t [NUM_LANES-1:0] ctrl_o,
    output wire                                empty_o
);
  slop_pkg::fetched_t [NUM_LANES-1:0] instr, instr_q;
  branch_t            [NUM_LANES-1:0] branch_q;
  logic               [NUM_LANES-1:0] give_q, take_q;
  logic                               fault_q, fault_page_q, alone_q, take_back_q;
  logic                        [63:0] fault_addr_q;
  logic                         [1:0] fs_q, vs_q;
  slower_t                            slower_q;
  flush_t                             flush_q;
  resolve_t                           resolve_q;
  for (genvar l = 0; l < NUM_LANES; l++) begin : g_lane
    logic [31:0] insn;
    logic        short;
    assign short = bits_i[l][1:0] != 2'b11;
`ifdef SYNTHESIS
    assign insn = bits_i[l];
`else
    logic [31:0] expanded;
    logic        illegal;
    slop_rvc u_rvc (.in_i(bits_i[l][15:0]), .out_o(expanded), .illegal_o(illegal));
    assign insn = !short ? bits_i[l] : illegal ? 32'd0 : expanded;
`endif
    assign instr[l] = '{pc: pc_i[l], instr: insn, rvc: short, parcel: bits_i[l][15:0], pred: pred_i[l],
                        ptgt: ptgt_i[l]};
  end
  always_ff @(posedge clk_i) begin
    give_q       <= give_i;
    take_back_q  <= take_back_i;
    instr_q      <= instr;
    branch_q     <= branch_i;
    fault_q      <= fault_i;
    fault_page_q <= fault_page_i;
    fault_addr_q <= fault_addr_i;
    flush_q      <= '{valid: flush_valid_i, steer: flush_steer_i, pc: steer_pc_i, to_head: 1'b0};
    resolve_q    <= '{valid: resolve_valid_i, redirect: resolve_redirect_i, pc: steer_pc_i,
                      branch: '0, taken: 1'b0};
    fs_q         <= fs_i;
    vs_q         <= vs_i;
    slower_q     <= slower_i;
    take_q       <= take_i;
    alone_q      <= alone_i;
  end
  slop_ooo_decode u_decode (
      .clk_i, .rst_ni, .room_o, .give_i(give_q), .take_back_i(take_back_q), .instr_i(instr_q), .branch_i(branch_q),
      .fault_i(fault_q), .fault_page_i(fault_page_q), .fault_addr_i(fault_addr_q),
      .flush_i(flush_q), .resolve_i(resolve_q), .fs_i(fs_q), .vs_i(vs_q), .slower_i(slower_q),
      .dec_o, .ctrl_o, .take_i(take_q), .alone_i(alone_q), .empty_o);
endmodule
`default_nettype wire
