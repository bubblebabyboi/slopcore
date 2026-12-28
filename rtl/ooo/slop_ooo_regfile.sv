// One bank of the physical registers of the out-of-order core
// (#189). LUT RAM has one write port, so every writer has a bank of its own,
// with one copy for each read port. Which bank holds a value travels with the
// number of the register (reg_t), so nobody has to look up who wrote it last
// (register write specialization: Seznec, 2002).
// Written at the clock edge, read from the next cycle on.
`default_nettype none
module slop_ooo_regfile import slop_ooo_pkg::*; #(
    parameter int READS = 6
) (
    input  wire                     clk_i,
    input  wire                     we_i,
    input  var tag_t                waddr_i,
    input  wire  [63:0]             wdata_i,
    input  var tag_t [READS-1:0]    raddr_i,
    output logic [READS-1:0][63:0]  rdata_o
);
  for (genvar r = 0; r < READS; r++) begin : g_read
    (* ram_style = "distributed" *) logic [63:0] ram_q [0:NUM_REGS-1];
    always_ff @(posedge clk_i) if (we_i) ram_q[waddr_i] <= wdata_i;
    assign rdata_o[r] = ram_q[raddr_i[r]];
  end
endmodule
`default_nettype wire
