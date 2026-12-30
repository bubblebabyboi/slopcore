// Compare each accepted AXI beat with a 64-bit word reference. Include
// consecutive responses and the last beat in a burst. No bus assumptions.
`default_nettype none
module fv_axi_memeng #(
    parameter int unsigned DW = 512
) (
    input wire clk_i, rst_ni, start_i,
    input wire [1:0] mode_i,
    input wire [63:0] base_i, size_i, seed_i,
    input wire m_axi_awready, m_axi_wready, m_axi_bvalid, m_axi_arready,
    input wire m_axi_rlast, m_axi_rvalid,
    input wire [1:0] m_axi_bresp, m_axi_rresp,
    input wire [DW-1:0] m_axi_rdata
);
  localparam int unsigned LANES = DW / 64;
  localparam int unsigned LB = $clog2(DW / 8);
  wire ready, busy;
  wire [31:0] count;
  wire [63:0] first;
  slop_axi_memeng #(.AXI_DATA_W(DW)) dut (
      .clk_i, .rst_ni, .start_i, .mode_i, .base_i, .size_i, .seed_i,
      .m_axi_awready, .m_axi_wready, .m_axi_bid('0), .m_axi_bvalid, .m_axi_bresp,
      .m_axi_arready, .m_axi_rid('0), .m_axi_rlast, .m_axi_rvalid, .m_axi_rdata,
      .m_axi_rresp, .m_axi_rready(ready), .busy_o(busy),
      .mism_count_o(count), .fail_addr_o(first));

  logic started = 1'b0;
  logic valid_q;
  logic [DW-1:0] beat_q;
  logic [63:0] base_q, pattern_q;
  logic address_q;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    valid_q <= rst_ni && ready && m_axi_rvalid;
    beat_q <= m_axi_rdata;
    base_q <= {dut.r_addr_q[63:LB], LB'(0)};
    pattern_q <= dut.seed_q;
    address_q <= dut.addrpat_q;
  end

  logic [LANES-1:0] bad;
  logic [63:0] addr;
  logic found;
  always_comb begin
    addr = '0;
    found = 1'b0;
    for (int i = 0; i < LANES; i++) begin
      bad[i] = beat_q[i*64 +: 64] != (pattern_q ^ (address_q ? base_q + 64'(8*i) : 64'd0));
      if (bad[i] && !found) addr = base_q + 64'(8*i);
      found |= bad[i];
    end
  end
  logic [31:0] count_q;
  logic [63:0] first_q;
  always_ff @(posedge clk_i) begin
    if (!rst_ni) begin
      first_q <= '0;
      count_q <= '0;
    end else begin
      // A new run clears both fields. A simultaneous late beat under
      // unconstrained AXI inputs updates only fields it actually writes.
      first_q <= (!busy && start_i) ? '0 : first;
      count_q <= (!busy && start_i) ? '0 : count;
      if (valid_q && |bad) begin
        if (count == 0) first_q <= addr;
        count_q <= count > 32'hffff_fff0 ? '1 : count + $countones(bad);
      end
    end
  end
  always_comb if (started && rst_ni) begin
    h_valid: assert (valid_q == dut.rv_q);
    if (valid_q) begin
      a_lanes: assert (dut.lane_bad == bad);
      a_words: assert (dut.nbad == $countones(bad));
      if (|bad) a_addr: assert (dut.first_bad == addr);
    end
    a_count: assert (count_q == count);
    a_first: assert (first_q == first);
    c_gapless: cover (valid_q && |bad && ready && m_axi_rvalid);
    c_clean: cover (valid_q && !bad && count != 0);
    c_all: cover (valid_q && &bad && count == 0);
  end
endmodule
`default_nettype wire
