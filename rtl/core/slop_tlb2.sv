// Second level of the TLB (#177): SETS sets of 4 pages in block RAM, behind
// the 32 entries of slop_mmu. The MMU looks here before it walks the page
// tables, and copies what it finds into its own entries, which check every
// access as before. docs/CORE.md, "Second-level TLB".
//
// A lookup reads one set for each page size, because the set of a large page
// comes from other bits of the address:
//
//   cycle   0          1          2          3           4
//           4 KiB set
//           is read    compare    select
//                      2 MiB set  compare    select
//                                 64 KiB set compare    select
//
// So a 4 KiB page is there in cycle 2, and a miss is known in cycle 4. 1 GiB
// pages stay in the 32 entries alone. An entry is a leaf PTE as the walker
// would use it, so A is always 1. One without D does not help a store: it is
// dropped, and the walker sets the bit in memory and brings the page back.
//
// SFENCE.VMA with an address clears the three sets in which that address
// can be. Any other one clears all sets, one in each cycle. The core does not
// wait for that: until it is done nothing is found and nothing comes in. A
// reset does the same.
`default_nettype none
module slop_tlb2 #(
    parameter int unsigned SETS = 512   // a power of two
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    // A lookup starts for look_vpn_i. From the next cycle on vpn_i, asid_i and
    // write_i say what it is for, until its answer, or until the end of the
    // walk that follows a miss.
    input  wire         look_i,
    /* verilator lint_off UNUSEDSIGNAL */  // only the set is needed so early
    input  wire  [26:0] look_vpn_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        busy_o,         // not now: a set is being written
    input  wire  [26:0] vpn_i,
    input  wire  [15:0] asid_i,
    input  wire         write_i,
    output logic        done_o,
    output logic        hit_o,
    output logic [63:0] pte_o,
    output logic [1:0]  level_o,
    input  wire         stop_i,         // the lookup or walk ends without a result
    // The walk has found the page.
    input  wire         put_i,
    /* verilator lint_off UNUSEDSIGNAL */  // V, A and the software bits
    input  wire  [63:0] put_pte_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire  [1:0]  put_level_i,
    // SFENCE.VMA, for all addresses or for one
    input  wire         flush_i,
    input  wire         flush_one_i,
    input  wire  [26:0] flush_vpn_i
);
  localparam int unsigned IW = $clog2(SETS);
  typedef logic [IW-1:0] set_t;
  typedef enum logic [1:0] {P4K, P2M, P64K} size_e;
  typedef struct packed {
    logic             valid;
    size_e            size;
    logic [26-IW:0]   tag;              // the page's number above the set
    logic [15:0]      asid;
    logic [43:0]      ppn;
    logic             d, g, u, x, w, r;
  } entry_t;

  // Number of a page of this size: its low bits pick the set.
  function automatic logic [26:0] number(input logic [26:0] vpn, input size_e size);
    return (size == P2M)  ? {9'd0, vpn[26:9]} :
           (size == P64K) ? {4'd0, vpn[26:4]} : vpn;
  endfunction

  // ------------------------------------------------------------
  // Lookup
  // ------------------------------------------------------------
  logic [2:0]  step_q;                  // cycle of the lookup, 0: none
  logic        on_q;                    // it started with no sweep going on
  logic        sweep_q;                 // all sets are being cleared
  size_e       read_size, size, size_q;
  logic [26:0] read_page;
  set_t        read_set, page_set_q;
  entry_t [3:0] out_q;
  logic [3:0]  kind_q, tag_q, space_q, writable_q;
  logic [3:0]  match, fits, sel, empty;
  entry_t      found;
  assign read_set = (step_q == 3'd1) ? set_t'(number(vpn_i, P2M)) :
                    (step_q == 3'd2) ? set_t'(number(vpn_i, P64K)) : set_t'(look_vpn_i);
  assign read_size = (step_q == 3'd3) ? P64K : (step_q == 3'd2) ? P2M : P4K;
  assign read_page = number(vpn_i, read_size);
  always_ff @(posedge clk_i) begin
    size_q <= read_size;
    page_set_q <= set_t'(read_page);
  end
  assign size = size_q;
  for (genvar w = 0; w < 4; w++) begin : g_match
    // Check step_q here. A stop or a hit kills younger RAM reads already in flight.
    assign match[w] = (step_q >= 3'd2) && kind_q[w] && tag_q[w] && space_q[w];
    assign fits[w] = match[w] && writable_q[w];
    assign empty[w] = !out_q[w].valid;
  end
  // Two can fit only if software calls a page global in one address space
  // and not in another. Then either is right, but not a mixture.
  // (Not with "+": Yosys would take a carry chain for it.)
  assign sel = fits & ~{fits[2] || fits[1] || fits[0], fits[1] || fits[0], fits[0], 1'b0};
  always_comb begin
    found = '0;
    for (int w = 0; w < 4; w++) found |= out_q[w] & {$bits(entry_t){sel[w]}};
  end
  assign hit_o = |fits;
  assign done_o = hit_o || (step_q == 3'd4) || ((step_q != 3'd0) && !on_q);
  assign level_o = (size == P2M) ? 2'd1 : 2'd0;
  assign pte_o = {size == P64K, 9'd0, found.ppn, 2'd0,
                  found.d, 1'b1, found.g, found.u, found.x, found.w, found.r, 1'b1};
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      step_q <= 3'd0;
      on_q <= 1'b0;
    end else begin
      if (look_i) on_q <= !sweep_q;
      if (stop_i || done_o)         step_q <= 3'd0;
      else if (look_i)              step_q <= 3'd1;
      else if (step_q != 3'd0)      step_q <= step_q + 3'd1;
    end
  end

  // Where a page of each size would go: an empty way, or else the next one.
  logic [1:0] next_q;
  logic [2:0][1:0] way_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      next_q <= 2'd0;
      way_q <= '0;
    end else begin
      if (put_i) next_q <= next_q + 2'd1;
      if (step_q >= 3'd2)
        way_q[size] <= empty[0] ? 2'd0 : empty[1] ? 2'd1 : empty[2] ? 2'd2 :
                       empty[3] ? 2'd3 : next_q;
    end
  end

  // ------------------------------------------------------------
  // Writes, all from registers
  // ------------------------------------------------------------
  logic [3:0]  we_q;                    // these ways of set_q get entry_q
  set_t        set_q;
  entry_t      entry_q;
  logic [1:0]  clear_q;                 // SFENCE.VMA for one address: sizes left
  logic [26:0] clear_vpn_q;
  size_e       put_size;
  logic [26:0] put_no;
  assign put_size = put_pte_i[63] ? P64K : (put_level_i == 2'd1) ? P2M : P4K;
  assign put_no = number(vpn_i, put_size);
  assign busy_o = (we_q != 4'd0) && !sweep_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sweep_q <= 1'b1;
      we_q <= '1;
      set_q <= '0;
      entry_q <= '0;
      clear_q <= 2'd0;
      clear_vpn_q <= '0;
    end else begin
      we_q <= 4'd0;
      entry_q <= '{valid: 1'b0, size: put_size, tag: put_no[26:IW], asid: asid_i,
                   ppn: put_pte_i[53:10], d: put_pte_i[7], g: put_pte_i[5], u: put_pte_i[4],
                   x: put_pte_i[3], w: put_pte_i[2], r: put_pte_i[1]};
      if (sweep_q) begin
        set_q <= set_q + set_t'(1);
        we_q <= (set_q == '1) ? 4'd0 : '1;
        sweep_q <= (set_q != '1);
      end else if (flush_i && (!flush_one_i || (clear_q != 2'd0))) begin
        // (One address right after another: everything goes.)
        sweep_q <= 1'b1;
        we_q <= '1;
        set_q <= '0;
        clear_q <= 2'd0;
      end else if (flush_i || (clear_q != 2'd0)) begin
        we_q <= '1;
        set_q <= flush_i ? set_t'(flush_vpn_i) :
                 set_t'(number(clear_vpn_q, (clear_q == 2'd2) ? P2M : P64K));
        clear_q <= flush_i ? 2'd2 : clear_q - 2'd1;
        if (flush_i) clear_vpn_q <= flush_vpn_i;
      end else if (put_i) begin
        // A 1 GiB page stays out.
        we_q <= (put_level_i != 2'd2) ? 4'd1 << way_q[put_size] : 4'd0;
        set_q <= set_t'(put_no);
        entry_q.valid <= 1'b1;
      end else if ((|match) && !hit_o) begin
        we_q <= match;
        set_q <= page_set_q;
      end
    end
  end

  // ------------------------------------------------------------
  // Compare each set during the existing RAM output stage. In cycle 1
  // the MMU already holds the VPN, ASID and access type for this lookup.
  // Register the comparisons separately alongside the PTE so neither
  // wide equality is on the first-level TLB's write-enable path.
  // ------------------------------------------------------------
  for (genvar w = 0; w < 4; w++) begin : g_way
    (* ram_style = "block" *) logic [$bits(entry_t)-1:0] ram [SETS];
    entry_t read_q;
    always_ff @(posedge clk_i) begin
      if (we_q[w]) ram[set_q] <= entry_q;
      read_q <= ram[read_set];
      out_q[w] <= read_q;
      kind_q[w] <= on_q && read_q.valid && (read_q.size == read_size);
      tag_q[w] <= read_q.tag == read_page[26:IW];
      space_q[w] <= read_q.g || (read_q.asid == asid_i);
      writable_q[w] <= read_q.d || !write_i;
    end
  end

`ifndef SYNTHESIS
  always @(posedge clk_i or negedge rst_ni) if (rst_ni) begin
    if ((step_q >= 3'd2) && (size_q != ((step_q == 3'd4) ? P64K : (step_q == 3'd3) ? P2M : P4K)))
      $error("slop_tlb2: size_q is not the size of this cycle");
    if (look_i && (busy_o || (step_q != 3'd0)))
      $error("slop_tlb2: a lookup starts while a set is written or another one runs");
    if (put_i && ((clear_q != 2'd0) || (step_q != 3'd0) || flush_i))
      $error("slop_tlb2: a page comes in without a lookup that missed");
    if (flush_i && !stop_i)
      $error("slop_tlb2: SFENCE.VMA lets a lookup or walk go on");
  end
`endif
endmodule
`default_nettype wire
