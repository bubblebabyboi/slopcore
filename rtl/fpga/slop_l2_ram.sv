// Memory array of the second-level cache (slop_l2cache): one port, one
// read or one write per cycle, write enable per lane. Read data comes
// from a register LAT cycles after the read and stays until the next
// read's data replaces it. A write does not change it. The registers
// have no reset, so Vivado can absorb them into the memory blocks.
//
// The contents are undefined at power-up and kept over a reset:
// UltraRAM cannot be initialised. slop_l2cache relies on neither.
`default_nettype none
module slop_l2_ram #(
    parameter int unsigned WIDTH = 512,
    parameter int unsigned DEPTH = 16384,
    parameter int unsigned LANES = 64,   // WIDTH % LANES == 0
    parameter int unsigned LAT = 2,      // >= 2
    /* verilator lint_off UNUSEDPARAM */
    parameter STYLE = "ultra"            // ram_style: "ultra" or "block"
    /* verilator lint_on UNUSEDPARAM */
) (
    input  wire                     clk_i,
    input  wire                     en_i,
    input  wire [LANES-1:0]         we_i,   // 0 = read
    input  wire [$clog2(DEPTH)-1:0] addr_i,
    input  wire [WIDTH-1:0]         wdata_i,
    output logic [WIDTH-1:0]        rdata_o
);
  localparam int unsigned LW = WIDTH / LANES;
  // Deep UltraRAM chains need a cycle between the L2 controller's port
  // arbitration and the cascaded enables. Move one of the response stages
  // to the input, including writes so read/write ordering stays the same.
  localparam int unsigned READ_LAT = (LAT > 2) ? LAT - 1 : LAT;
  logic                     rd, wr;
  logic [LANES-1:0]         we;
  logic [$clog2(DEPTH)-1:0] addr;
  logic [WIDTH-1:0]         wdata;

  if (LAT > 2) begin : g_input
    // Decode before the register so the RAM enables need no further
    // gating. Let Vivado put copies near each group of UltraRAM chains.
    (* max_fanout = 4 *) logic rd_en_q, wr_en_q;
    always_ff @(posedge clk_i) begin
      rd_en_q <= en_i && !(|we_i);
      wr_en_q <= en_i && (|we_i);
      we    <= we_i;
      addr  <= addr_i;
      wdata <= wdata_i;
    end
    assign rd = rd_en_q;
    assign wr = wr_en_q;
  end else begin : g_direct
    assign rd    = en_i && !(|we_i);
    assign wr    = en_i && (|we_i);
    assign we    = we_i;
    assign addr  = addr_i;
    assign wdata = wdata_i;
  end

  (* ram_style = STYLE *) logic [WIDTH-1:0] mem_q [DEPTH];
  logic [WIDTH-1:0] rd_q [READ_LAT];
  logic [READ_LAT-2:0] new_q;   // rd_q[k] was loaded in the last cycle

  always_ff @(posedge clk_i) begin
    if (rd) rd_q[0] <= mem_q[addr];
    if (wr) begin
      for (int l = 0; l < int'(LANES); l++) begin
        if (we[l]) mem_q[addr][l*LW +: LW] <= wdata[l*LW +: LW];
      end
    end
  end
  always_ff @(posedge clk_i) new_q[0] <= rd;
  for (genvar k = 1; k < READ_LAT; k++) begin : g_pipe
    if (k > 1) begin : g_valid
      always_ff @(posedge clk_i) new_q[k-1] <= new_q[k-2];
    end
    // Leave the final register between the 4 MiB array and the line
    // buffer's lane select. It already counts toward the read latency.
    if (LAT == 3) begin : g_split
      (* keep = "true" *) wire [WIDTH-1:0] array_data;
      assign array_data = rd_q[k-1];
      always_ff @(posedge clk_i) if (new_q[k-1]) rd_q[k] <= array_data;
    end else begin : g_fold
      always_ff @(posedge clk_i) if (new_q[k-1]) rd_q[k] <= rd_q[k-1];
    end
  end
  assign rdata_o = rd_q[READ_LAT-1];
endmodule
`default_nettype wire
