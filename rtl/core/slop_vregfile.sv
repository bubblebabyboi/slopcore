// Vector register file (issue #23; element-serial rework).
// 32 registers of VLEN=512 bits stored as 256 words of 64
// bits (word address = {reg[4:0], word[2:0]}; element 0 is
// the lowest bits of word 0 of the first register).
//
// Storage is three identical 1R1W replicas of a 256x64 RAM
// with byte-write enables and a *synchronous* read (address
// sampled on the clock edge when re is high; the output
// register holds while re is low). One replica serves each
// read port (A = vs2/index, B = vs1, C = old vd/store data),
// and every write goes to all three. Each replica maps
// directly to a simple-dual-port BRAM (512x72 SDP) or a
// LUTRAM on FPGA.
//
// The replicas never read and write the same word in one cycle.
//  * a read of the word being written by a FULL-word write (wbe=FF)
//    is not sent to the replica; the port returns the write data
//    instead (one-cycle full-word bypass, write-first semantics);
//  * a read colliding with a PARTIAL write is illegal and asserted
//    against in simulation. The vector unit avoids it by write
//    combining (most element writes are full-word) and by retrying
//    the read a cycle later otherwise (coll_g, coll_s0 in slop_vec.sv);
//    the core's vector load/store sequencer never reads (RD phase)
//    and writes (ACC/WO phases) in the same cycle.
// A read in the cycle after a write sees the written data.
//
// Read latency (slop_cache_pkg::VRF_OREG). Without VRF_OREG,
// read data is valid the cycle after re. With VRF_OREG each
// port has an output register after the replica. A
// read issued at cycle T is at the replica output at T+1 (bypass
// applied there) and is loaded into the port's output register when
// ld_*_i is high, so with ld high at T+1 it is valid at T+2. The
// register holds while ld is low, which lets a two-deep consumer
// pipeline (read in flight + data in use) stall without losing
// data, provided no new read is issued on the port while the
// in-flight word waits at the replica output. Consumers that never
// stall tie ld high. ld_*_i is ignored without VRF_OREG.
// With A_OREG = 0 the output register of port A is outside: rdata_a_o
// is what goes into it, valid at T+1 in every build.
//
// Consumer contract: read data is valid at the latency above
// and is then held while re stays low, but a held word does
// NOT reflect writes that land after it was sampled. A
// consumer may hold read data across a write only if that
// write cannot touch bytes it still uses (true for the
// vector unit's in-order element pipeline and the MEM
// sequencer's RD/ACC phases; see docs/CORE.md).
//
// v0 is additionally mirrored in a 512-bit shadow so the
// mask bit of any element is available without a read port.
`default_nettype none
module slop_vrf_bank (
    input  wire        clk_i,
    input  wire        re_i,
    input  wire [7:0]  raddr_i,
    output logic [63:0] rdata_o,
    input  wire        we_i,
    input  wire [7:0]  waddr_i,
    input  wire [7:0]  wbe_i,
    input  wire [63:0] wdata_i
);
  logic [63:0] mem_q [256];
  always_ff @(posedge clk_i) begin
    if (we_i) begin
      for (int b = 0; b < 8; b++) begin
        if (wbe_i[b]) mem_q[waddr_i][b*8 +: 8] <= wdata_i[b*8 +: 8];
      end
    end
    if (re_i) rdata_o <= mem_q[raddr_i];
  end
endmodule

module slop_vregfile import slop_cache_pkg::VRF_OREG; #(
    parameter bit A_OREG = 1'b1
) (
    input  wire        clk_i,
    // rst is unnecessary: vector registers are uninitialized
    // architecturally (tests write before reading).

    input  wire        re_a_i,
    input  wire [7:0]  raddr_a_i,
    output logic [63:0] rdata_a_o,
    input  wire        re_b_i,
    input  wire [7:0]  raddr_b_i,
    output logic [63:0] rdata_b_o,
    input  wire        re_c_i,
    input  wire [7:0]  raddr_c_i,
    output logic [63:0] rdata_c_o,
    // Output-register load enables (VRF_OREG only; see above).
    input  wire        ld_a_i,
    input  wire        ld_b_i,
    input  wire        ld_c_i,
    output logic [511:0] v0_o,      // mask register shadow

    // The word read by C, B, A is the one written, if there are a read and a write. Whoever
    // makes the addresses knows it earlier than a comparison of them would, and checks it.
    input  wire [2:0]  same_i,
    input  wire        we_i,
    input  wire [7:0]  waddr_i,
    input  wire [7:0]  wbe_i,       // byte enables
    input  wire [63:0] wdata_i
);

  logic [2:0]  re;
  logic [7:0]  raddr [3];
  logic [63:0] ram_q [3];
  assign re = {re_c_i, re_b_i, re_a_i};
  assign raddr[0] = raddr_a_i;
  assign raddr[1] = raddr_b_i;
  assign raddr[2] = raddr_c_i;

  // Full-word bypass state per port: the read sampled a word that a
  // full-word write wrote in the same cycle; return that data and
  // keep returning it (hold) until the port's next read.
  logic [2:0]  coll, byp_q;
  logic [63:0] byp_data_q [3];

  for (genvar p = 0; p < 3; p++) begin : g_port
    assign coll[p] = re[p] && we_i && same_i[p];
    slop_vrf_bank u_bank (
        .clk_i   (clk_i),
        .re_i    (re[p] && !coll[p]),
        .raddr_i (raddr[p]),
        .rdata_o (ram_q[p]),
        .we_i    (we_i),
        .waddr_i (waddr_i),
        .wbe_i   (wbe_i),
        .wdata_i (wdata_i)
    );
    always_ff @(posedge clk_i) begin
      if (re[p]) begin
        byp_q[p] <= coll[p];
        byp_data_q[p] <= wdata_i;
      end
    end
`ifndef SYNTHESIS
    // The full-word bypass cannot supply the unwritten bytes of a partial write.
    always_ff @(posedge clk_i) begin
      if (coll[p] && (wbe_i != 8'hff))
        $error("slop_vregfile: port %0d reads word %0d in the cycle a partial write (be %h) writes it",
               p, raddr[p], wbe_i);
    end
`endif
  end

  // Replica output with the full-word bypass applied (the read
  // data in the cycle after the read).
  logic [63:0] rd1 [3];
  for (genvar p = 0; p < 3; p++) begin : g_rd1
    assign rd1[p] = byp_q[p] ? byp_data_q[p] : ram_q[p];
  end
  if (VRF_OREG) begin : g_oreg
    logic [2:0]  ld;
    logic [63:0] out_q [3];
    assign ld = {ld_c_i, ld_b_i, ld_a_i || !A_OREG};
    always_ff @(posedge clk_i) begin
      for (int p = 0; p < 3; p++) begin
        if (ld[p]) out_q[p] <= rd1[p];
      end
    end
    assign rdata_a_o = A_OREG ? out_q[0] : rd1[0];
    assign rdata_b_o = out_q[1];
    assign rdata_c_o = out_q[2];
  end else begin : g_noreg
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_ld;
    assign unused_ld = ld_a_i ^ ld_b_i ^ ld_c_i;
    /* verilator lint_on UNUSEDSIGNAL */
    assign rdata_a_o = rd1[0];
    assign rdata_b_o = rd1[1];
    assign rdata_c_o = rd1[2];
  end

  // v0 shadow (register 0 = words 0..7).
  logic [511:0] v0_q;
  always_ff @(posedge clk_i) begin
    if (we_i && (waddr_i[7:3] == 5'd0)) begin
      for (int b = 0; b < 8; b++) begin
        if (wbe_i[b]) v0_q[{waddr_i[2:0], 6'd0} + 9'(b * 8) +: 8] <=
            wdata_i[b*8 +: 8];
      end
    end
  end
  assign v0_o = v0_q;

endmodule
`default_nettype wire
