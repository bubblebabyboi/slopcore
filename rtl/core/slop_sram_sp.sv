// Single-port synchronous RAM for the L1 caches. A read with en_i
// returns data after 1 + SRAM_OREG cycles and holds it until the
// next read completes. Reads may issue every cycle.
//
// A write updates the selected lanes. In READ_FIRST mode the old
// word is also read on that edge, letting the data cache save a
// dirty victim as the refill overwrites it. Otherwise writes hold
// the read output (block RAM NO_CHANGE mode).
`default_nettype none
module slop_sram_sp import slop_cache_pkg::SRAM_OREG; #(
    parameter int unsigned WIDTH = 64,
    parameter int unsigned DEPTH = 64,
    parameter int unsigned LANES = 8,   // write-mask lanes (WIDTH % LANES == 0)
    parameter bit          READ_FIRST = 1'b0,
    localparam int unsigned AW = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  wire              clk_i,
    input  wire              en_i,
    input  wire [LANES-1:0]  we_i,
    input  wire [AW-1:0]     addr_i,
    input  wire [WIDTH-1:0]  wdata_i,
    output logic [WIDTH-1:0] rdata_o
);
  localparam int unsigned LW = WIDTH / LANES;

  logic [WIDTH-1:0] mem_q [DEPTH];
  logic [WIDTH-1:0] rd_q;
  always_ff @(posedge clk_i) begin
    if (en_i) begin
      if (|we_i) begin
        for (int l = 0; l < int'(LANES); l++) begin
          if (we_i[l]) mem_q[addr_i][l*LW +: LW] <= wdata_i[l*LW +: LW];
        end
      end
      if (READ_FIRST || !(|we_i)) rd_q <= mem_q[addr_i];
    end
  end
  if (SRAM_OREG) begin : g_oreg
    logic rv_q;
    always_ff @(posedge clk_i) begin
      rv_q <= en_i && (READ_FIRST || !(|we_i));
      if (rv_q) rdata_o <= rd_q;
    end
  end else begin : g_noreg
    assign rdata_o = rd_q;
  end
endmodule
`default_nettype wire
