// Where the loads and stores of the head go, vector elements too (#149,
// docs/OOO_DESIGN.md). Neither the MMU nor the PMP has to be fast for them: a new
// page is asked for from a register, and the answer goes into a register, two
// cycles later than an answer from the table. That has the pages that the PMP allows
// as a whole. It is read in the cycle before the access, which then starts from
// registers. In a page that the PMP splits every access asks.
//   soon_i    in front of every access_i: that comes in the next cycle, with
//             the same va_i and write_i
//   access_i  stays until the head has used ok_o or fault_o
//   empty_i   translation or PMP may be others from now on. Never with access_i
`default_nettype none
module slop_ooo_pages #(
    parameter int unsigned PAGES = 16,  // for loads, and as many for stores
    parameter bit HAS_MMU = 1'b1,
    parameter bit REGISTER_ASK = 1'b0
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         empty_i,
    input  wire  [3:0]  mode_i,         // what decides if a page is allowed: privilege, SUM, MXR
    input  wire         soon_i,
    input  wire         access_i,
    input  wire  [63:0] va_i,
    input  wire         write_i,
    output wire         ok_o,           // translated, and the PMP has its verdict:
    output wire  [63:0] pa_o,
    output wire         allow_o,        // it allows the access at pa_o
    output wire         fault_o,
    output wire         fault_page_o,   // a page fault, not an access fault
    // MMU and PMP
    output wire         ask_o,          // only with access_i: an element that is not aligned has none
    output wire  [63:0] va_o,
    output wire         write_o,
    input  wire         pa_ok_i,        // never with fault_i
    input  wire  [63:12] pa_i,
    input  wire         allow_i,
    input  wire         page_allow_i,   // all of its page
    input  wire         fault_i,
    input  wire         fault_page_i
);
  localparam int unsigned AW = $clog2(PAGES);
  typedef struct packed {
    logic [3:0]      mode;
    logic [63:12+AW] tag;
    logic [43:0]     page;
  } entry_t;
  (* ram_style = "distributed" *) logic [$bits(entry_t)-1:0] ram [2*PAGES];
  logic [2*PAGES-1:0] valid_q;
  logic [AW:0]        at, at_q;         // {write, page}
  entry_t             e;
  // A page is in the table if all parts of its entry match. A vector address can come
  // late, so the parts meet after the register. With the scalar address already in a
  // register, REGISTER_ASK lets the MMU port select start directly from ask_q.
  localparam int unsigned TW = $bits(e.mode) + $bits(e.tag), PW = (TW + 2) / 3;
  logic [TW-1:0]      differ;
  logic [2:0][PW-1:0] part;
  logic [3:0]         same, same_q;
  logic               hit, ask, ask_q, keep_q, known_q, allow_q, fault_q, fault_page_q, high;
  logic [63:0]        va_q;
  logic [55:0]        pa_q;
  assign at = {write_i, va_i[12+:AW]};
  assign at_q = {write_o, va_q[12+:AW]};
  assign e = ram[at];
  assign differ = {e.mode, e.tag} ^ {mode_i, va_i[63:12+AW]};
  assign part = (3*PW)'(differ);
  assign same = {valid_q[at], part[2] == '0, part[1] == '0, part[0] == '0};
  assign hit = &same_q;
  assign ask = ask_q && (REGISTER_ASK || !hit);
  assign ok_o = known_q || hit;
  // In Bare the table still caches PMP decisions, but needs no physical page.
  assign pa_o = HAS_MMU ? {8'd0, pa_q} : va_q;
  assign allow_o = allow_q;
  assign fault_o = fault_q;
  assign fault_page_o = fault_page_q;
  assign ask_o = ask;
  assign va_o = va_q;
  assign high = |pa_i[63:56];           // physical addresses have 56 bits
  logic write_q;
  assign write_o = write_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      valid_q <= '0;
      {ask_q, keep_q, known_q, fault_q, same_q} <= '0;
    end else begin
      keep_q <= 1'b0;
      if (!access_i) begin
        same_q  <= same;
        known_q <= 1'b0;
        fault_q <= 1'b0;
        ask_q   <= soon_i && !(REGISTER_ASK && (&same));
      end else if (ask) begin
        known_q <= pa_ok_i;
        fault_q <= fault_i;
        keep_q  <= pa_ok_i && allow_i && page_allow_i && !high;
        ask_q   <= !pa_ok_i && !fault_i;
      end
      if (keep_q) valid_q[at_q] <= 1'b1;
      if (empty_i) valid_q <= '0;
    end
  always_ff @(posedge clk_i) begin
    if (!access_i) begin
      va_q    <= va_i;
      write_q <= write_i;
      pa_q    <= {e.page, va_i[11:0]};
      allow_q <= 1'b1;
    end else if (ask) begin
      pa_q[55:12]  <= pa_i[55:12];
      allow_q      <= allow_i && !high;
      fault_page_q <= fault_page_i;
    end
    if (keep_q) ram[at_q] <= entry_t'{mode: mode_i, tag: va_q[63:12+AW], page: pa_q[55:12]};
  end

`ifndef SYNTHESIS
  // What this block relies on.
  logic chk_live_q, chk_access_q, chk_soon_q;
  logic [3:0] chk_mode_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) chk_live_q <= 1'b1;
    else if (chk_live_q) begin
      chk_access_q <= access_i;
      chk_soon_q <= soon_i;
      if (access_i && !chk_access_q && !chk_soon_q) $error("slop_ooo_pages: an access that nobody told of");
      chk_mode_q <= mode_i;
      if (access_i && ({va_i, write_i, mode_i} != {va_q, write_q, chk_mode_q})) $error("slop_ooo_pages: the access changes");
      if (access_i && empty_i) $error("slop_ooo_pages: emptied during an access");
      if (ask && access_i && pa_ok_i && fault_i) $error("slop_ooo_pages: a page and a fault");
    end
`endif
endmodule
`default_nettype wire
