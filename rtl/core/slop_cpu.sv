// Slopcore CPU subsystem: one of the two cores + L1 I$ + L1 D$ + bus
// arbiter, presenting one memory-bus master port.
//
// Memory bus ("mbus", in order):
//   Request channel, valid/ready (valid never waits for ready;
//   payload stable while valid && !ready, req_wdata on writes):
//     req_addr   byte address (PA). Bursts: line-aligned on the
//                first beat; each write beat carries its own
//                beat address.
//     req_write  1 = write
//     req_len    beats - 1 (0 = single beat; line bursts are
//                LINE_BYTES/8 - 1, incrementing, 8 bytes/beat)
//     req_wdata, req_be   write data / byte lanes of the aligned
//                64-bit word (req_wdata means nothing on reads).
//                Single-beat reads also carry the
//                accessed lanes in req_be (I/O devices see the
//                exact access width).
//     req_last   last write beat (always 1 on reads)
//     req_inst   instruction fetch (AXI ARPROT[2] equivalent)
//   A read takes one request beat and returns len+1 response
//   beats. A write takes len+1 request beats; nothing else comes
//   between them. A single one returns one response beat, a line
//   gets no answer: it is over for the master when its last beat
//   is taken.
//   Response channel: rsp_valid (no ready: the
//   master is always waiting for it), rsp_rdata, rsp_last
//   (last beat of the transaction; 1 on write acks). The first
//   response beat may come no earlier than the cycle after the
//   request beat that completes the request.
//   Up to 4 line reads may wait for their answer. The answers
//   come in the order of the requests; a slave may take fewer at
//   a time. Written lines may go beside them. A single beat is
//   offered only when no answer is owed, and nothing else before
//   its own answer: so devices are accessed in order.
//   The slave performs requests in the order in which it takes
//   them: a read behind a written line gets the new data. One
//   that was taken before it may get old or new words.
//
// Cacheability (PMA): a PA is cacheable iff cache_en_i and it
// lies in [C0_BASE, C0_BASE+C0_SIZE) or [C1_BASE, C1_BASE+
// C1_SIZE). The defaults make the soc_tb / DT DRAM window
// 0x8000_0000..0xFFFF_FFFF cacheable and everything below it
// (boot ROM, CLINT, PLIC, UART, crypto) I/O. cache_en_i is a
// strap (must not change after reset).
//
// The dbg_st_* outputs mirror every store request the core
// hands its data port (stores, SC/AMO write phases, PTE A/D
// updates) at the handshake. They exist for test harnesses
// (HTIF tohost lives in cacheable RAM and may never reach the
// bus under write-back) and can be left unconnected.
`default_nettype none
module slop_cpu import slop_cache_pkg::*; #(
    parameter int unsigned IC_SETS = 128,
    parameter int unsigned IC_WAYS = 8,
    parameter int unsigned DC_SETS = 64,
    parameter int unsigned DC_WAYS = 8,
    parameter int unsigned LINE_BYTES = 64,
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    input  wire        rst_soon_i,      // see slop_core
    input  wire [63:0] boot_pc_i,
    input  wire        cache_en_i,
    // Memory bus master
    output logic       bus_req_valid_o,
    input  wire        bus_req_ready_i,
    output logic [63:0] bus_req_addr_o,
    output logic       bus_req_write_o,
    output logic [7:0] bus_req_len_o,
    output logic [63:0] bus_req_wdata_o,
    output logic [7:0] bus_req_be_o,
    output logic       bus_req_last_o,
    output logic       bus_req_inst_o,
    input  wire        bus_rsp_valid_i,
    input  wire [63:0] bus_rsp_rdata_i,
    input  wire        bus_rsp_last_i,
    // Trap observability / control (see slop_core)
    output wire        trap_o,
    output wire [63:0] trap_cause_o,
    output wire [63:0] trap_pc_o,
    input  wire        trap_halt_i,
    input  wire [63:0] time_i,          // platform time (CLINT mtime)
    input  wire        irq_m_timer_i,
    input  wire        irq_m_soft_i,
    input  wire        irq_m_ext_i,
    input  wire        irq_s_timer_i,
    input  wire        irq_s_ext_i,
    // Store observation (test harnesses only)
    output logic       dbg_st_valid_o,
    output logic [63:0] dbg_st_addr_o,
    output logic [7:0] dbg_st_be_o,
    output logic [63:0] dbg_st_wdata_o,
    output logic [63:0] dbg_fetch_pa_o   // current fetch PA (diagnostics)
);
  logic        ireq_valid, ireq_ready, ireq_spec, irsp_valid, ic_inval;
  logic [63:0] ireq_addr;
  logic [63:0] irsp_rdata;
  logic        irsp_wide;
  // D$ <-> arbiter m1
  logic        db_valid, db_ready, db_write, db_last, db_rsp_valid;
  logic [63:0] db_addr, db_wdata;
  logic [7:0]  db_len, db_be;
  logic        ev_imiss;
`ifdef SLOP_INORDER
  logic        dreq_valid, dreq_ready, drsp_valid;
  logic [63:0] dreq_addr, dreq_wdata, drsp_rdata;
  logic [1:0]  dreq_op;
  logic [7:0]  dreq_be;
  logic        dreq_may, dreq_fast, dpre_valid, dpre_load;
  logic [11:0] dpre_addr;
  logic        ev_dmiss;
`endif
  // The out-of-order core (docs/OOO_DESIGN.md), or with +define+SLOP_INORDER the in-order
  // one. The ports are the same, but the data cache of the first is inside, with a memory
  // bus in place of the data port.
`ifndef SLOP_INORDER
`ifdef SLOP_DCACHE_128
  localparam int unsigned OOO_DC_SETS = 256;
  if (((DC_SETS != 64) && (DC_SETS != 256)) || DC_WAYS != 8 || LINE_BYTES != 64) begin : g_bad_geometry
    $error("SLOP_DCACHE_128 needs 8 ways and 64-byte lines with the standard or 256-set configuration");
  end
`else
  localparam int unsigned OOO_DC_SETS = DC_SETS;
`endif
  slop_ooo_core #(
      .DC_SETS(OOO_DC_SETS), .DC_WAYS(DC_WAYS),
`else
  slop_core #(
`endif
      .C0_BASE(C0_BASE), .C0_SIZE(C0_SIZE),
      .C1_BASE(C1_BASE), .C1_SIZE(C1_SIZE)
  ) u_core (
      .clk_i          (clk_i),
      .rst_ni         (rst_ni),
      .rst_soon_i     (rst_soon_i),
      .cache_en_i     (cache_en_i),
      .boot_pc_i      (boot_pc_i),
      .ireq_valid_o   (ireq_valid),
      .ireq_ready_i   (ireq_ready),
      .ireq_addr_o    (ireq_addr),
      .ireq_spec_o    (ireq_spec),
      .irsp_valid_i   (irsp_valid),
      .irsp_rdata_i   (irsp_rdata),
      .irsp_wide_i    (irsp_wide),
      .icache_inval_o (ic_inval),
`ifndef SLOP_INORDER
      .dbus_req_valid_o (db_valid),
      .dbus_req_ready_i (db_ready),
      .dbus_req_addr_o  (db_addr),
      .dbus_req_write_o (db_write),
      .dbus_req_len_o   (db_len),
      .dbus_req_wdata_o (db_wdata),
      .dbus_req_be_o    (db_be),
      .dbus_req_last_o  (db_last),
      .dbus_rsp_valid_i (db_rsp_valid),
      .dbus_rsp_rdata_i (bus_rsp_rdata_i),
      .dbus_rsp_last_i  (bus_rsp_last_i),
      .store_o          (dbg_st_valid_o),
      .store_addr_o     (dbg_st_addr_o),
      .store_bytes_o    (dbg_st_be_o),
      .store_data_o     (dbg_st_wdata_o),
`else
      .dreq_valid_o   (dreq_valid),
      .dreq_ready_i   (dreq_ready),
      .dreq_addr_o    (dreq_addr),
      .dreq_op_o      (dreq_op),
      .dreq_wdata_o   (dreq_wdata),
      .dreq_be_o      (dreq_be),
      .dreq_may_o     (dreq_may),
      .dreq_fast_o    (dreq_fast),
      .dpre_valid_o   (dpre_valid),
      .dpre_load_o    (dpre_load),
      .dpre_addr_o    (dpre_addr),
      .drsp_valid_i   (drsp_valid),
      .drsp_rdata_i   (drsp_rdata),
      .ev_dmiss_i     (ev_dmiss),
`endif
      .trap_o         (trap_o),
      .trap_cause_o   (trap_cause_o),
      .trap_pc_o      (trap_pc_o),
      .trap_halt_i    (trap_halt_i),
      .time_i         (time_i),
      .irq_m_timer_i  (irq_m_timer_i),
      .irq_m_soft_i   (irq_m_soft_i),
      .irq_m_ext_i    (irq_m_ext_i),
      .irq_s_timer_i  (irq_s_timer_i),
      .irq_s_ext_i    (irq_s_ext_i),
      .ev_imiss_i     (ev_imiss)
  );

`ifdef SLOP_INORDER
  assign dbg_st_valid_o = dreq_valid && dreq_ready && (dreq_op == DOP_STORE);
  assign dbg_st_addr_o = dreq_addr;
  assign dbg_st_be_o = dreq_be;
  assign dbg_st_wdata_o = dreq_wdata;
`endif
  assign dbg_fetch_pa_o = ireq_addr;

  // I$ <-> arbiter m0
  logic        ib_valid, ib_ready, ib_rsp_valid;
  logic [63:0] ib_addr;
  logic [7:0]  ib_len, ib_be;

  slop_icache #(
      .SETS(IC_SETS), .WAYS(IC_WAYS), .LINE_BYTES(LINE_BYTES),
      .C0_BASE(C0_BASE), .C0_SIZE(C0_SIZE),
      .C1_BASE(C1_BASE), .C1_SIZE(C1_SIZE)
  ) u_icache (
      .clk_i           (clk_i),
      .rst_ni          (rst_ni),
      .cache_en_i      (cache_en_i),
      .inval_i         (ic_inval),
      .req_valid_i     (ireq_valid),
      .req_ready_o     (ireq_ready),
      .req_addr_i      (ireq_addr),
      .req_spec_i      (ireq_spec),
      .rsp_valid_o     (irsp_valid),
      .miss_o          (ev_imiss),
      .rsp_rdata_o     (irsp_rdata),
      .rsp_wide_o      (irsp_wide),
      .bus_req_valid_o (ib_valid),
      .bus_req_ready_i (ib_ready),
      .bus_req_addr_o  (ib_addr),
      .bus_req_len_o   (ib_len),
      .bus_req_be_o    (ib_be),
      .bus_rsp_valid_i (ib_rsp_valid),
      .bus_rsp_rdata_i (bus_rsp_rdata_i),
      .bus_rsp_last_i  (bus_rsp_last_i)
  );

`ifndef SLOP_INORDER
  if (LINE_BYTES != 8 * DC_WAYS) begin : g_sizes
    $error("slop_cpu: slop_ooo_dcache needs as many ways as words in a line");
  end
`else
  slop_dcache #(
      .SETS(DC_SETS), .WAYS(DC_WAYS), .LINE_BYTES(LINE_BYTES),
      .C0_BASE(C0_BASE), .C0_SIZE(C0_SIZE),
      .C1_BASE(C1_BASE), .C1_SIZE(C1_SIZE)
  ) u_dcache (
      .clk_i           (clk_i),
      .rst_ni          (rst_ni),
      .cache_en_i      (cache_en_i),
      .req_valid_i     (dreq_valid),
      .req_ready_o     (dreq_ready),
      .req_addr_i      (dreq_addr),
      .req_op_i        (dreq_op),
      .req_wdata_i     (dreq_wdata),
      .req_be_i        (dreq_be),
      .req_may_i       (dreq_may),
      .req_fast_i      (dreq_fast),
      .pre_valid_i     (dpre_valid),
      .pre_load_i      (dpre_load),
      .pre_addr_i      (dpre_addr),
      .rsp_valid_o     (drsp_valid),
      .miss_o          (ev_dmiss),
      .rsp_rdata_o     (drsp_rdata),
      .bus_req_valid_o (db_valid),
      .bus_req_ready_i (db_ready),
      .bus_req_addr_o  (db_addr),
      .bus_req_write_o (db_write),
      .bus_req_len_o   (db_len),
      .bus_req_wdata_o (db_wdata),
      .bus_req_be_o    (db_be),
      .bus_req_last_o  (db_last),
      .bus_rsp_valid_i (db_rsp_valid),
      .bus_rsp_rdata_i (bus_rsp_rdata_i),
      .bus_rsp_last_i  (bus_rsp_last_i)
  );
`endif

  slop_bus_arb u_arb (
      .clk_i          (clk_i),
      .rst_ni         (rst_ni),
      .m0_req_valid_i (ib_valid),
      .m0_req_ready_o (ib_ready),
      .m0_req_addr_i  (ib_addr),
      .m0_req_len_i   (ib_len),
      .m0_req_be_i    (ib_be),
      .m0_rsp_valid_o (ib_rsp_valid),
      .m1_req_valid_i (db_valid),
      .m1_req_ready_o (db_ready),
      .m1_req_addr_i  (db_addr),
      .m1_req_write_i (db_write),
      .m1_req_len_i   (db_len),
      .m1_req_wdata_i (db_wdata),
      .m1_req_be_i    (db_be),
      .m1_req_last_i  (db_last),
      .m1_rsp_valid_o (db_rsp_valid),
      .req_valid_o    (bus_req_valid_o),
      .req_ready_i    (bus_req_ready_i),
      .req_addr_o     (bus_req_addr_o),
      .req_write_o    (bus_req_write_o),
      .req_len_o      (bus_req_len_o),
      .req_wdata_o    (bus_req_wdata_o),
      .req_be_o       (bus_req_be_o),
      .req_last_o     (bus_req_last_o),
      .req_inst_o     (bus_req_inst_o),
      .rsp_valid_i    (bus_rsp_valid_i),
      .rsp_last_i     (bus_rsp_last_i)
  );

`ifndef SYNTHESIS
  // Simulation-only performance event counters (issue #56,
  // docs/PERFORMANCE.md): passive, never read by synthesis.
`ifdef SLOP_INORDER
`include "slop_perf.svh"
`else
`include "slop_perf_ooo.svh"
  // Something retires at least every 100,000 cycles. Those in which memory makes
  // us wait do not count: a second-level cache of 1 MiB that is switched off
  // writes its lines back first, and that takes longer.
  int unsigned chk_quiet_q;       // cycles without a commit
  logic [2:0]  chk_owed_q;        // so many requests memory has not answered yet
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      chk_quiet_q <= 0;
      chk_owed_q  <= 3'd0;
    end else begin
      chk_owed_q <= chk_owed_q + 3'(bus_req_valid_o && bus_req_ready_i && (!bus_req_write_o || (bus_req_len_o == 8'd0)))
                               - 3'(bus_rsp_valid_i && bus_rsp_last_i);
      if (u_core.commit[0].valid) chk_quiet_q <= 0;
      else if ((chk_owed_q == 3'd0) && !(bus_req_valid_o && !bus_req_ready_i)) chk_quiet_q <= chk_quiet_q + 1;
      if (chk_quiet_q == 100_000) $error("slop_cpu: nothing has retired for 100,000 cycles");
    end
`endif
`endif
endmodule
`default_nettype wire
