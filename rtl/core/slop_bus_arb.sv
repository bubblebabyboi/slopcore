// Two-master arbiter for the Slopcore memory bus (protocol in
// slop_cpu.sv). Master 1 (D$) has priority over master 0
// (I$) when both request in the same cycle. Up to OPEN requests
// may wait for their answer, line reads of both masters. The
// answers come in the order of the requests, so a queue of
// owners (owner_q) says whose the next one is. A written line gets
// no answer and may go beside open reads. A single beat is alone:
// it is offered only when no answer is owed, and nothing is
// offered until its own is complete. So accesses to devices stay in
// order, and only one of memory and devices answers.
// A request beat offered to the slave but not yet accepted
// (valid && !ready) keeps its master selected (hold_q), so the
// offered payload stays stable until the handshake (AXI rule)
// even if the other master raises its valid meanwhile. The
// same holds between the beats of a written line, also if the
// master pauses there. req_wdata_o is that of the D$ also on reads,
// where it means nothing.
`default_nettype none
module slop_bus_arb #(
    parameter int unsigned OPEN = 4
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    // Master 0: instruction cache (reads only)
    input  wire        m0_req_valid_i,
    output logic       m0_req_ready_o,
    input  wire [63:0] m0_req_addr_i,
    input  wire [7:0]  m0_req_len_i,
    input  wire [7:0]  m0_req_be_i,
    output logic       m0_rsp_valid_o,
    // Master 1: data cache
    input  wire        m1_req_valid_i,
    output logic       m1_req_ready_o,
    input  wire [63:0] m1_req_addr_i,
    input  wire        m1_req_write_i,
    input  wire [7:0]  m1_req_len_i,
    input  wire [63:0] m1_req_wdata_i,
    input  wire [7:0]  m1_req_be_i,
    input  wire        m1_req_last_i,
    output logic       m1_rsp_valid_o,
    // Slave port (response data/last are broadcast to masters)
    output logic       req_valid_o,
    input  wire        req_ready_i,
    output logic [63:0] req_addr_o,
    output logic       req_write_o,
    output logic [7:0] req_len_o,
    output logic [63:0] req_wdata_o,
    output logic [7:0] req_be_o,
    output logic       req_last_o,
    output logic       req_inst_o,
    input  wire        rsp_valid_i,
    input  wire        rsp_last_i
);
  logic [OPEN-1:0] open_q, owner_q;   // requests without their answer, oldest in bit 0; 1: of the D$
  logic            alone_q;           // that one is a single beat
  logic            hold_q, hold_sel_q;
  logic            sel, line, taken, done;
  logic [OPEN-1:0] left, owners;      // without the one whose last beat is here
  assign sel = hold_q ? hold_sel_q : m1_req_valid_i;
  assign line = req_len_o != 8'd0;
  assign done = rsp_valid_i && rsp_last_i;
  assign left = done ? open_q >> 1 : open_q;
  assign owners = done ? owner_q >> 1 : owner_q;
  assign taken = req_valid_o && req_ready_i && !(req_write_o && line);  // it gets an answer

  always_comb begin
    req_valid_o = (sel ? m1_req_valid_i : m0_req_valid_i) && !alone_q && (line || !open_q[0]);
    req_addr_o  = sel ? m1_req_addr_i : m0_req_addr_i;
    req_write_o = sel && m1_req_write_i;
    req_len_o   = sel ? m1_req_len_i : m0_req_len_i;
    req_wdata_o = m1_req_wdata_i;
    req_be_o    = sel ? m1_req_be_i : m0_req_be_i;
    req_last_o  = !sel || m1_req_last_i;
    req_inst_o  = !sel;
    m0_req_ready_o = !sel && req_valid_o && req_ready_i;
    m1_req_ready_o = sel && req_valid_o && req_ready_i;
    m0_rsp_valid_o = rsp_valid_i && !owner_q[0];
    m1_rsp_valid_o = rsp_valid_i && owner_q[0];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      open_q <= '0;
      owner_q <= '0;
      alone_q <= 1'b0;
      hold_q <= 1'b0;
      hold_sel_q <= 1'b0;
    end else begin
      // A new one goes behind those that are left.
      for (int k = 0; k < int'(OPEN); k++) begin
        open_q[k] <= left[k] || (taken && ((k == 0) || left[(k + int'(OPEN) - 1) % int'(OPEN)]));
        owner_q[k] <= left[k] ? owners[k] : sel;
      end
      alone_q <= (taken && !line) || (alone_q && !done);
      if (req_valid_o) hold_q <= !(req_ready_i && req_last_o);
      hold_sel_q <= sel;
    end
  end

  // Simulation checks (enabled one cycle after reset release).
`ifndef SYNTHESIS
  // Low until reset: pre-reset state is arbitrary under
  // +verilator+rand+reset+2. A plain always, not always_ff, so the
  // initial block may also write it (IEEE 1800 9.2.2.4: an
  // always_ff variable has no other writer; a declaration
  // initialiser trips Verilator's PROCASSINIT instead).
  logic chk_live_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) chk_live_q <= 1'b0;
    else chk_live_q <= 1'b1;
  end
  a_rsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      rsp_valid_i |-> open_q[0])
    else $error("bus_arb: response with no transaction");
  a_room: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      taken |-> !left[OPEN-1])
    else $error("bus_arb: more reads open than there are places");
  // Request-channel stability: an offered beat that is not
  // accepted is offered again, unchanged, in the next cycle.
  a_req_stable: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (req_valid_o && !req_ready_i) |=>
      (req_valid_o && $stable(req_addr_o) && $stable(req_write_o) &&
       $stable(req_len_o) && (!req_write_o || $stable(req_wdata_o)) &&
       $stable(req_be_o) && $stable(req_last_o) && $stable(req_inst_o)))
    else $error("bus_arb: request changed while valid && !ready");
`endif
endmodule
`default_nettype wire
