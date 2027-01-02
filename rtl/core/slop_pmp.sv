// PMP verdicts from a table (#151, #327). Every fetch, data access and
// page-table access needs the verdict of 16 PMP entries. Working it out
// takes far longer than a short clock cycle, so it is worked out once,
// from registers, and remembered for as much memory as it holds for.
//
// Each port has its own small table, looked up with the physical address.
// An entry of it is the largest aligned block (4 bytes to all of memory)
// around an access that no bound of the PMP cuts, with the permissions of
// M mode and of S/U mode. rdy_o says that the table knows the answer; the
// core waits otherwise, as it does for a translation. A miss is answered
// by the checker that the ports share. It goes through the PMP entries,
// one bound per cycle, up to the first that covers the access, and halves
// the block until it lies on one side of every bound on the way.
// Any write to a PMP register (kill_i) empties everything.
`default_nettype none
module slop_pmp #(
    parameter int unsigned PORTS = 3,   // the lowest-numbered port goes first
    parameter int unsigned BLOCKS = 4   // per port
) (
    input  wire               clk_i,
    input  wire               rst_ni,
    input  wire [15:0][7:0]   cfg_i,
    input  wire [15:0][53:0]  addr_i,
    input  wire               kill_i,
    input  wire [PORTS-1:0]        vld_i,    // an access is there: start on a miss
    input  wire [PORTS-1:0][55:2]  pa_i,
    input  wire [PORTS-1:0][1:0]   acc_i,    // 0 read 1 write 2 exec
    input  wire [PORTS-1:0]        m_i,      // M mode
    input  wire [PORTS-1:0]        wide_i,   // 8-byte access
    output logic [PORTS-1:0]       rdy_o,
    output logic [PORTS-1:0]       allow_o,  // with rdy_o
    output logic [PORTS-1:0]       block_o,  // allowed, and so is the whole page
    output logic [PORTS-1:0]       big_o     // allowed, and so are all 2 MiB around it
);
  localparam int unsigned PW = (PORTS > 1) ? $clog2(PORTS) : 1;
  localparam int unsigned BW = $clog2(BLOCKS);
  localparam logic [1:0] TOR = 2'b01, NA4 = 2'b10, NAPOT = 2'b11;

  // ---- shared checker ----
  // One access at a time, so a port cannot ask twice for one answer.
  // step: a register of addr_i is read, number i_q for entry e_q (b_*: it is
  // here). A TOR entry has two bounds: first the lower one, which is the
  // address of the entry before (low). Entries that are off are left out.
  logic [PORTS-1:0] miss;
  logic             busy_q, step_q, b_v_q, b_low_q, b_last_q, done_q, low;
  logic [PW-1:0]    p_q, go_p;
  logic             go, wide_q;
  logic [53:0]      a_q, b_addr_q;
  logic [15:0]      on;                   // entries still to look at
  logic [3:0]       e_q, i_q, e_next, i_next;
  logic [5:0]       b_cfg_q;              // {L, A, X, W, R}
  // Address bits that a block of 2^n words leaves open: whole_q[n] says that
  // it is not cut so far. One word (n = 0) never is.
  logic [54:1]      whole_q, uncut;
  logic [2:0]       m_q, su_q;            // {x, w, r}
  logic             lo_ge_q, lo_odd_q;    // the access is not below, the bound
                                          // is the second word of its 8 bytes
  logic             below, odd, covers;

  always_comb begin
    // The last port (fetch) wins by default when no earlier port misses.
    // Its late hit test decides whether to start, never which PA to latch.
    go_p = PW'(PORTS - 1);
    for (int p = PORTS - 2; p >= 0; p--) if (miss[p]) go_p = PW'(p);
  end
  assign go = |miss && !busy_q;
  assign low = i_q != e_q;
  always_comb begin
    {e_next, i_next} = '0;
    for (int e = 15; e >= 0; e--) begin
      on[e] = (cfg_i[e][4:3] != 2'b00) && (!busy_q || (4'(e) > e_q));
      if (on[e]) begin
        e_next = 4'(e);
        i_next = ((cfg_i[e][4:3] == TOR) && (e != 0)) ? 4'(e - 1) : 4'(e);   // entry 0 begins at 0
      end
    end
  end

  always_comb begin
    logic [53:0] diff, stop;
    logic [54:0] differs, run;
    logic        tor, napot;
    tor = b_cfg_q[4:3] == TOR;
    napot = b_cfg_q[4:3] == NAPOT;
    diff = a_q ^ b_addr_q;
    // differs[n]: the bound lies in another block of 2^n words.
    // run[n]: its lowest n bits are 0 (TOR: it lies on the edge of the
    // block) or 1 (NAPOT: its region is at least 2^(n+1) words).
    differs = '0;
    for (int n = 53; n >= 0; n--) differs[n] = differs[n+1] || diff[n];
    // Test each low prefix in parallel. A one ends a TOR run and a
    // zero ends a NAPOT run. The shift keeps just the low n bits.
    stop = b_addr_q ^ {54{!tor}};
    run[0] = 1'b1;
    for (int n = 1; n < 55; n++) run[n] = ~|(stop << (54-n));
    for (int n = 1; n < 55; n++)
      uncut[n] = differs[n] || (tor ? run[n] : napot && run[n-1]);
    below = a_q < b_addr_q;
    odd = !differs[1] && b_addr_q[0];
    unique case (b_cfg_q[4:3])
      TOR:     covers = !b_low_q && lo_ge_q && below;
      NA4:     covers = !differs[0];
      NAPOT:   covers = (diff & ~run[53:0]) == 54'd0;
      default: covers = 1'b0;
    endcase
    // Exact for two words, because an 8-byte access depends on it: bounds
    // of a TOR entry that covers nothing do not cut them.
    if (tor)
      uncut[1] = b_low_q || !((lo_odd_q && !odd && below) || (odd && !lo_odd_q && lo_ge_q));
  end

  // Prepare the request and initial verdict on every idle edge. Only go
  // starts the checker below. After a kill (even during a bound) the next
  // start overwrites every field here before any verdict can be installed.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      {p_q, wide_q, a_q, whole_q, m_q, su_q, lo_ge_q, lo_odd_q} <= '0;
    end else if (!busy_q) begin
      p_q <= go_p;
      a_q <= pa_i[go_p];
      wide_q <= wide_i[go_p] && !pa_i[go_p][2];
      whole_q <= '1;
      lo_ge_q <= 1'b1;
      lo_odd_q <= 1'b0;
      m_q <= 3'b111;                    // no entry covers it
      su_q <= 3'b000;
    end else if (b_v_q) begin
      whole_q <= whole_q & uncut;
      if (b_low_q) begin
        lo_ge_q <= !below;
        lo_odd_q <= odd;
      end
      if (covers) begin
        m_q <= b_cfg_q[2:0] | {3{!b_cfg_q[5]}};
        su_q <= b_cfg_q[2:0];
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      {busy_q, step_q, b_v_q, b_low_q, b_last_q, done_q} <= '0;
      {e_q, i_q, b_addr_q, b_cfg_q} <= '0;
    end else if (kill_i) begin
      {busy_q, step_q, b_v_q, done_q} <= '0;
    end else begin
      if (go) begin
        busy_q <= 1'b1;
        step_q <= |on;
        done_q <= ~|on;
      end
      if (!busy_q) {e_q, i_q} <= {e_next, i_next};
      b_v_q <= step_q;
      if (step_q) begin
        b_addr_q <= addr_i[i_q];
        b_cfg_q <= {cfg_i[e_q][7], cfg_i[e_q][4:0]};
        b_low_q <= low;
        b_last_q <= !low && ~|on;
        if (low) begin
          i_q <= e_q;
        end else begin
          {e_q, i_q} <= {e_next, i_next};
          step_q <= |on;
        end
      end
      if (b_v_q && (covers || b_last_q)) begin
        done_q <= 1'b1;
        step_q <= 1'b0;
        b_v_q <= 1'b0;
      end
      if (done_q) {busy_q, done_q} <= '0;
    end
  end

  // ---- per-port tables ----
  // Address bits with care = 0 are open. An 8-byte access whose two words
  // the PMP treats differently fails in every mode: its entry answers only
  // such accesses, and that of a single word only the others (split, wide).
  typedef struct packed {
    logic        split, wide;
    logic [53:0] care, a;
    logic [2:0]  m, su;
  } block_t;
  block_t fill;
  assign fill = '{split: !whole_q[1], wide: wide_q,
                  care: {~whole_q[54:2], !whole_q[1] && !wide_q}, a: a_q,
                  m: (wide_q && !whole_q[1]) ? 3'b000 : m_q,
                  su: (wide_q && !whole_q[1]) ? 3'b000 : su_q};

  for (genvar p = 0; p < PORTS; p++) begin : g_port
    logic [BLOCKS-1:0]   v_q, hit;
    logic [2:0]          can, can_page, can_big;   // read, write, execute: here, in all of its page, in 2 MiB
    block_t [BLOCKS-1:0] b_q;
    logic [BW-1:0]       ptr_q;
    // Which access it is may be known late. So there is an answer for each, and it picks one.
    always_comb begin
      can = 3'b000;
      can_page = 3'b000;
      can_big = 3'b000;
      for (int b = 0; b < BLOCKS; b++) begin
        hit[b] = v_q[b] && (((pa_i[p] ^ b_q[b].a) & b_q[b].care) == 54'd0) &&
                 (!b_q[b].split || (b_q[b].wide == (wide_i[p] && !pa_i[p][2])));
        can |= {3{hit[b]}} & (m_i[p] ? b_q[b].m : b_q[b].su);
        can_page |= {3{hit[b] && !b_q[b].care[9]}} & (m_i[p] ? b_q[b].m : b_q[b].su);
        can_big |= {3{hit[b] && !b_q[b].care[18]}} & (m_i[p] ? b_q[b].m : b_q[b].su);
      end
    end
    assign rdy_o[p] = |hit;
    assign allow_o[p] = |(can & (3'b001 << acc_i[p]));
    assign block_o[p] = |(can_page & (3'b001 << acc_i[p]));
    assign big_o[p] = |(can_big & (3'b001 << acc_i[p]));
    assign miss[p] = vld_i[p] && !rdy_o[p];
    // A different request may now use the victim. Decode each slot
    // independently so its write enable needs only that slot's hit.
    logic [BLOCKS-1:0] replace;
    for (genvar b = 0; b < BLOCKS; b++) begin : g_slot
      assign replace[b] = done_q && (p_q == PW'(p)) && (ptr_q == BW'(b)) && !hit[b];
    end
    // On kill the pointer holds and all slots become invalid, even if a
    // payload is written. Only a later replacement can make it visible.
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) b_q <= '0;
      else
        for (int b = 0; b < BLOCKS; b++)
          if (replace[b]) b_q[b] <= fill;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        v_q <= '0;
        ptr_q <= '0;
      end else if (kill_i) begin
        v_q <= '0;
      end else if (|replace) begin
        v_q <= v_q | replace;
        ptr_q <= ptr_q + 1'b1;
      end
    end
`ifndef SYNTHESIS
    // A known answer stays known while the access is there: its request
    // may be in flight, and it is judged again when the data comes back.
    logic chk_q, held_q;
    logic [55:2] h_pa_q;
    logic [1:0] h_acc_q;
    logic h_m_q, h_wide_q;
    initial chk_q = 1'b0;
    always @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) chk_q <= 1'b0;
      else chk_q <= 1'b1;
    end
    always_ff @(posedge clk_i) begin
      held_q <= chk_q && vld_i[p] && rdy_o[p] && !kill_i;
      {h_pa_q, h_acc_q, h_m_q, h_wide_q} <= {pa_i[p], acc_i[p], m_i[p], wide_i[p]};
      if (chk_q && held_q && vld_i[p] && !rdy_o[p] &&
          ({h_pa_q, h_acc_q, h_m_q, h_wide_q} == {pa_i[p], acc_i[p], m_i[p], wide_i[p]}))
        $error("slop_pmp: port %0d lost an answer in use, pa %0h", p, {pa_i[p], 2'b00});
      if (chk_q && ((hit & (hit - 1'b1)) != '0))
        $error("slop_pmp: port %0d hits two blocks", p);
    end
`endif
  end
endmodule
`default_nettype wire
