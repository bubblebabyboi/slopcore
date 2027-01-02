// Sv39 + Svnapot MMU for the in-house core (issue #18 stage 3b).
//
// One unified 32-entry fully-associative TLB with two
// combinational lookup ports (fetch and data), a second level
// in block RAM behind it (slop_tlb2, #177) and a single
// page-table walker that borrows the core's data-memory port.
// Data misses preempt fetch walks (the MEM instruction is older
// and stalls the whole pipeline); fetch walks yield the port
// to MEM accesses cycle by cycle via walk_grant_i. A walk that
// ends without consuming its PTE read (walk_abandon_o) leaves
// that read's response to the core to drop.
//
// Policies:
// - Translation is on iff satp.MODE == Sv39 and the effective
//   privilege is S or U; otherwise VA passes as PA.
// - Hardware A/D update (Svadu semantics): the walker writes
//   the leaf PTE back with A (and D for stores) set. A TLB hit
//   with A=0 — impossible after a fill — or a store hit with
//   D=0 re-enters the walker to perform the update. The read
//   and the write-back are atomic: from the leaf read to its
//   write-back the walker keeps the data port (walk_lock_o), so
//   no store can reach that PTE in between and be overwritten.
// - SFENCE.VMA flushes all 32 entries (operands ignored; a full
//   flush is always a legal implementation of any SFENCE). The
//   second level drops only what an address in rs1 can be in.
// - Faults are reported as page faults or access faults
//   (PTE-access PMP denial); the core picks the cause code
//   from the access type. The physical-address PMP check on
//   the translated address itself stays in the core.
`default_nettype none
module slop_mmu #(
    // FPGA timing structures (#53, slop_cache_pkg::FPGA_TIMING):
    // one-hot port lookups; registered data translation (the dl_*
    // lookup port below); fetch page register (g_ireg).
    parameter bit FPGA_TIMING = 1'b0,
    // Sets of 4 pages in the second level, 0: there is none.
    parameter int unsigned TLB2_SETS = 0,
    // The OOO cache can report a granted, allowed reply separately from
    // an immediate denial. Other users provide the PMP verdict alone.
    parameter bit PMP_INCLUDES_GRANT = 1'b0
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    input  wire [63:0] satp_i,
    input  wire        sum_i,
    input  wire        mxr_i,
    input  wire        flush_i,        // SFENCE commits: clear TLB + walk
    /* verilator lint_off UNUSEDSIGNAL */  // the page number, for the second level
    input  wire        flush_one_i,    // it names an address,
    input  wire [63:0] flush_va_i,     // this one
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire        abort_i,        // trap, satp or PMP write: kill walk + fault state
    // Fetch lookup (priv = current privilege, access = execute)
    input  wire [63:0] if_va_i,
    input  wire [1:0]  if_priv_i,
    output logic [63:0] if_pa_o,
    output logic       if_ok_o,        // PA usable this cycle
    output logic       if_fault_o,     // definitive fault this cycle
    output logic       if_fault_page_o, // 1 page, 0 access
    input  wire        if_first_i,     // nothing older is left that could send fetch elsewhere
    // Data lookup
    input  wire [63:0] d_va_i,
    input  wire        d_write_i,
    input  wire [1:0]  d_priv_i,
    input  wire        d_valid_i,
    input  wire        d_walk_i,       // if there is no translation, a walk may begin
    input  wire        d_done_i,       // MEM moves on: drop its walk fault
    output logic [63:0] d_pa_o,
    output logic       d_ok_o,
    output logic       d_fault_o,
    output logic       d_fault_page_o,
    // With d_ok_o, what else it needs: SUM, for a page of the user in S mode; MXR,
    // for one that can only be executed. Without them the answer is a fault.
    output logic       d_needs_sum_o,
    output logic       d_needs_mxr_o,
    output logic       d_big_o,        // with d_ok_o: it holds for all 2 MiB around it
    // The access may be on a wrong path, so nothing but the two levels of the TLB may
    // be asked: no page tables, no A and D bits. d_none_o: it is not there, or the
    // second level is busy.
    input  wire        d_look_i,
    // The same as d_valid_i && !d_look_i, but not later than from a register: it decides
    // whether a walk for fetch is given up, and that goes far.
    input  wire        d_must_i,
    output logic       d_none_o,
    // Registered data translation (FPGA_TIMING only, #53). The d_*
    // inputs above stay MEM's access (walk requests, A/D class) and
    // d_valid_i its data_access, but the d_* outputs become a
    // register: the lookup of the dl_* port (EX's access, or MEM's
    // own while it waits for a translation or sequences a vector
    // load/store) captured when dl_ld_i, usable when dl_vld_i was
    // set with it and no TLB or walk-fault update has landed since.
    // dl_mem_i: the access is MEM's own (not EX's).
    // A data walk then starts from that register (miss) instead of
    // the combinational lookup, and a walk end costs a replay cycle.
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [63:0] dl_va_i,
    input  wire        dl_write_i,
    input  wire        dl_mem_i,
    input  wire        dl_ld_i,
    input  wire        dl_vld_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic       tlb2_hit_o,     // event: the second level had the page
    // Event: a page for data that the first level did not have. The second level has it,
    // or a walk reads its first entry. So one that is asked for again counts once.
    output logic       d_miss_o,
    // Walker memory port (muxed onto the core data port)
    output logic       walk_req_o,     // wants the port this cycle
    output logic       walk_abandon_o, // walk ends without its PTE read
    output logic       walk_lock_o,    // A/D read-modify-write: keep the port
    // A walk for fetch that may be for a wrong guess may read only what is cached (#345):
    // reading a device would count. Else the port says walk_later_i in place of a grant, and
    // the walk is given up. Fetch asks again, if it still wants to go there.
    output logic       walk_guess_o,
    input  wire        walk_later_i,
    output logic [63:0] walk_addr_o,
    output logic       walk_we_o,      // A/D writeback (8-byte store)
    output logic [63:0] walk_wdata_o,
    output logic [1:0]  walk_acc_o,    // PMP access class: 0 read, 1 write
    input  wire        walk_grant_i,   // port granted: consume rdata
    input  wire [63:0] walk_rdata_i,
    input  wire        walk_pmp_allow_i
);
  // ------------------------------------------------------------
  // TLB (32 entries, fully associative, round-robin fill)
  // ------------------------------------------------------------
  typedef struct packed {
    logic        valid;
    logic [15:0] asid;    // satp ASID
    logic [26:0] vpn;     // VA[38:12]
    logic [43:0] ppn;     // PA[55:12], 0 where big takes the VA
    logic [2:0]  big;     // the page has at least 1G, 2M, 64K
    logic        r, w, x, u, g, a, d;
  } tlb_entry_t;

  tlb_entry_t tlb_q [0:31];
  logic [4:0]  fill_ptr_q;

  logic        satp_sv39;
  logic [15:0] satp_asid;
  assign satp_sv39 = (satp_i[63:60] == 4'd8);
  assign satp_asid = satp_i[59:44];

  /* verilator lint_off UNUSEDSIGNAL */  // low VA bits pass through PA muxes
  // (Expression form, no early returns: Verilator attributes no
  // coverage to return statements in inlined functions.)
  // Are both page numbers in one page of size big?
  function automatic logic same_page(
      input logic [26:0] a, input logic [26:0] b, input logic [2:0] big);
    same_page = (a[26:18] == b[26:18]) && (big[2] || (a[17:9] == b[17:9])) &&
        (big[1] || (a[8:4] == b[8:4])) && (big[0] || (a[3:0] == b[3:0]));
  endfunction

  function automatic logic entry_match(
      input tlb_entry_t e, input logic [63:0] va, input logic [15:0] asid);
    entry_match = e.valid && (e.g || (e.asid == asid)) && same_page(va[38:12], e.vpn, e.big);
  endfunction

  function automatic logic [63:0] entry_pa(
      input tlb_entry_t e, input logic [63:0] va);
    entry_pa = {8'd0, e.ppn[43:18], e.ppn[17:9] | ({9{e.big[2]}} & va[29:21]),
                e.ppn[8:4] | ({5{e.big[1]}} & va[20:16]), e.ppn[3:0] | ({4{e.big[0]}} & va[15:12]), va[11:0]};
  endfunction

  // Permission of an access against one leaf/TLB entry.
  // acc: 0 read, 1 write, 2 execute.
  function automatic logic perm_ok(
      input tlb_entry_t e, input logic [1:0] priv,
      input logic [1:0] acc, input logic sum, input logic mxr);
    logic u_ok, rwx_ok;
    if (priv == 2'b00)      u_ok = e.u;                 // U needs U=1
    else if (acc == 2'd2)   u_ok = !e.u;                // S fetch: U=0
    else                    u_ok = !e.u || sum;         // S data
    if (acc == 2'd2)        rwx_ok = e.x;
    else if (acc == 2'd1)   rwx_ok = e.w;
    else                    rwx_ok = e.r || (mxr && e.x);
    return u_ok && rwx_ok;
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_off UNUSEDSIGNAL */  // only the VPN slices are inputs
  function automatic logic canonical(input logic [63:0] va);
    return (va[63:39] == {25{va[38]}});
  endfunction

  // Find a matching entry; returns its index (valid bit = bit 5).
  function automatic logic [5:0] find_entry(
      input logic [63:0] va, input logic [15:0] asid);
    find_entry = 6'd0;
    for (int i = 0; i < 32; i++) begin
      if (entry_match(tlb_q[i], va, asid)) begin
        find_entry = {1'b1, 5'(i)};
      end
    end
  endfunction

  // A port lookup: hit, the selected entry, and that entry's
  // verdicts for the access (perm_ok; A, and D for a store). Index
  // form, main's find_entry: the reference the FPGA_TIMING one-hot
  // form is checked against in simulation.
  typedef struct packed {
    logic       hit;
    logic       perm;
    logic       ad_ok;
    tlb_entry_t e;
  } lookup_t;

  function automatic lookup_t lookup_idx(
      input logic [63:0] va, input logic [15:0] asid,
      input logic [1:0] priv, input logic [1:0] acc,
      input logic sum, input logic mxr);
    logic [5:0] f;
    lookup_t    r;
    f = find_entry(va, asid);
    r.hit = f[5];
    r.e = tlb_q[f[4:0]];
    r.perm = perm_ok(r.e, priv, acc, sum, mxr);
    r.ad_ok = r.e.a && ((acc != 2'd1) || r.e.d);
    return r;
  endfunction

  // One-hot form of lookup_idx (FPGA_TIMING, #53), same result on a
  // hit: the match bits, and an AND-OR select of the entry and of
  // per-entry verdicts computed beside the match, instead of a
  // priority encoder feeding a 32:1 entry mux and the verdicts. No
  // two entries match one address: the fill sees to that. Written as
  // vector reductions: an accumulating loop synthesizes back into a
  // chain.
  function automatic lookup_t lookup_1h(
      input logic [63:0] va, input logic [15:0] asid,
      input logic [1:0] priv, input logic [1:0] acc,
      input logic sum, input logic mxr);
    logic [31:0] sel, perm_v, ad_v, col;
    logic [$bits(tlb_entry_t)-1:0] e;
    lookup_t     r;
    for (int i = 0; i < 32; i++) begin
      sel[i] = entry_match(tlb_q[i], va, asid);
      perm_v[i] = perm_ok(tlb_q[i], priv, acc, sum, mxr);
      ad_v[i] = tlb_q[i].a && ((acc != 2'd1) || tlb_q[i].d);
    end
    for (int b = 0; b < $bits(tlb_entry_t); b++) begin
      for (int i = 0; i < 32; i++) col[i] = tlb_q[i][b];
      e[b] = |(sel & col);
    end
    r.hit = |sel;
    r.perm = |(sel & perm_v);
    r.ad_ok = |(sel & ad_v);
    r.e = e;
    return r;
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------------------
  // Lookups
  // ------------------------------------------------------------
  logic        if_trans, d_trans;
  assign if_trans = satp_sv39 && (if_priv_i != 2'b11);
  assign d_trans  = satp_sv39 && (d_priv_i != 2'b11);

  // A port's verdict for one access (FPGA_TIMING; fault gated by
  // valid): main's fetch and data port logic as a function of a
  // lookup and of whether the recorded walk fault is this access's.
  typedef struct packed {
    logic [63:0] pa;
    logic        ok, fault, page;
  } dres_t;

  /* verilator lint_off UNUSEDSIGNAL */  // only the PA fields of .e are read
  function automatic dres_t port_result(
      input logic [63:0] va, input logic valid, input logic wf,
      input logic trans, input lookup_t lk);
    dres_t r;
    // The address does not wait for the verdict: it only counts with ok.
    r.pa = trans ? entry_pa(lk.e, va) : va;
    r.ok = 1'b0;
    r.fault = 1'b0;
    r.page = 1'b1;
    if (!trans) begin
      r.ok = 1'b1;
    end else if (!canonical(va)) begin
      r.fault = valid;
    end else if (wf) begin
      // A recorded walk fault supersedes a stale TLB hit that
      // triggered the re-walk (a store with D=0 whose PTE changed).
      r.fault = valid;
      r.page = wf_page_q;
    end else if (lk.hit) begin
      if (!lk.perm) begin
        r.fault = valid;
      end else if (lk.ad_ok) begin
        r.ok = 1'b1;  // A=0, or a store with D=0, is walked again
      end
    end
    return r;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  logic miss_f, miss_d, must_d;            // must_d: miss_d, and may walk
  logic [1:0]  d_acc;
  assign d_acc = d_write_i ? 2'd1 : 2'd0;

  // ------------------------------------------------------------
  // Page-table walker
  // ------------------------------------------------------------
  // W_LOOK: the second level is looking for the page.
  typedef enum logic [1:0] {W_IDLE, W_READ, W_UPD, W_LOOK} walk_state_e;
  localparam walk_state_e W_FIRST = (TLB2_SETS != 0) ? W_LOOK : W_READ;
  walk_state_e state_q;
  logic        req_is_data_q, req_look_q;        // req_look_q: d_look_i was set
  logic [63:0] req_va_q;
  logic [1:0]  req_acc_q, req_priv_q, level_q;
  logic [15:0] req_asid_q;
  logic [63:0] pte_addr_q, pte_q;

  // Recorded walk fault: the last walk ended in one, and req_* still
  // hold what it was for (the next walk drops the record). It is held
  // until the core consumes it, killed by abort/flush, and reported
  // only for the access it was found for: the same VA and, for a
  // fetch, the same privilege and ASID, because an xRET can go to the
  // very address IF was already fetching (#231).
  logic        wf_valid_q, wf_page_q, wf_if;
  logic        for_if;             // the request is the one that fetch has now
  assign for_if = !req_is_data_q && (req_va_q == if_va_i) &&
                  (req_priv_q == if_priv_i) && (req_asid_q == satp_asid);
  assign wf_if = wf_valid_q && for_if;
  // Nor is a walk certain that is still on its way for a guess that was wrong.
  assign walk_guess_o = !req_is_data_q && !(for_if && if_first_i);

  logic looking;
  assign looking = (TLB2_SETS != 0) && (state_q == W_LOOK);
  assign walk_req_o = (state_q != W_IDLE) && !looking;
  assign walk_addr_o = pte_addr_q;
  assign walk_we_o = (state_q == W_UPD);
  assign walk_acc_o = walk_we_o ? 2'd1 : 2'd0;

  // What the second level says, and when. While MEM uses its translation, no
  // entry changes: its access may be on its way. (A walk has no port then.)
  // So a page for fetch that is found just then does not count, and fetch
  // asks again.
  logic        l2_busy, l2_done, l2_hit, l2_fill;
  assign l2_fill = l2_hit && ((req_is_data_q && !req_look_q) || !(d_must_i && d_ok_o));
  assign tlb2_hit_o = l2_fill;
  assign d_miss_o = req_is_data_q &&
                    (l2_fill || ((state_q == W_READ) && (level_q == 2'd2) && walk_grant_i));
  logic [63:0] l2_pte;
  logic [1:0]  l2_level;

  // The TLB entry of the request for this leaf PTE. A is 1: the walker
  // sets it before a page comes in.
  // (PTE RSW bits [9:8] are software's; the walker ignores them.) The PPN of a 64K
  // page ends in 1000; that of a larger one ends in zeros, or it is a fault.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic tlb_entry_t leaf_entry(input logic [63:0] pte,
                                            input logic [1:0] level);
    leaf_entry = '{valid: 1'b1, asid: req_asid_q, vpn: req_va_q[38:12],
                   ppn: {pte[53:14], pte[13] && !pte[63], pte[12:10]},
                   big: {level == 2'd2, level != 2'd0, (level != 2'd0) || pte[63]},
                   r: pte[1], w: pte[2], x: pte[3], u: pte[4], g: pte[5],
                   a: 1'b1, d: pte[7]};
  endfunction

  // Combinational leaf evaluation of the PTE on the port.
  logic        pte_leaf, pte_fault, pte_needs_upd, leaf_format, leaf_access;
  tlb_entry_t  fill_entry;
  always_comb begin
    logic [63:0] pte;
    pte = walk_rdata_i;
    pte_leaf = pte[1] || pte[3];                       // R or X
    // Check alignment, NAPOT and reserved bits alongside permissions.
    // A permitted access implies R or X: a write without R is illegal.
    leaf_format = pte[0] && (pte[62:54] == '0) &&
                  (!pte[63] || ((level_q == 2'd0) && (pte[13:10] == 4'b1000))) &&
                  ((level_q != 2'd2) || (pte[27:10] == '0)) &&
                  ((level_q != 2'd1) || (pte[18:10] == '0));
    fill_entry = leaf_entry(pte, level_q);
    leaf_access = (pte[1] || !pte[2]) && perm_ok(fill_entry, req_priv_q, req_acc_q, sum_i, mxr_i);
    pte_fault = pte_leaf ? !(leaf_format && leaf_access) :
                !pte[0] || pte[2] || pte[4] || pte[6] || pte[7] ||
                (pte[63:54] != '0) || (level_q == 2'd0);
    pte_needs_upd = !pte[6] || ((req_acc_q == 2'd1) && !pte[7]);
  end
  assign walk_wdata_o = pte_q | (64'd1 << 6) |
                        ((req_acc_q == 2'd1) ? (64'd1 << 7) : 64'd0);

  // Walk abandonment. An older data miss preempts a fetch walk in
  // W_READ, which then does not consume its PTE read. That read may
  // already be on the port, or be issued in this very cycle (a data
  // miss in MEM leaves the port to the walker), and its response
  // would otherwise be taken as the next walk's PTE (issue #73: the
  // preempting data walk took the fetch walk's root entry).
  // walk_abandon_o makes the core drop that response.
  assign walk_abandon_o = (state_q == W_READ) && !req_is_data_q && must_d;

`ifndef SYNTHESIS
  always @(posedge clk_i or negedge rst_ni)
    if (rst_ni && (d_must_i != (d_valid_i && !d_look_i))) $error("slop_mmu: d_must_i differs from d_valid_i and d_look_i");
`endif

  // An access that may only look gets a clear answer: the second level looks for it,
  // or it has the page, or d_none_o.
  logic look_here, starts_d;
  assign look_here = looking && req_is_data_q && (req_va_q[63:12] == d_va_i[63:12]) && (req_acc_q == d_acc);
  assign starts_d = miss_d && !(d_look_i && (TLB2_SETS == 0));
  assign d_none_o = miss_d && d_look_i &&
                    (look_here ? l2_done && !l2_hit
                               : !((state_q == W_IDLE) && !l2_busy && (TLB2_SETS != 0)));

  // A/D update atomicity. A leaf PTE that needs A/D was read in
  // the walker's last port access; MEM going before the write-back
  // could store to that PTE (an older store, under a fetch walk)
  // and then be overwritten by the stale pte_q|A. walk_lock_o
  // gives the walker the port in W_UPD. The port is free when the
  // lock starts (the leaf read just completed), so nothing gets in
  // between.
  assign walk_lock_o = (state_q == W_UPD);

`ifndef SYNTHESIS
  // Simulation checks are armed by the first reset edge (pre-reset
  // state is arbitrary under +verilator+rand+reset+2).
  logic chk_live_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) chk_live_q <= 1'b0;
    else chk_live_q <= 1'b1;
  end
`endif

  // Fetch port. Main: the if_* outputs are the combinational lookup
  // of the fetch VA. FPGA_TIMING (#53) step 7: IF translates from
  // it_q, the last OK translated fetch page and the context it was
  // looked up in (privilege, satp mode and ASID: the TLB's own match
  // key), so fetch_stall, the I$ request and fetch PMP start from a
  // page compare. A fetch outside it waits a cycle while the full
  // lookup is registered in ir_q with its VA and context. On success,
  // ir_q supplies the page until it_q has saved it. A TLB fill keeps
  // this page. SFENCE and aborts invalidate it. A walk end, flush or
  // abort blocks faults and misses from ir_q for one cycle (ichg_q),
  // so a just-filled entry never starts a second walk.
  if (FPGA_TIMING) begin : g_ireg
    logic         ichg_d, ichg_q, it_valid_q, it_hit, ir_live;
    logic         install_q, ir_match, it_match;
    logic [21:0]  ctx, it_ctx_q, ir_ctx_q;
    logic [63:12] it_va_q, it_pa_q;
    logic [63:0]  ir_va_q;
    dres_t        if_res, ir_q;
    /* verilator lint_off UNUSEDSIGNAL */  // only the PA fields of .e are read
    lookup_t      if_lk;
    /* verilator lint_on UNUSEDSIGNAL */
    assign if_lk = lookup_1h(if_va_i, satp_asid, if_priv_i, 2'd2, sum_i, mxr_i);
    assign ctx = {if_priv_i, satp_i[63:60], satp_asid};
    assign if_res = port_result(if_va_i, 1'b1, wf_if, if_trans, if_lk);
    assign ichg_d = flush_i || abort_i || l2_fill ||
                    (walk_req_o && walk_grant_i);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ichg_q <= 1'b0;
        it_valid_q <= 1'b0;
        install_q <= 1'b0;
        it_va_q <= '0;
        it_pa_q <= '0;
        it_ctx_q <= '0;
        ir_q <= '0;
        ir_va_q <= 64'd0;
        ir_ctx_q <= '0;
      end else begin
        ichg_q <= ichg_d;
        // Bare fetches bypass this page, so its PA needs no mode select.
        ir_q <= '{pa: entry_pa(if_lk.e, if_va_i), ok: if_res.ok, fault: if_res.fault, page: if_res.page};
        ir_va_q <= if_va_i;
        ir_ctx_q <= ctx;
        // Only flags need the late lookup. The registered install_q
        // enables the wide page registers on the following edge.
        install_q <= !flush_i && !abort_i && if_trans && if_res.ok;
        it_valid_q <= !flush_i && !abort_i && (it_valid_q || (if_trans && if_res.ok));
        if (install_q) begin
          it_va_q <= ir_va_q[63:12];
          it_pa_q <= ir_q.pa[63:12];
          it_ctx_q <= ir_ctx_q;
        end
      end
    end
    assign ir_match = (ir_va_q[63:12] == if_va_i[63:12]) && (ir_ctx_q == ctx);
    assign it_match = (it_va_q == if_va_i[63:12]) && (it_ctx_q == ctx);
    assign it_hit = it_valid_q && (install_q ? ir_match : it_match);
    assign ir_live = !ichg_q && ir_match && (ir_va_q[11:0] == if_va_i[11:0]);
    // Select in one level of data logic on the way to the fetch PMP.
    assign if_pa_o[63:12] = ({52{!if_trans}} & if_va_i[63:12]) |
                            ({52{if_trans && install_q}} & ir_q.pa[63:12]) |
                            ({52{if_trans && !install_q}} & it_pa_q);
    assign if_pa_o[11:0] = if_va_i[11:0];
    assign if_ok_o = !if_trans || it_hit;
    assign if_fault_o = if_trans && !it_hit && ir_live && ir_q.fault;
    assign if_fault_page_o = ir_q.page;
    assign miss_f = if_trans && !it_hit && ir_live && !ir_q.ok && !ir_q.fault;
`ifndef SYNTHESIS
    // Every cycle: a one-hot hit is an index hit with the same entry
    // and verdicts (the D port's check is in g_dreg). Every cycle IF
    // uses it_q, the full lookup of the fetch VA is a miss or the same
    // page (no SFENCE since), unless it_q was loaded before the last
    // TLB write: a re-walk may have re-read a PTE changed without
    // SFENCE, and either translation is then legal.
    lookup_t if_ref;
    logic    it_old_q;
    assign if_ref = lookup_idx(if_va_i, satp_asid, if_priv_i, 2'd2, sum_i, mxr_i);
    always_ff @(posedge clk_i) begin
      if (ichg_d) it_old_q <= 1'b1;
      else if (if_trans && if_res.ok) it_old_q <= 1'b0;
      if ((if_lk.hit != if_ref.hit) || (if_lk.hit && (if_lk != if_ref)))
        $error("slop_mmu: one-hot TLB lookup differs from find_entry");
      if (chk_live_q && if_trans && it_hit && !it_old_q &&
          (if_res.fault || (if_res.ok && (if_res.pa[63:12] != if_pa_o[63:12]))))
        $error("slop_mmu: fetch page register differs from the I-port lookup");
    end
`endif
  end else begin : g_ireg_off
    always_comb begin
      logic [5:0] f;
      tlb_entry_t e;
      if_pa_o = if_va_i;
      if_ok_o = 1'b0;
      if_fault_o = 1'b0;
      if_fault_page_o = 1'b1;
      f = find_entry(if_va_i, satp_asid);
      e = tlb_q[f[4:0]];
      if (!if_trans) begin
        if_ok_o = 1'b1;
      end else if (!canonical(if_va_i)) begin
        if_fault_o = 1'b1;
      end else if (wf_if) begin
        // A recorded walk fault supersedes a stale TLB hit that
        // triggered the re-walk.
        if_fault_o = 1'b1;
        if_fault_page_o = wf_page_q;
      end else if (f[5]) begin
        if_pa_o = entry_pa(e, if_va_i);
        if (!perm_ok(e, if_priv_i, 2'd2, sum_i, mxr_i)) begin
          if_fault_o = 1'b1;
        end else if (e.a) begin
          if_ok_o = 1'b1;  // A=0 is walked again
        end
      end
    end
    assign miss_f = if_trans && !if_ok_o && !if_fault_o;
  end

  // Data port. Main: the d_* outputs are the combinational lookup of
  // MEM's access. FPGA_TIMING (#53): they are mt_q, the lookup of the
  // dl_* port registered on dl_ld_i, so MEM's PMP check, request and
  // exception logic start from flops. mt_q is live while dl_vld_i was
  // set with it and no update that can change a data lookup (TLB
  // write, flush, abort, data walk fault: chg_q) has landed since its
  // capture; otherwise the core replays MEM's access on the port. A
  // data walk starts from a live miss in mt_q, so a just-filled entry
  // or a just-recorded fault never starts a second walk. A capture of
  // EX's access that matches the recorded walk fault is not valid:
  // main applies the record to MEM's access only while MEM presents
  // its VA, so MEM replays its own lookup then (+1 cycle).
  if (FPGA_TIMING) begin : g_dreg
    logic  dl_wf, chg_d, chg_q, mt_valid_q, mt_live, needs_sum_q, needs_mxr_q, big_q;
    logic [1:0] dl_acc;
    dres_t dl_res, mt_q;
    /* verilator lint_off UNUSEDSIGNAL */  // only the PA fields of .e are read
    lookup_t d_lk;
    /* verilator lint_on UNUSEDSIGNAL */
    assign dl_acc = dl_write_i ? 2'd1 : 2'd0;
    assign d_lk = lookup_1h(dl_va_i, satp_asid, d_priv_i, dl_acc, sum_i, mxr_i);
    assign dl_res = port_result(dl_va_i, 1'b1, dl_wf, d_trans, d_lk);
    assign dl_wf = wf_valid_q && req_is_data_q && (req_va_q == dl_va_i);
    // Every walk fault and every TLB write is on a walker grant, or on a
    // hit in the second level.
    assign chg_d = flush_i || abort_i || l2_fill ||
                   (walk_req_o && walk_grant_i);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        mt_q <= '0;
        mt_valid_q <= 1'b0;
        chg_q <= 1'b0;
        needs_sum_q <= 1'b0;
        needs_mxr_q <= 1'b0;
        big_q <= 1'b0;
      end else begin
        chg_q <= chg_d;
        if (dl_ld_i) begin
          mt_q <= dl_res;
          needs_sum_q <= d_trans && d_lk.e.u && (d_priv_i != 2'b00);
          needs_mxr_q <= d_trans && !d_lk.e.r;
          big_q <= !d_trans || d_lk.e.big[1];
          mt_valid_q <= dl_vld_i && (dl_mem_i || !dl_wf);
        end
      end
    end
    assign mt_live = mt_valid_q && !chg_q;
    assign d_pa_o = mt_q.pa;
    assign d_ok_o = mt_live && mt_q.ok;
    assign d_fault_o = d_valid_i && mt_live && mt_q.fault;
    assign d_fault_page_o = mt_q.page;
    assign d_needs_sum_o = needs_sum_q;
    assign d_needs_mxr_o = needs_mxr_q;
    assign d_big_o = big_q;
    assign miss_d = d_valid_i && d_walk_i && mt_live && !mt_q.ok && !mt_q.fault;
    assign must_d = d_must_i && d_walk_i && mt_live && !mt_q.ok && !mt_q.fault;
`ifndef SYNTHESIS
    // Every cycle: the one-hot D lookup equals find_entry, and
    // whenever MEM uses mt_q it equals the lookup of MEM's own access
    // in MEM's context (d_*), so the port's EX lookup saw MEM's
    // translation context. Only a capture of MEM's own access that
    // matched the recorded walk fault is exempt, once the record no
    // longer applies to MEM's VA (it may drop, e.g. at a fetch walk
    // start, before MEM uses the capture); EX's such capture is not
    // valid.
    lookup_t dl_ref, s_lk;
    dres_t   s_res;
    logic    mt_wf_q, mt_mem_q, wf_mem;
    assign dl_ref = lookup_idx(dl_va_i, satp_asid, d_priv_i, dl_acc, sum_i, mxr_i);
    assign s_lk = lookup_idx(d_va_i, satp_asid, d_priv_i, d_acc, sum_i, mxr_i);
    assign s_res = port_result(d_va_i, 1'b1, wf_mem, d_trans, s_lk);
    assign wf_mem = wf_valid_q && req_is_data_q && (req_va_q == d_va_i);
    always_ff @(posedge clk_i) begin
      if (dl_ld_i) begin
        mt_wf_q <= dl_wf;
        mt_mem_q <= dl_mem_i;
      end
      if ((d_lk.hit != dl_ref.hit) || (d_lk.hit && (d_lk != dl_ref)))
        $error("slop_mmu: one-hot TLB lookup differs from find_entry");
      if (chk_live_q && d_valid_i && mt_live &&
          !(mt_wf_q && mt_mem_q && !wf_mem) &&
          ((mt_q.ok != s_res.ok) || (mt_q.fault != s_res.fault) ||
           (mt_q.ok && (mt_q.pa != s_res.pa)) ||
           (mt_q.ok && d_trans && (needs_sum_q != (s_lk.e.u && (d_priv_i != 2'b00)))) ||
           (mt_q.ok && d_trans && (needs_mxr_q == s_lk.e.r)) ||
           (mt_q.ok && (big_q != (!d_trans || s_lk.e.big[1]))) ||
           (mt_q.fault && (mt_q.page != s_res.page))))
        $error("slop_mmu: registered data translation differs from MEM's lookup");
    end
`endif
  end else begin : g_dreg_off
    always_comb begin
      logic [5:0] f;
      tlb_entry_t e;
      d_pa_o = d_va_i;
      d_ok_o = 1'b0;
      d_fault_o = 1'b0;
      d_fault_page_o = 1'b1;
      f = find_entry(d_va_i, satp_asid);
      e = tlb_q[f[4:0]];
      d_needs_sum_o = d_trans && e.u && (d_priv_i != 2'b00);
      d_needs_mxr_o = d_trans && !e.r;
      d_big_o = !d_trans || e.big[1];
      if (!d_trans) begin
        d_ok_o = 1'b1;
      end else if (!canonical(d_va_i)) begin
        d_fault_o = d_valid_i;
      end else if (wf_valid_q && req_is_data_q && (req_va_q == d_va_i)) begin
        d_fault_o = d_valid_i;
        d_fault_page_o = wf_page_q;
      end else if (f[5]) begin
        d_pa_o = entry_pa(e, d_va_i);
        if (!perm_ok(e, d_priv_i, d_acc, sum_i, mxr_i)) begin
          d_fault_o = d_valid_i;
        end else if (e.a && (!d_write_i || e.d)) begin
          d_ok_o = 1'b1;
        end
      end
    end
    assign miss_d = d_valid_i && d_walk_i && d_trans && !d_ok_o && !d_fault_o;
    assign must_d = miss_d && d_must_i;
  end

  // A page comes in: from the second level, or at the end of a walk (walk_fills). It
  // takes the place of an existing (A/D-stale) entry for this VA, if there is one.
  logic       walk_allowed, walk_fills, fills;
  logic [63:0] walk_pte;
  tlb_entry_t new_entry;
  assign walk_pte = walk_we_o ? walk_wdata_o : walk_rdata_i;
  assign walk_allowed = (PMP_INCLUDES_GRANT || walk_grant_i) && walk_pmp_allow_i;
  assign walk_fills = walk_allowed &&
                      ((state_q == W_UPD) || ((state_q == W_READ) && !walk_abandon_o && pte_leaf &&
                                              !pte_fault && !pte_needs_upd));
  assign new_entry = looking ? leaf_entry(l2_pte, l2_level) : leaf_entry(walk_pte, level_q);
  assign fills = walk_fills || (looking && l2_fill);
  // With G it takes away those of other address spaces, too. This is known last: the second
  // level compares its entries in the same cycle.
  logic       fills_g;
  assign fills_g = (walk_fills && walk_pte[5]) || (looking && l2_fill && l2_pte[5]);

  // Whatever overlaps the new page goes, or a lookup would mix the two. An old one may still
  // be here when a page got another size and no SFENCE.VMA has followed yet, or when one
  // address space calls it global and another one does not.
  // The address of the request and the entries stay as they are until the page comes in, so
  // they are compared a cycle ahead, for each size. Only the size and G of the page come late.
  typedef struct packed {
    logic [31:0] in_1g, in_2m, in_64k, in_4k;  // overlaps a page of this size
    logic [31:0] space;                        // global, or of the same address space
    logic [31:0] place;                        // the page goes here,
    logic        exist;                        // where one for this VA is
  } near_t;
  near_t       near_d, near;
  logic [31:0] here, over, goes;           // over: it overlaps the new page; goes: and has to go now
  logic        any_here;
  for (genvar i = 0; i < 32; i++) begin : g_near
    assign near_d.in_1g[i]  = same_page(tlb_q[i].vpn, req_va_q[38:12], 3'b111);
    assign near_d.in_2m[i]  = same_page(tlb_q[i].vpn, req_va_q[38:12], tlb_q[i].big | 3'b011);
    assign near_d.in_64k[i] = same_page(tlb_q[i].vpn, req_va_q[38:12], tlb_q[i].big | 3'b001);
    assign near_d.in_4k[i]  = same_page(tlb_q[i].vpn, req_va_q[38:12], tlb_q[i].big);
    assign near_d.space[i]  = tlb_q[i].g || (tlb_q[i].asid == req_asid_q);
    assign here[i] = entry_match(tlb_q[i], req_va_q, req_asid_q);   // one at most
    assign near_d.place[i] = any_here ? here[i] : (fill_ptr_q == 5'(i));
    assign over[i] = new_entry.big[2] ? near.in_1g[i] : new_entry.big[1] ? near.in_2m[i] :
                     new_entry.big[0] ? near.in_64k[i] : near.in_4k[i];
    assign goes[i] = (fills && over[i] && near.space[i]) || (fills_g && over[i]);
  end
  assign any_here = |here;
  assign near_d.exist = any_here;
  if (TLB2_SETS != 0) begin : g_near_q
    // The first cycle of a request is always one of the second level, without an answer.
    near_t near_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) near_q <= '0;
      else near_q <= near_d;
    end
    assign near = near_q;
  end else begin : g_near_now
    assign near = near_d;
  end

  // Fold flush and abort into each group of four rows. A TLB2 hit or
  // an A/D write has already passed its checks. For a read, prepare
  // the group from the PTE format in parallel with checking rights and
  // preemption by an older data miss. Only the selected row is written.
  logic [31:0] install;
  if (FPGA_TIMING && (TLB2_SETS != 0)) begin : g_install
    for (genvar g = 0; g < 8; g++) begin : g_group
      wire [3:0] rows = near.place[4*g+:4];
      (* keep = "true" *) wire chosen = (|rows) && !abort_i && !flush_i;
      (* keep = "true" *) wire read_ready = chosen && walk_allowed && (state_q == W_READ) &&
                                             leaf_format && !pte_needs_upd;
      (* keep = "true" *) wire hit_or_update = chosen && ((looking && l2_fill) || (walk_we_o && walk_allowed));
      (* keep = "true" *) wire put = hit_or_update || (read_ready && leaf_access && !walk_abandon_o);
      assign install[4*g+:4] = rows & {4{put}};
    end
  end else begin : g_install_direct
    assign install = near.place & {32{fills && !flush_i && !abort_i}};
  end
`ifndef SYNTHESIS
  always @(posedge clk_i)
    if (chk_live_q && ((leaf_format && leaf_access) != (pte_leaf && !pte_fault)))
      $error("slop_mmu: refill permission differs from leaf fault check");
  always @(posedge clk_i)
    if (chk_live_q && (install != (near.place & {32{fills && !flush_i && !abort_i}})))
      $error("slop_mmu: refill enables differ from the selected rows");
  always @(posedge clk_i)
    if (chk_live_q && PMP_INCLUDES_GRANT && walk_pmp_allow_i && !walk_grant_i)
      $error("slop_mmu: allowed reply without a walker grant");
  // The registers say what the entries say in the cycle in which the page comes in.
  logic [5:0] exist_f;
  assign exist_f = find_entry(req_va_q, req_asid_q);
  always @(posedge clk_i) if (chk_live_q && fills && !flush_i && !abort_i) begin
    if ((near.exist != exist_f[5]) ||
        (near.place != (32'd1 << (exist_f[5] ? exist_f[4:0] : fill_ptr_q))))
      $error("slop_mmu: a page comes in at another place than the lookup says");
    for (int i = 0; i < 32; i++)
      if (goes[i] != ((tlb_q[i].g || new_entry.g || (tlb_q[i].asid == new_entry.asid)) &&
                      same_page(tlb_q[i].vpn, new_entry.vpn, tlb_q[i].big | new_entry.big)))
        $error("slop_mmu: what overlaps a new page differs from the compare ahead");
  end
  always @(posedge clk_i)
    if (chk_live_q && walk_later_i && (state_q != W_READ) && !flush_i && !abort_i)
      $error("slop_mmu: only a walk that reads can be told to come again");
`endif

  /* verilator lint_off UNUSEDSIGNAL */  // only the VPN slice is read
  function automatic logic [63:0] pte_addr(
      input logic [43:0] base_ppn, input logic [63:0] va,
      input logic [1:0] level);
    logic [8:0] vpn_i;
    if (level == 2'd2)      vpn_i = va[38:30];
    else if (level == 2'd1) vpn_i = va[29:21];
    else                    vpn_i = va[20:12];
    return {8'd0, base_ppn, 12'd0} + {52'd0, vpn_i, 3'd0};
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

  // Every new request looks into the second level first, and every page that
  // a walk finds goes in there, too.
  if (TLB2_SETS != 0) begin : g_tlb2
    logic stop, look, put;
    assign stop = flush_i || abort_i;
    assign look = !stop && (walk_abandon_o ||
                            ((state_q == W_IDLE) && !l2_busy && (starts_d || miss_f)));
    assign put = !stop && walk_fills;
    slop_tlb2 #(.SETS(TLB2_SETS)) u_tlb2 (
        .clk_i, .rst_ni,
        .look_i(look), .look_vpn_i(starts_d ? d_va_i[38:12] : if_va_i[38:12]),
        .busy_o(l2_busy), .vpn_i(req_va_q[38:12]), .asid_i(req_asid_q),
        .write_i(req_acc_q == 2'd1), .done_o(l2_done), .hit_o(l2_hit),
        .pte_o(l2_pte), .level_o(l2_level), .stop_i(stop), .put_i(put),
        .put_pte_i(walk_pte), .put_level_i(level_q),
        .flush_i, .flush_one_i, .flush_vpn_i(flush_va_i[38:12]));
  end else begin : g_tlb2_off
    assign l2_busy = 1'b0;
    assign l2_done = 1'b0;
    assign l2_hit = 1'b0;
    assign l2_pte = 64'd0;
    assign l2_level = 2'd0;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= W_IDLE;
      fill_ptr_q <= 5'd0;
      wf_valid_q <= 1'b0;
      req_is_data_q <= 1'b0;
      req_look_q <= 1'b0;
      req_va_q <= 64'd0;
      req_acc_q <= 2'd0;
      req_priv_q <= 2'd0;
      req_asid_q <= 16'd0;
      level_q <= 2'd0;
      pte_addr_q <= 64'd0;
      pte_q <= 64'd0;
      wf_page_q <= 1'b1;
    end else if (flush_i || abort_i) begin
      state_q <= W_IDLE;
      wf_valid_q <= 1'b0;
    end else begin
      // A recorded fault lives only while its port still presents
      // the faulting access; anything else would negative-cache it. A
      // data fault also ends with its instruction (d_done_i): after a
      // fault-only-first trim, which does not trap, the next one can
      // present the same VA in another translation context.
      if (wf_valid_q &&
          (req_is_data_q ? (d_done_i || (d_va_i != req_va_q)) : !wf_if)) begin
        wf_valid_q <= 1'b0;
      end
      unique case (state_q)
        W_IDLE: begin
          if (l2_busy) begin
            // The second level writes a set. The miss waits.
          end else if (starts_d) begin
            state_q <= W_FIRST;
            req_is_data_q <= 1'b1;
            req_look_q <= d_look_i;
            req_va_q <= d_va_i;
            req_acc_q <= d_acc;
            req_priv_q <= d_priv_i;
            req_asid_q <= satp_asid;
            level_q <= 2'd2;
            pte_addr_q <= pte_addr(satp_i[43:0], d_va_i, 2'd2);
            wf_valid_q <= 1'b0;
          end else if (miss_f) begin
            state_q <= W_FIRST;
            req_is_data_q <= 1'b0;
            req_va_q <= if_va_i;
            req_acc_q <= 2'd2;
            req_priv_q <= if_priv_i;
            req_asid_q <= satp_asid;
            level_q <= 2'd2;
            pte_addr_q <= pte_addr(satp_i[43:0], if_va_i, 2'd2);
            wf_valid_q <= 1'b0;
          end
        end
        W_READ: begin
          // An older data miss preempts a fetch walk.
          if (walk_abandon_o) begin
            state_q <= W_FIRST;
            req_is_data_q <= 1'b1;
            req_look_q <= 1'b0;
            req_va_q <= d_va_i;
            req_acc_q <= d_acc;
            req_priv_q <= d_priv_i;
            req_asid_q <= satp_asid;
            level_q <= 2'd2;
            pte_addr_q <= pte_addr(satp_i[43:0], d_va_i, 2'd2);
          end else if (walk_later_i) begin
            state_q <= W_IDLE;
          end else if (walk_allowed && !pte_fault) begin
            // The granted reply alone can load a PTE or advance to
            // another level. Keep the immediate PMP denial off both
            // register enables, as for a TLB fill.
            if (!pte_leaf) begin
              level_q <= level_q - 2'd1;
              pte_addr_q <= pte_addr(walk_rdata_i[53:10], req_va_q,
                                     level_q - 2'd1);
            end else if (pte_needs_upd) begin
              pte_q <= walk_rdata_i;
              state_q <= W_UPD;
            end else begin
              state_q <= W_IDLE;
            end
          end else if (walk_grant_i) begin
            // Implicit-access PMP denial, or a page fault.
            state_q <= W_IDLE;
            wf_valid_q <= 1'b1;
            wf_page_q <= walk_pmp_allow_i;
          end
        end
        W_UPD: begin
          if (walk_grant_i) begin
            state_q <= W_IDLE;
            if (!walk_pmp_allow_i) begin
              wf_valid_q <= 1'b1;
              wf_page_q <= 1'b0;
            end
          end
        end
        default: begin  // W_LOOK
          if (!looking) begin
            state_q <= W_IDLE;  // unused encodings recover
          end else if (l2_hit) begin
            state_q <= W_IDLE;
          end else if (l2_done) begin
            // An older data miss goes before the walk for a fetch.
            // Who may only look does not walk, unless he may by now.
            if (req_is_data_q && req_look_q) begin
              state_q <= (must_d && look_here) ? W_READ : W_IDLE;
              req_look_q <= 1'b0;
            end else begin
              state_q <= (must_d && !req_is_data_q) ? W_IDLE : W_READ;
            end
          end
        end
      endcase
      if (fills && !near.exist) fill_ptr_q <= fill_ptr_q + 5'd1;
    end
  end

  // The group handles flush and abort before any payload can be written.
  // On a flush every valid bit clears, even in the presence of an abort.
  for (genvar i = 0; i < 32; i++) begin : g_entry
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) tlb_q[i] <= '0;
      else if (install[i]) tlb_q[i] <= new_entry;
      else if (flush_i || (!abort_i && goes[i])) tlb_q[i].valid <= 1'b0;
    end
  end
endmodule
`default_nettype wire
