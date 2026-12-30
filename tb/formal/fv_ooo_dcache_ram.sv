// Read-first data RAM (#193). Choose an arbitrary word at the first edge.
// Its initial contents are unspecified. Sample them once, before the first
// write, then track the word using only the write port.
`default_nettype none
module fv_ooo_dcache_ram #(
    parameter int unsigned DEPTH = 512
) (
    input wire                     clk_i,
    input wire [$clog2(DEPTH)-1:0] watch_i,
    input wire [7:0]               we_i,
    input wire [$clog2(DEPTH)-1:0] waddr_i,
    input wire [63:0]              wdata_i,
    input wire [$clog2(DEPTH)-1:0] raddr_i
);
  wire [63:0] data;
  slop_ooo_dcache_ram #(.DEPTH(DEPTH)) dut (
      .clk_i, .we_i, .waddr_i, .wdata_i, .raddr_i, .rdata_o(data));

  logic started_q = 1'b0;
  logic [$clog2(DEPTH)-1:0] addr_q;
  logic [63:0] word_q;
  wire [$clog2(DEPTH)-1:0] addr = started_q ? addr_q : watch_i;
  wire [63:0] word = started_q ? word_q : dut.mem_q[addr];
  wire [7:0] enables = waddr_i == addr ? we_i : 8'b0;
  wire [63:0] mask;
  for (genvar b = 0; b < 8; b++) assign mask[8*b+:8] = {8{enables[b]}};

  // The first edge samples the old word even on a write to it. The
  // following edge delivers that word, independent of the next request.
  logic hit_q = 1'b0, due_q = 1'b0;
  logic [63:0] sample_q, expected_q;
  always_ff @(posedge clk_i) begin
    started_q  <= 1'b1;
    addr_q     <= addr;
    word_q     <= (word & ~mask) | (wdata_i & mask);
    hit_q      <= raddr_i == addr;
    sample_q   <= word;
    due_q      <= hit_q;
    expected_q <= sample_q;
  end

  always_comb begin
    h_word:   assert (!started_q || dut.mem_q[addr_q] == word_q);
    h_sample: assert (!hit_q || dut.read_q == sample_q);
    a_read:   assert (!due_q || data == expected_q);
    c_masked: cover (started_q && raddr_i == addr && enables == 8'h81 && wdata_i == ~word);
    c_other:  cover (hit_q && raddr_i == addr && waddr_i != addr && (&we_i));
    c_change: cover (due_q && hit_q && data == expected_q && data != sample_q);
    c_gap:    cover (due_q && !hit_q && data == expected_q && we_i == 0);
  end
endmodule
`default_nettype wire
