// Follow one arbitrary write to a physical register (#193). start_i can pick
// any enabled write, including the first. Keep following that address through
// writes to other addresses and through replacements of its own value.
// The RAM has no reset. Reads before the first write are unspecified.
`default_nettype none
module fv_ooo_regfile import slop_ooo_pkg::*; #(
    parameter int READS = 6
) (
    input wire                  clk_i,
    input wire                  start_i,
    input wire                  we_i,
    input var tag_t             waddr_i,
    input wire [63:0]           wdata_i,
    input var tag_t [READS-1:0] raddr_i
);
  logic [READS-1:0][63:0] data;
  slop_ooo_regfile #(.READS(READS)) dut (
      .clk_i, .we_i, .waddr_i, .wdata_i, .raddr_i, .rdata_o(data));

  logic valid_q = 1'b0;
  tag_t addr_q;
  logic [63:0] value_q;
  always_ff @(posedge clk_i) begin
    if (!valid_q && start_i && we_i) begin
      valid_q <= 1'b1;
      addr_q <= waddr_i;
      value_q <= wdata_i;
    end else if (valid_q && we_i && waddr_i == addr_q) begin
      value_q <= wdata_i;
    end
  end

  // The induction step needs each copy to agree even while its port
  // reads another address. The visible guarantee uses only the outputs.
  logic [READS-1:0] copy_ok, hit, read_ok;
  for (genvar r = 0; r < READS; r++) begin : g_port
    assign copy_ok[r] = dut.g_read[r].ram_q[addr_q] == value_q;
    assign hit[r] = raddr_i[r] == addr_q;
    assign read_ok[r] = !hit[r] || data[r] == value_q;
  end
  always_comb if (valid_q) begin
    h_copies: assert (&copy_ok);
    a_read: assert (&read_ok);
    c_all: cover (&hit && !we_i);
    c_different: cover (hit[0] && !hit[READS-1] && we_i && waddr_i != addr_q);
    c_replace: cover (&hit && we_i && waddr_i == addr_q && wdata_i != value_q);
    c_disabled: cover (hit[READS-1] && !we_i && waddr_i == addr_q && wdata_i != value_q);
  end
endmodule
`default_nettype wire
