// The refill buffer used to write directly from memory or the store
// port on each edge. Check that transition on arbitrary prior contents,
// including bus gaps, any rotation, and even unreachable combinations
// of store and refill controls. Also check both readers of the buffer.
`default_nettype none
module fv_ooo_fill #(
    parameter int unsigned SETS = 256, WAYS = 8, PART = 8
) (input wire clk_i, rst_ni, input wire [63:0] data_i, output wire ok);
  slop_ooo_dcache #(.SETS(SETS), .WAYS(WAYS), .PART(PART), .EARLY_PICK(1'b1)) dut (
      .clk_i, .rst_ni, .bus_rsp_rdata_i(data_i));

  localparam int WORD_W = $clog2(WAYS);
  typedef logic [WORD_W-1:0] word_t;
  wire filling = dut.line_q == 3'd4;
  logic [WAYS-1:0][63:0] expected_q;
  logic [WAYS-1:0] writes_ok;
  for (genvar r = 0; r < int'(WAYS); r++) begin : g_bank
    wire [WORD_W-1:0] offset = word_t'(r) ^ dut.way_q;
    always_ff @(posedge clk_i) begin
      if (filling && (dut.count_q == offset) && !dut.have_q[offset])
        expected_q[r] <= data_i;
      else if (!filling && dut.joined_q && (dut.w_at_q[WORD_W-1:0] == offset))
        expected_q[r] <= dut.w_data_q;
      else
        expected_q[r] <= dut.fill_q[r];
    end
    assign writes_ok[r] = dut.g_ram[r].u_ram.wdata_i == (dut.swaps ? expected_q[r] : dut.w_data_q);
  end
  assign ok = (expected_q == dut.fill_q) && (dut.come_word == expected_q[dut.come_at]) && (&writes_ok);
endmodule
`default_nettype wire
