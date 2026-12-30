// Slopcore memory bus ("mbus", protocol in rtl/core/slop_cpu.sv) to
// AXI4 master bridge (issue #52, FPGA F1). Serves the SoC's
// external RAM port (slop_soc_top mem_*) from an AXI4 slave such
// as the AWS F2 Shell DDR4 interface.
//
// Transaction mapping (a single ID, AXI_ID):
//   mbus read, len = 0   -> AR, ARLEN 0, ARSIZE 3 (8 bytes) at the
//                           8-byte-aligned address; the response
//                           beat is the addressed 64-bit lane.
//   mbus read, len = 7   -> AR INCR burst, ARSIZE = log2(DATA_W/8),
//                           ARLEN = 8/RATIO - 1; every wide R
//                           beat is returned as RATIO 64-bit mbus
//                           beats, lowest lane first.
//   mbus write, len = 0  -> AW (AWLEN 0, size 3) + one W beat with
//                           req_be on the addressed lane, then B
//                           -> one ack beat.
//   mbus write, len = 7  -> AW INCR burst as for reads; the 8
//                           request beats (each with its own beat
//                           address) are packed RATIO per W beat,
//                           WLAST on the last; no answer.
// RATIO = AXI_DATA_W/64. Bursts are the L1 line refills/write-
// backs (64-byte lines, line-aligned, 8 beats), so for
// AXI_DATA_W up to 512 they are a whole number of wide beats from
// a DATA_W-aligned address: 64 -> 8 beats, 128 -> 4, 256 -> 2,
// 512 -> 1 (the F2 Shell DDR4 width). Simulation checks flag any
// other burst.
//
// Open writes (#178): the next request does not wait for the B of a line, so
// up to OPEN writes may be on their way to memory. AXI keeps the order of
// writes with the same ID, but not that of a write and a read. So a
// read of a line with an open write waits (ARVALID stays low) until
// the B of the last such write is here; a single-beat read waits for
// all writes that were open when it came. Only bits 17:6 of the
// addresses are compared: another line with the same bits costs time,
// nothing else. A single-beat write is acked after its own B.
//
// Open reads: up to OPEN line reads may be on their way, too. The next
// one is taken as soon as the AR of the one before has left; the answers
// come in the order of the requests, without a gap if the slave has the
// data. A written line may come meanwhile. If it is for a line that is being
// read, that read may give old or new words. A single beat comes only when no
// answer is owed, as the bus promises.
//
// Address map: requests in the RAM window [MEM_BASE, MEM_BASE +
// MEM_SIZE) go to AXI address AXI_BASE + (addr - MEM_BASE), truncated
// to AXI_ADDR_W (no aliasing). With the defaults the SoC RAM window
// 0x8000_0000 + 128 MiB lands at AXI offset 0 (simulation builds); the
// F2 build sets MEM_SIZE = 80 GiB: DDR4 at AXI 0x0 and HBM at AXI
// 0x10_0000_0000 (docs/LINUX_PLATFORM.md). A request outside the
// window is not sent to AXI: a read returns zero beats, a write is
// dropped, both are answered like any other and recorded as an
// error (the mbus has no error response). The zeros of a read wait until
// the reads before it are answered, and nothing is taken meanwhile.
//
// Errors (issue #62): AXI error responses (xRESP != OKAY), responses
// with an unexpected ID and out-of-window requests set the sticky
// err_o and count in err_count_o; the first one since the last
// err_clr_i pulse (or reset) is captured: err_addr_o = SoC address of
// the transaction, err_info_o = {valid, write, out_of_window,
// id_mismatch, xRESP[1:0], 2'b0, req_len[7:0], response ID[15:0]}.
// The answer still comes. The error of a written line comes long
// after its last beat. Of several errors in one cycle that of the B is
// captured, else that of the request.
//
// Handshakes: no combinational path from the AXI slave to the mbus or
// back; every AXI output is a flop, ARVALID one LUT behind flops.
// BREADY is always high, RREADY whenever a beat can be taken (it drops
// only while a wide beat is being unpacked). req_ready is high in idle
// if OPEN - 1 or fewer reads or writes are open and the AR, or AW and W, of
// the one before have left; during a write burst whenever the W holding
// register is free (64-bit AXI: one beat every two cycles).
// AW and W are offered independently (AXI forbids a slave from
// waiting for W before AW and vice versa is allowed, so no
// deadlock).
//
// quiesce_i: stop accepting new mbus requests (the transaction in
// progress completes); idle_o is high when none is in progress and
// memory has every write, so no AXI response is still to come.
// The FPGA top uses this to put the SoC in reset only between
// transactions, so the AXI side never sees a torn burst, and the host
// reads memory only after that.
`default_nettype none
module slop_mbus_axi4 #(
    parameter int unsigned AXI_ID_W   = 16,
    parameter int unsigned AXI_ADDR_W = 64,
    parameter int unsigned AXI_DATA_W = 64,   // 64, 128, 256 or 512
    parameter logic [AXI_ID_W-1:0] AXI_ID = '0,
    parameter logic [63:0] MEM_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] MEM_SIZE = 64'h0000_0000_0800_0000,
    parameter logic [63:0] AXI_BASE = 64'h0
) (
    input  wire                    clk_i,
    input  wire                    rst_ni,
    input  wire                    quiesce_i,
    output logic                   idle_o,
    // Error status (sticky until err_clr_i).
    input  wire                    err_clr_i,
    output logic                   err_o,
    output logic [63:0]            err_addr_o,
    output logic [31:0]            err_info_o,
    output logic [31:0]            err_count_o,
    // mbus slave (from slop_soc_top mem_*)
    input  wire                    req_valid_i,
    output logic                   req_ready_o,
    input  wire [63:0]             req_addr_i,
    input  wire                    req_write_i,
    input  wire [7:0]              req_len_i,
    input  wire [63:0]             req_wdata_i,
    input  wire [7:0]              req_be_i,
    input  wire                    req_last_i,
    input  wire                    req_inst_i,
    output logic                   rsp_valid_o,
    output logic [63:0]            rsp_rdata_o,
    output logic                   rsp_last_o,
    // AXI4 master: write address
    output logic [AXI_ID_W-1:0]    m_axi_awid,
    output logic [AXI_ADDR_W-1:0]  m_axi_awaddr,
    output logic [7:0]             m_axi_awlen,
    output logic [2:0]             m_axi_awsize,
    output logic [1:0]             m_axi_awburst,
    output logic                   m_axi_awlock,
    output logic [3:0]             m_axi_awcache,
    output logic [2:0]             m_axi_awprot,
    output logic [3:0]             m_axi_awqos,
    output logic                   m_axi_awvalid,
    input  wire                    m_axi_awready,
    // write data
    output logic [AXI_DATA_W-1:0]  m_axi_wdata,
    output logic [AXI_DATA_W/8-1:0] m_axi_wstrb,
    output logic                   m_axi_wlast,
    output logic                   m_axi_wvalid,
    input  wire                    m_axi_wready,
    // write response
    input  wire [AXI_ID_W-1:0]     m_axi_bid,
    input  wire [1:0]              m_axi_bresp,
    input  wire                    m_axi_bvalid,
    output logic                   m_axi_bready,
    // read address
    output logic [AXI_ID_W-1:0]    m_axi_arid,
    output logic [AXI_ADDR_W-1:0]  m_axi_araddr,
    output logic [7:0]             m_axi_arlen,
    output logic [2:0]             m_axi_arsize,
    output logic [1:0]             m_axi_arburst,
    output logic                   m_axi_arlock,
    output logic [3:0]             m_axi_arcache,
    output logic [2:0]             m_axi_arprot,
    output logic [3:0]             m_axi_arqos,
    output logic                   m_axi_arvalid,
    input  wire                    m_axi_arready,
    // read data
    input  wire [AXI_ID_W-1:0]     m_axi_rid,
    input  wire [AXI_DATA_W-1:0]   m_axi_rdata,
    input  wire [1:0]              m_axi_rresp,
    input  wire                    m_axi_rlast,
    input  wire                    m_axi_rvalid,
    output logic                   m_axi_rready
);
  localparam int unsigned RATIO = AXI_DATA_W / 64;
  localparam int unsigned RSH = $clog2(RATIO);          // log2(RATIO)
  localparam int unsigned LB = $clog2(AXI_DATA_W / 8);  // byte-offset bits
  localparam int unsigned LANE_W = (RATIO > 1) ? RSH : 1;
  localparam logic [2:0] SIZE_WIDE = 3'(LB);
  localparam logic [2:0] SIZE_NARROW = 3'd3;
  localparam logic [7:0] LINE_LEN = 8'(8 / RATIO - 1);
  localparam int unsigned DW = AXI_DATA_W;
  localparam int unsigned SW = AXI_DATA_W / 8;

  // S_ORD / S_OWR: an out-of-window read / write served locally. Reads of
  // the window need no state of their own.
  typedef enum logic [2:0] {S_IDLE, S_WR, S_WB, S_ORD, S_OWR} state_e;
  state_e st_q;

  // Request decode.
  logic        req_fire, req_first, req_line, req_inwin;
  logic [63:0] req_off;
  logic [AXI_ADDR_W-1:0] req_axaddr;
  logic [LANE_W-1:0] req_lane;

  assign req_fire = req_valid_i && req_ready_o;
  assign req_first = st_q == S_IDLE;
  assign req_line = (req_len_i != 8'd0);
  // Two compares with constants: a subtraction here would be in the way of
  // everything that a request starts.
  localparam logic [64:0] MEM_END = {1'b0, MEM_BASE} + {1'b0, MEM_SIZE};
  assign req_inwin = (req_addr_i >= MEM_BASE) && ({1'b0, req_addr_i} < MEM_END);
  assign req_off = AXI_BASE + (req_addr_i - MEM_BASE);
  assign req_axaddr = AXI_ADDR_W'({req_off[63:3], 3'd0});
  // 64-bit lane of the beat address within a wide AXI beat.
  if (RATIO > 1) begin : g_lane
    assign req_lane = req_addr_i[LB-1:3];
  end else begin : g_lane1
    assign req_lane = 1'b0;
  end

  // AXI address channels.
  logic                  arvalid_q, awvalid_q;
  logic [AXI_ADDR_W-1:0] araddr_q, awaddr_q;
  logic                  rd_line_q, wr_line_q;
  logic                  inst_q;
  // Each lane gathers its word in the W holding register itself.
  logic          wvalid_q, wlast_q;
  logic [DW-1:0] gdata_q;
  logic [SW-1:0] gstrb_q;
  logic [RATIO-1:0] filled_q;
  logic          w_complete;
  // Read unpacking.
  logic [LANE_W-1:0] rd_lane_q;
  logic [DW-1:0]     rbuf_q;    // 0 behind the last piece
  logic [RSH:0]      rcnt_q;    // 64-bit pieces left in rbuf_q
  logic              here_q;    // more than 0
  logic              rlast_q;   // rbuf_q holds the RLAST beat
  logic              ack_q;
  // Out-of-window read beats still to return, and they do now.
  logic [3:0]        ocnt_q;
  logic              zeros_q;

  // Writes that are taken and whose B has not come, a ring in the order of
  // the requests. The B of the oldest one comes first.
  localparam int unsigned OPEN = 4;
  localparam int unsigned OPEN_W = $clog2(OPEN);
  typedef logic [OPEN_W-1:0] place_t;
  logic [OPEN-1:0]       open_q;
  place_t                put_q, oldest_q;    // the next one goes here; the oldest one
  logic [OPEN-1:0][11:0] open_line_q;        // bits 17:6 of its address
  // Line reads that are taken and whose last R beat has not come, a ring,
  // too, or one single beat.
  logic [OPEN_W:0]       reads_q;            // how many
  place_t                rd_put_q, rd_oldest_q;
  logic                  answering, drained; // of the reads of the window, some beats are to come;
                                             // none after this cycle
  assign answering = (reads_q != '0) || here_q;
  assign drained = (reads_q == '0) && (!here_q || (rcnt_q == (RSH + 1)'(1)));
  // The read in araddr_q waits for these. A write that comes later is not
  // among them, so none is ever added.
  logic [OPEN-1:0]       wait_q, near;
  logic                  b_fire;
  logic [OPEN-1:0]       left;               // open, and its B does not come now
  assign b_fire = m_axi_bvalid && m_axi_bready && open_q[oldest_q];
  always_comb begin
    for (int unsigned i = 0; i < OPEN; i++) begin
      left[i] = open_q[i] && !(b_fire && (oldest_q == place_t'(i)));
      near[i] = left[i] && (!req_line || (open_line_q[i] == req_addr_i[17:6]));
    end
  end

  // For the error report: address and length of each open write (upper half
  // 0) and read (1), and of the last request.
  (* ram_style = "distributed" *) logic [64:0] txn_ram [2*OPEN];
  logic [64:0]  b_txn, txn;                  // of the oldest write; of the last request or the oldest read

  logic r_fire;
  logic [OPEN_W:0] reads_left;               // of reads_q, without the one whose last beat is here
  assign r_fire = m_axi_rvalid && m_axi_rready;
  assign reads_left = reads_q - (OPEN_W + 1)'(r_fire && m_axi_rlast);

  always_comb begin
    req_ready_o = ((st_q == S_IDLE) && !quiesce_i &&
                   !(req_write_i ? (&open_q) || awvalid_q || wvalid_q :
                                   reads_q[OPEN_W] || arvalid_q)) ||
                  ((st_q == S_WR) && !wvalid_q) || (st_q == S_OWR);
    idle_o = (st_q == S_IDLE) && !ack_q && (open_q == '0) && !answering;
    rsp_valid_o = here_q || ack_q || zeros_q;
    rsp_rdata_o = rbuf_q[63:0];
    rsp_last_o = ack_q || ((rcnt_q == (RSH + 1)'(1)) && rlast_q) ||
                 (zeros_q && (ocnt_q == 4'd1));
    // A wide W beat is complete on a single-beat write, on the
    // top lane, or on the last beat of the burst.
    w_complete = (req_lane == LANE_W'(RATIO - 1)) || req_last_i;
  end

  // Error events: an out-of-window request (one cycle after its first
  // beat), or a B / R beat with an error response or a foreign ID.
  logic        out_q, out_write_q;
  logic        b_bad, r_bad, ev;
  logic [31:0] ev_info;
  logic        err_q;
  logic [63:0] cap_addr_q;
  logic [31:0] cap_info_q, err_cnt_q;
  logic [32:0] err_cnt;
  assign b_bad = b_fire && (m_axi_bresp != 2'b00 || m_axi_bid != AXI_ID);
  assign r_bad = r_fire && (m_axi_rresp != 2'b00 || m_axi_rid != AXI_ID);
  assign ev = b_bad || r_bad || out_q;
  assign b_txn = txn_ram[{1'b0, oldest_q}];
  assign txn = txn_ram[!out_q ? {1'b1, rd_oldest_q} : out_write_q ? {1'b0, put_q} : {1'b1, rd_put_q}];
  always_comb begin
    if (b_bad) begin
      ev_info = {1'b1, 1'b1, 1'b0, m_axi_bid != AXI_ID, m_axi_bresp, 2'b00,
                 {8{1'b0}}, 16'(m_axi_bid)};
    end else if (out_q) begin
      ev_info = {1'b1, out_write_q, 1'b1, 1'b0, 2'b11, 2'b00, 8'd0, 16'd0};
    end else begin
      ev_info = {1'b1, 1'b0, 1'b0, m_axi_rid != AXI_ID, m_axi_rresp, 2'b00,
                 8'd0, 16'(m_axi_rid)};
    end
    ev_info[23:16] = (b_bad ? b_txn[64] : txn[64]) ? 8'd7 : 8'd0;
    err_cnt = {1'b0, err_clr_i ? 32'd0 : err_cnt_q} + 33'(b_bad) + 33'(r_bad) + 33'(out_q);
    err_o = err_q;
    err_addr_o = cap_addr_q;
    err_info_o = cap_info_q;
    err_count_o = err_cnt_q;
  end

  // AXI outputs.
  always_comb begin
    m_axi_awid = AXI_ID;
    m_axi_awaddr = awaddr_q;
    m_axi_awlen = wr_line_q ? LINE_LEN : 8'd0;
    m_axi_awsize = wr_line_q ? SIZE_WIDE : SIZE_NARROW;
    m_axi_awburst = 2'b01;      // INCR
    m_axi_awlock = 1'b0;
    m_axi_awcache = 4'b0011;    // normal, non-cacheable, bufferable
    m_axi_awprot = 3'b000;      // unprivileged, secure, data
    m_axi_awqos = 4'd0;
    m_axi_awvalid = awvalid_q;
    m_axi_wdata = gdata_q;
    m_axi_wstrb = gstrb_q;
    m_axi_wlast = wlast_q;
    m_axi_wvalid = wvalid_q;
    m_axi_bready = 1'b1;
    m_axi_arid = AXI_ID;
    m_axi_araddr = araddr_q;
    m_axi_arlen = rd_line_q ? LINE_LEN : 8'd0;
    m_axi_arsize = rd_line_q ? SIZE_WIDE : SIZE_NARROW;
    m_axi_arburst = 2'b01;
    m_axi_arlock = 1'b0;
    m_axi_arcache = 4'b0011;
    m_axi_arprot = {inst_q, 2'b00};
    m_axi_arqos = 4'd0;
    m_axi_arvalid = arvalid_q && (wait_q == '0);
    m_axi_rready = (reads_q != '0) &&
                   ((rcnt_q == '0) || (rcnt_q == (RSH + 1)'(1)));
  end

  // A free place is written in every idle cycle, so nothing waits for
  // req_valid_i.
  always_ff @(posedge clk_i) begin
    if ((st_q == S_IDLE) && req_ready_o) txn_ram[{!req_write_i, req_write_i ? put_q : rd_put_q}] <= {req_line, req_addr_i};
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= S_IDLE;
      arvalid_q <= 1'b0;
      awvalid_q <= 1'b0;
      araddr_q <= '0;
      awaddr_q <= '0;
      rd_line_q <= 1'b0;
      wr_line_q <= 1'b0;
      inst_q <= 1'b0;
      wvalid_q <= 1'b0;
      wlast_q <= 1'b0;
      filled_q <= '0;
      gdata_q <= '0;
      gstrb_q <= '0;
      rd_lane_q <= '0;
      rbuf_q <= '0;
      rcnt_q <= '0;
      rlast_q <= 1'b0;
      ack_q <= 1'b0;
      here_q <= 1'b0;
      ocnt_q <= 4'd0;
      zeros_q <= 1'b0;
      open_q <= '0;
      put_q <= '0;
      oldest_q <= '0;
      open_line_q <= '0;
      wait_q <= '0;
      reads_q <= '0;
      rd_put_q <= '0;
      rd_oldest_q <= '0;
      out_q <= 1'b0;
      out_write_q <= 1'b0;
      err_q <= 1'b0;
      cap_addr_q <= 64'd0;
      cap_info_q <= 32'd0;
      err_cnt_q <= 32'd0;
    end else begin
      ack_q <= 1'b0;
      // Error status: a clear, then this cycle's events (an event in
      // the clearing cycle is kept).
      out_q <= req_fire && req_first && !req_inwin;
      out_write_q <= req_write_i;
      err_cnt_q <= err_cnt[32] ? 32'hFFFF_FFFF : err_cnt[31:0];
      if (err_clr_i) begin
        err_q <= 1'b0;
        cap_info_q <= 32'd0;
      end
      if (ev) begin
        err_q <= 1'b1;
        if (!err_q || err_clr_i) begin
          cap_addr_q <= b_bad ? b_txn[63:0] : txn[63:0];
          cap_info_q <= ev_info;
        end
      end
      if (m_axi_arvalid && m_axi_arready) arvalid_q <= 1'b0;
      if (m_axi_awvalid && m_axi_awready) awvalid_q <= 1'b0;
      if (m_axi_wvalid && m_axi_wready) wvalid_q <= 1'b0;
      open_q <= left;
      reads_q <= reads_left;
      if (b_fire) oldest_q <= oldest_q + 1'b1;
      wait_q <= wait_q & left;

      // Sample free lanes without waiting for request acceptance. Only
      // an accepted word locks its lane. A narrow write needs zeros in
      // the other lanes. WVALID holds the entire beat through stalls,
      // and req_ready_o prevents another write while WVALID is high.
      for (int unsigned i = 0; i < RATIO; i++) begin
        if (!wvalid_q && !filled_q[i]) begin
          gdata_q[64*i +: 64] <= (req_lane == LANE_W'(i)) ? req_wdata_i : '0;
          gstrb_q[8*i +: 8] <= (req_lane == LANE_W'(i)) ? req_be_i : '0;
        end
      end

      // Request beats (IDLE: first beat of any request; WR: the
      // remaining beats of a written line).
      if (req_fire && req_first) begin
        if (req_write_i) begin
          awaddr_q <= req_axaddr;
          wr_line_q <= req_line;
          open_line_q[put_q] <= req_addr_i[17:6];
        end else begin
          araddr_q <= req_axaddr;
          rd_line_q <= req_line;
          rd_lane_q <= req_lane;
          inst_q <= req_inst_i;
          wait_q <= near;
        end
      end
      if (req_fire && (st_q == S_OWR || (req_first && !req_inwin))) begin
        // Out of the RAM window: no AXI transaction.
        if (req_write_i) begin
          ack_q <= !req_line;
          st_q <= req_last_i ? S_IDLE : S_OWR;
        end else begin
          ocnt_q <= req_line ? 4'd8 : 4'd1;
          st_q <= S_ORD;
        end
      end else if (req_fire && !req_write_i) begin
        arvalid_q <= 1'b1;
        rd_put_q <= rd_put_q + 1'b1;
        reads_q <= reads_left + 1'b1;
      end else if (req_fire) begin
        if (req_first) awvalid_q <= 1'b1;
        if (w_complete) begin
          wvalid_q <= 1'b1;
          wlast_q <= req_last_i;
          filled_q <= '0;
        end else begin
          filled_q[req_lane] <= 1'b1;
        end
        st_q <= S_WR;
        if (req_last_i) begin
          open_q[put_q] <= 1'b1;
          put_q <= put_q + 1'b1;
          // A single beat waits for its B, a line gets no answer.
          st_q <= req_first ? S_WB : S_IDLE;
        end
      end

      // The single beat is the youngest write: its B is the last one.
      if (st_q == S_WB && open_q == '0) begin
        ack_q <= 1'b1;
        st_q <= S_IDLE;
      end
      // Out-of-window read: zero beats, one per cycle, behind the reads
      // before it.
      zeros_q <= drained && ((st_q == S_ORD) ? !(zeros_q && (ocnt_q == 4'd1)) :
                                               req_fire && req_first && !req_write_i && !req_inwin);
      if (zeros_q) begin
        ocnt_q <= ocnt_q - 1'b1;
        if (ocnt_q == 4'd1) st_q <= S_IDLE;
      end

      // Read data: load a beat when the unpack buffer is empty or
      // on its last piece; otherwise shift out the next piece.
      if (r_fire && m_axi_rlast) rd_oldest_q <= rd_oldest_q + 1'b1;
      here_q <= r_fire || (here_q && (rcnt_q != (RSH + 1)'(1)));
      if (r_fire) begin
        rlast_q <= m_axi_rlast;
        if (rd_line_q) begin
          rbuf_q <= m_axi_rdata;
          rcnt_q <= (RSH + 1)'(RATIO);
        end else begin
          rbuf_q <= DW'(m_axi_rdata[64*rd_lane_q +: 64]);
          rcnt_q <= (RSH + 1)'(1);
        end
      end else if (here_q) begin
        rcnt_q <= rcnt_q - 1'b1;
        rbuf_q <= DW'({64'd0, rbuf_q} >> 64);
      end
    end
  end

`ifndef SYNTHESIS
  // Simulation-only protocol checks on the mbus side (the AXI
  // side is checked by the testbench slave model).
  logic chk_live_q;
  logic [3:0] wbeat_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      chk_live_q <= 1'b0;
      wbeat_q <= 4'd0;
    end else begin
      chk_live_q <= 1'b1;
      if (req_fire && req_write_i) begin
        wbeat_q <= req_last_i ? 4'd0 : wbeat_q + 4'd1;
      end
    end
  end
  // A burst is a line of 64 bytes.
  a_burst_shape: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (req_fire && req_first && req_line) |->
        ((req_len_i == 8'd7) && (req_off[5:0] == '0)))
    else $error("mbus_axi4: burst that is not a 64-byte line");
  // rd_line_q, the kind of the last read, is that of all that are open.
  a_alone: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (req_fire && req_first && answering) |-> (req_line && rd_line_q))
    else $error("mbus_axi4: a single beat before the last answer, or another request beside a single beat");
  // The beats of a written line come in order, the last one with req_last.
  a_wlast: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (req_fire && req_write_i) |->
        (req_last_i == (wbeat_q == (req_line ? 4'd7 : 4'd0))))
    else $error("mbus_axi4: req_last on the wrong write beat");
  a_wbeat_addr: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (req_fire && req_write_i && st_q == S_WR) |->
        (req_addr_i[5:3] == wbeat_q[2:0]))
    else $error("mbus_axi4: write burst beat address out of order");
`endif
endmodule
`default_nettype wire
