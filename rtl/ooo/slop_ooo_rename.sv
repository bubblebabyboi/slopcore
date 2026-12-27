// Rename of the planned out-of-order core (#189). Every result gets a register
// of its own, so instructions wait only for real results. And every
// instruction gets here all the places it will ever need: nobody has to ask
// for room later (docs/OOO_DESIGN.md, "Renaming, and going back").
//
//   dec_i     a group in program order, from lane 0 on without a gap
//   take_o    what goes in now: nothing, lane 0, or lanes 0 and 1. The rest
//             has to come again, from lane 0 on
//   uop_o     the same lanes one cycle later. Lane 0 can be the marker of an
//             interrupt instead: then nothing was taken
//   places_i  what leaves the ALU queues, up to two of each; its place is free.
//             *_gone_i: one instruction leaves this queue
//   left_i    store: the oldest place in the store queue that is not free
//   over_i    the head has finished the access, or the CSR, of the instruction in
//             this place, and there will be no flush
//   empty_o   in the last cycle nothing was left between here and commit, and
//             nothing waited in dec_i
//
// What is given out here comes back in two ways only: commit_i gives back what
// the oldest instructions had, and a flush all the rest. Rename is closed
//   - behind a wrong branch, until the flush
//   - behind a stop instruction, until it is over: it has read and written its
//     CSR, but its result may still be on its way. Or until its flush
//   - for loads, as long as an access of the head before them is not over
`default_nettype none

// 32 names with W bits each, in LUT RAM. With two write ports each port has a
// copy of its own. A bit more in every word says which copy is newer: the
// second one if the two bits differ. Whoever writes makes them right for his
// own copy (LaForest, Liu, Rapati and Steffan, 2012). If both write the same
// name, the second one counts.
module slop_ooo_map_ram #(
    parameter int unsigned W      = 8,
    parameter int unsigned WRITES = 2,          // 1 or 2
    parameter int unsigned READS  = 4
) (
    input  wire                      clk_i,
    input  wire  [WRITES-1:0]        we_i,
    input  wire  [WRITES-1:0][4:0]   waddr_i,
    input  wire  [WRITES-1:0][W-1:0] wdata_i,
    input  wire  [READS-1:0][4:0]    raddr_i,
    output logic [READS-1:0][W-1:0]  rdata_o
);
  if (WRITES == 1) begin : g_one
    (* ram_style = "distributed" *) logic [W-1:0] a_q [0:31];
    always_ff @(posedge clk_i) if (we_i[0]) a_q[waddr_i[0]] <= wdata_i[0];
    for (genvar r = 0; r < READS; r++) begin : g_read
      assign rdata_o[r] = a_q[raddr_i[r]];
    end
  end else begin : g_two
    (* ram_style = "distributed" *) logic [W:0] a_q [0:31];
    (* ram_style = "distributed" *) logic [W:0] b_q [0:31];
    logic a_bit, b_bit, same;
    assign a_bit = a_q[waddr_i[1]][W];
    assign b_bit = b_q[waddr_i[0]][W];
    assign same = we_i[1] && (waddr_i[0] == waddr_i[1]);
    always_ff @(posedge clk_i) if (we_i[0] && !same) a_q[waddr_i[0]] <= {b_bit, wdata_i[0]};
    always_ff @(posedge clk_i) if (we_i[1]) b_q[waddr_i[1]] <= {!a_bit, wdata_i[1]};
    for (genvar r = 0; r < READS; r++) begin : g_read
      logic [W:0] a, b;
      assign a = a_q[raddr_i[r]];
      assign b = b_q[raddr_i[r]];
      assign rdata_o[r] = (a[W] ^ b[W]) ? b[W-1:0] : a[W-1:0];
    end
  end
`ifndef SYNTHESIS
  logic [31:0][W-1:0] chk_all;                 // for the checks of slop_ooo_map
  for (genvar n = 0; n < 32; n++) begin : g_chk
    if (WRITES == 1) begin : g_1
      assign chk_all[n] = g_one.a_q[n];
    end else begin : g_2
      assign chk_all[n] = (g_two.a_q[n][W] ^ g_two.b_q[n][W]) ? g_two.b_q[n][W-1:0]
                                                              : g_two.a_q[n][W-1:0];
    end
  end
`endif
endmodule

// The registers of one class, x or f. Each one is in exactly one of two places:
//   cmap   the register that a name had after the last commit
//   spare  a ring with all others. From take on it has those that were given
//          to instructions in the window, from give on the free ones
// Only a commit moves registers. It exchanges the one in cmap with the one at
// take, which is the one that this instruction got. A flush only sets give back
// to take. So none can get lost, and none can be used twice.
//   smap   the newest register that a name got in the window, if spec is set
//
//   wants_i  this lane needs a register, if it goes (go_i)
//   bank_i   who will write it
//   read_i   names; from_o: the register of each, before this group
//   com_*    the instructions that commit and write a register, in order
//   fill_*   after the reset the tables get their first contents
module slop_ooo_map import slop_ooo_pkg::*; #(
    parameter int unsigned LANES  = NUM_LANES, // 1 or 2
    parameter int unsigned READS  = 2 * NUM_LANES,
    parameter int unsigned PLACES = WINDOW     // in the ring: as many as in the window
) (
    input  wire                          clk_i,
    input  wire                          rst_ni,
    input  wire                          fill_i,
    input  wire        [4:0]             fill_no_i,
    input  wire        [LANES-1:0]       wants_i,
    input  wire        [LANES-1:0]       go_i,
    input  wire        [LANES-1:0][4:0]  name_i,
    input  wire bank_t [LANES-1:0]       bank_i,
    output tag_t       [LANES-1:0]       new_o,
    input  wire        [READS-1:0][4:0]  read_i,
    output tag_t       [READS-1:0]       from_o,
    output bank_t      [READS-1:0]       from_bank_o,
    input  wire        [LANES-1:0]       com_i,
    input  wire        [LANES-1:0][4:0]  com_name_i,
    input  wire                          flush_i
);
  // Neighbours in the ring are in different RAMs, so a group finds all its
  // registers at once.
  localparam int unsigned RAMS  = LANES;
  localparam int unsigned ROWS  = PLACES / RAMS;
  localparam int unsigned ROW_W = $clog2(ROWS);
  localparam int unsigned AT_W  = $clog2(PLACES);
  typedef logic [AT_W-1:0]  at_t;              // a place in the ring
  typedef logic [ROW_W-1:0] row_t;
  typedef struct packed {
    bank_t bank;
    tag_t  tag;
  } made_t;                                    // a register, and who writes it

  // p + n. Not "+": Yosys would take a carry chain for it.
  function automatic at_t plus(input at_t p, input logic n);
    logic carry;
    carry = n;
    for (int i = 0; i < int'(AT_W); i++) begin
      plus[i] = p[i] ^ carry;
      carry &= p[i];
    end
  endfunction
  // The RAM of place p, and the row in RAM r of the first place from p on.
  function automatic logic ram_of(input logic odd);
    return odd && (RAMS == 2);
  endfunction
  function automatic row_t row_of(input at_t p, input int unsigned r);
    return row_t'(plus(p, (RAMS == 2) && (r == 0)) >> (RAMS - 1));
  endfunction

  at_t                     give_q, take_q;
  at_t   [LANES:0]         give, take;         // the place of each lane, and the one behind the last lane's
  logic  [31:0]            spec_q;
  tag_t  [RAMS-1:0]        next;               // what each RAM has at give,
  made_t [RAMS-1:0]        oldest;             // and at take
  made_t [LANES-1:0]       gets;              // what this group gets
  made_t [LANES-1:0]       com_new;            // what the commits get back from the ring for cmap,
  tag_t  [LANES-1:0]       com_old;            // and what they put there instead
  made_t [LANES+READS-1:0] committed;          // cmap: of com_name_i, then of read_i
  made_t [READS-1:0]       in_window;          // smap
  always_comb begin
    give = {(LANES+1){give_q}};
    take = {(LANES+1){take_q}};
    for (int l = 0; l < int'(LANES); l++) begin
      give[l+1] = plus(give[l], wants_i[l]);
      take[l+1] = plus(take[l], com_i[l]);
    end
  end

  // ---- The ring ----
  for (genvar r = 0; r < RAMS; r++) begin : g_ring
    (* ram_style = "distributed" *) tag_t  spare_q [0:ROWS-1];
    (* ram_style = "distributed" *) bank_t bank_q  [0:ROWS-1];  // who writes it, once it is given out
    row_t  give_row, take_row;
    logic  gives, takes;
    bank_t bank;
    tag_t  back;
    assign give_row = row_of(give_q, r);
    assign take_row = fill_i ? row_t'(fill_no_i) : row_of(take_q, r);
    always_comb begin
      gives = 1'b0;
      takes = fill_i;
      bank = '0;
      back = fill_i ? tag_t'(32 + RAMS * 32'(row_t'(fill_no_i)) + r) : '0;
      for (int l = 0; l < int'(LANES); l++) begin
        if (wants_i[l] && (ram_of(give[l][0]) == 1'(r))) begin
          gives |= go_i[l];
          bank |= bank_i[l];
        end
        if (com_i[l] && (ram_of(take[l][0]) == 1'(r))) begin
          takes = 1'b1;
          back |= com_old[l];
        end
      end
    end
    always_ff @(posedge clk_i) if (takes) spare_q[take_row] <= back;
    always_ff @(posedge clk_i) if (gives) bank_q[give_row] <= bank;
    assign next[r] = spare_q[give_row];
    assign oldest[r] = '{bank: bank_q[take_row], tag: spare_q[take_row]};
  end

  // ---- The maps ----
  logic  [LANES-1:0]      cmap_we;
  logic  [LANES-1:0][4:0] cmap_at;
  made_t [LANES-1:0]      cmap_new;
  always_comb begin
    for (int l = 0; l < int'(LANES); l++) begin
      gets[l] = '{bank: bank_i[l], tag: next[ram_of(give[l][0])]};
      new_o[l] = gets[l].tag;
      com_new[l] = oldest[ram_of(take[l][0])];
    end
    cmap_we = com_i;
    cmap_at = com_name_i;
    cmap_new = com_new;
    if (fill_i) begin
      cmap_we = LANES'(1);
      cmap_at[0] = fill_no_i;
      cmap_new[0] = '{bank: '0, tag: tag_t'(fill_no_i)};
    end
  end
  always_comb
    for (int l = 0; l < int'(LANES); l++) begin
      com_old[l] = committed[l].tag;
      for (int m = 0; m < l; m++)
        if (com_i[m] && (com_name_i[m] == com_name_i[l])) com_old[l] = com_new[m].tag;
    end
  always_comb
    for (int s = 0; s < int'(READS); s++)
      {from_bank_o[s], from_o[s]} = spec_q[read_i[s]] ? in_window[s] : committed[int'(LANES)+s];
  slop_ooo_map_ram #(.W($bits(made_t)), .WRITES(LANES), .READS(LANES + READS)) u_cmap (
      .clk_i, .we_i(cmap_we), .waddr_i(cmap_at), .wdata_i(cmap_new),
      .raddr_i({read_i, com_name_i}), .rdata_o(committed));
  slop_ooo_map_ram #(.W($bits(made_t)), .WRITES(LANES), .READS(READS)) u_smap (
      .clk_i, .we_i(wants_i & go_i), .waddr_i(name_i), .wdata_i(gets),
      .raddr_i(read_i), .rdata_o(in_window));

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      give_q <= '0;
      take_q <= '0;
      spec_q <= '0;
    end else begin
      take_q <= take[LANES];
      for (int l = 0; l < int'(LANES); l++)
        if (go_i[l]) begin
          give_q <= give[l+1];
          if (wants_i[l]) spec_q[name_i[l]] <= 1'b1;
        end
      if (flush_i) begin
        give_q <= take[LANES];
        spec_q <= '0;
      end
    end

`ifndef SYNTHESIS
  // The promises of docs/VERIFICATION.md, against a list of the names that the
  // instructions in the window write.
  logic [PLACES-1:0][4:0] chk_name;            // by place in the ring
  logic [AT_W:0]          chk_count;           // how many are given out
  tag_t [PLACES-1:0]      chk_spare;
  for (genvar i = 0; i < PLACES; i++) begin : g_chk
    assign chk_spare[i] = g_ring[i%RAMS].spare_q[i/RAMS];
  end
  always @(posedge clk_i or negedge rst_ni) begin : chk
    logic [NUM_REGS-1:0] seen;
    tag_t [31:0]         want;
    logic [AT_W:0]       count;
    if (!rst_ni) chk_count <= '0;
    else if (!fill_i) begin
      seen = '0;
      for (int n = 0; n < 32; n++) begin
        want[n] = tag_t'(u_cmap.chk_all[n]);
        seen[want[n]] = 1'b1;
      end
      for (int i = 0; i < int'(PLACES); i++) begin
        at_t at;
        at = take_q + at_t'(i);
        seen[chk_spare[at]] = 1'b1;
        if (i < int'(chk_count)) want[chk_name[at]] = chk_spare[at];
      end
      if ($countones(seen) != 32 + int'(PLACES))
        $error("slop_ooo_map: a register is in two places, or in none");
      for (int n = 0; n < 32; n++)
        if (tag_t'(spec_q[n] ? u_smap.chk_all[n] : u_cmap.chk_all[n]) != want[n])
          $error("slop_ooo_map: a name does not stand for the register of its last writer");
      count = chk_count;
      for (int l = 0; l < int'(LANES); l++) begin
        if (com_i[l]) begin
          if ((count == '0) || (chk_name[take[l]] != com_name_i[l]))
            $error("slop_ooo_map: this commit is not the oldest writer");
          count--;
        end
        if (go_i[l] && wants_i[l]) begin
          chk_name[give[l]] <= name_i[l];
          count++;
          if (int'(chk_count) + l >= int'(PLACES)) $error("slop_ooo_map: no register is free");
        end
      end
      chk_count <= flush_i ? '0 : count;
    end
  end
`endif
endmodule

module slop_ooo_rename import slop_ooo_pkg::*; #(
    parameter int unsigned PLACES = WINDOW             // a power of two. Fewer in proofs
) (
    input  wire                          clk_i,
    input  wire                          rst_ni,
    input  wire dec_t    [NUM_LANES-1:0] dec_i,
    output logic         [NUM_LANES-1:0] take_o,
    output uop_t         [NUM_LANES-1:0] uop_o,
    output logic                         empty_o,
    input  wire                          irq_i,        // an interrupt wants to be taken
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire commit_t [NUM_LANES-1:0] commit_i,
    input  wire flush_t                  flush_i,
    input  wire resolve_t                resolve_i,
    input  wire places_t                 places_i,
    input  wire mem_left_t               left_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire                          mem_gone_i,
    input  wire                          slow_gone_i,
    input  wire                          head_gone_i,
    input  wire head_runs_t              over_i
);
  localparam int LANES = int'(NUM_LANES);
  // The queues: one for each ALU, then the others.
  localparam int Q_MEM  = LANES;
  localparam int Q_SLOW = LANES + 1;
  localparam int Q_HEAD = LANES + 2;
  localparam int QUEUES = LANES + 3;
  typedef logic [3:0] free_t;                          // up to 8 places
  function automatic free_t size_of(input int q);
    return free_t'((q == Q_MEM) ? MEMQ : (q == Q_SLOW) ? SLOWQ : (q == Q_HEAD) ? HEADQ : ALUQ);
  endfunction
  // Not "+": Yosys would take a carry chain for it.
  function automatic rob_t plus1(input rob_t p);
    logic carry;
    carry = 1'b1;
    for (int i = 0; i <= int'(ROB_W); i++) begin
      plus1[i] = p[i] ^ carry;
      carry &= p[i];
    end
  endfunction
  // The next place in the window. Behind the last one the lap bit changes.
  function automatic rob_t after(input rob_t p);
    after = (p[ROB_W-1:0] == ROB_W'(PLACES - 1)) ? {!p[ROB_W], ROB_W'(0)} : plus1(p);
  endfunction
  function automatic free_t minus1(input free_t n);
    return ~free_t'(plus1(~rob_t'(n)));
  endfunction

  // Both rings: the next free place is at give, the oldest one that has to
  // come back at take. A flush sets give back to take.
  rob_t               rob_give_q, rob_take_q;
  store_t             store_give_q, store_take_q;      // take: the oldest store that has not committed
  free_t [QUEUES-1:0] free_q;                          // free places of each queue,
  logic  [QUEUES-1:0] gone_q;                          // and one more in the next cycle,
  logic  [LANES-1:0]  gone2_q;                         // or two
  logic               wrong_q;                         // closed until the flush
  logic               stop_q;                          // closed until the last stop instruction is over
  logic               bar_q;                           // closed for loads until the last access of the head is over
  rob_t               bar_rob_q;
  logic               first_q;                         // the next instruction is done again: flush_t.to_head
  logic [5:0]         fill_q;                          // after the reset: fills the tables

  // ---- What wants to go in ----
  dec_t [LANES-1:0] d;
  logic             irq;                               // the marker comes before lane 0
  assign irq = irq_i && !first_q;
  always_comb begin
    d = dec_i;
    if (first_q && (dec_i[0].unit inside {U_LOAD, U_STORE})) begin
      d[0].unit = U_HEAD;
      d[0].bars = 1'b1;
    end
    if (irq) begin
      for (int l = 1; l < LANES; l++) d[l].valid = 1'b0;
      d[0].unit = U_STOP;
      d[0].op = OP_W'(STOP_IRQ);
      {d[0].bars, d[0].safe, d[0].uses1, d[0].uses2, d[0].uses3, d[0].writes} = '0;
    end
  end

  // ---- Which queue ----
  // Of the ALU queues the emptier one, of equal ones the last. Each of them
  // takes one instruction per cycle, and only the first one takes branches.
  logic  [LANES-1:0][QUEUES-1:0] to;                   // one-hot. 0: it needs none, or no ALU queue is left
  logic  [LANES-1:0]             for_alu;
  bank_t [LANES-1:0]             alu;                  // that queue
  always_comb begin
    to = '0;
    for (int l = 0; l < LANES; l++) begin
      logic [LANES-1:0] can;
      for_alu[l] = d[l].unit inside {U_ALU, U_BRANCH};
      for (int a = 0; a < LANES; a++) begin
        can[a] = for_alu[l] && ((a == 0) || (d[l].unit == U_ALU));
        for (int m = 0; m < l; m++) if (to[m][a]) can[a] = 1'b0;
      end
      alu[l] = '0;
      for (int a = 0; a < LANES; a++) begin
        to[l][a] = can[a];
        for (int b = 0; b < LANES; b++)
          if (can[b] && ((b > a) ? free_q[b] >= free_q[a] : (b < a) && (free_q[b] > free_q[a])))
            to[l][a] = 1'b0;
        if (to[l][a]) alu[l] = BANK_W'(a);
      end
      to[l][Q_MEM] = d[l].unit inside {U_LOAD, U_STORE};
      to[l][Q_SLOW] = d[l].unit == U_SLOW;
      to[l][Q_HEAD] = d[l].unit inside {U_HEAD, U_STOP};
    end
  end

  // ---- What commits ----
  rob_t                   rob_take;
  store_t                 store_take;
  logic [LANES-1:0]       com_x;
  logic [LANES-1:0][4:0]  com_name;
  logic                   com_f;                       // at most one per cycle, too
  logic [4:0]             com_name_f;
  always_comb begin
    rob_take = rob_take_q;
    store_take = store_take_q;
    com_f = 1'b0;
    com_name_f = '0;
    for (int l = 0; l < LANES; l++) begin
      com_x[l] = commit_i[l].valid && commit_i[l].writes && !commit_i[l].fpd;
      com_name[l] = commit_i[l].rd;
      if (commit_i[l].valid) begin
        rob_take = after(rob_take);
        if (commit_i[l].is_store) store_take = store_t'(plus1(rob_t'(store_take)));
        if (commit_i[l].writes && commit_i[l].fpd) begin
          com_f = 1'b1;
          com_name_f |= commit_i[l].rd;
        end
      end
    end
  end

  // ---- What goes in: it has all it needs, and all before it go, too ----
  logic   [LANES-1:0] go;
  rob_t   [LANES:0]   rob;                             // the place of each lane, and the one behind the last lane's
  store_t [LANES:0]   store;
  logic               empty;
  assign empty = rob_give_q == rob_take_q;
  always_comb begin
    logic closed, rob_full, store_full;
    closed = !fill_q[5] || flush_i.valid || wrong_q || stop_q;
    rob_full = 1'b0;
    store_full = 1'b0;
    rob = {(LANES+1){rob_give_q}};
    store = {(LANES+1){store_give_q}};
    for (int l = 0; l < LANES; l++) begin
      rob_full |= rob[l] == {!rob_take_q[ROB_W], rob_take_q[ROB_W-1:0]};
      rob[l+1] = after(rob[l]);
      store[l+1] = store[l];
      if (d[l].unit == U_STORE) begin
        store_full |= store[l] == {!left_i.store[STORE_W], left_i.store[STORE_W-1:0]};
        store[l+1] = store_t'(plus1(rob_t'(store[l])));
      end
      go[l] = d[l].valid && !closed && !rob_full && !store_full &&
              !((d[l].unit == U_LOAD) && bar_q) && !(for_alu[l] && (to[l] == '0));
      for (int q = 0; q < QUEUES; q++) begin
        free_t left;
        left = free_q[q];
        for (int m = 0; m < l; m++) if (to[m][q]) left = minus1(left);
        if (to[l][q] && (left == '0)) go[l] = 1'b0;
      end
      for (int m = 0; m < l; m++)
        if (!go[m] || (d[m].unit == U_STOP) || (d[m].bars && (d[l].unit == U_LOAD)) ||
            (d[m].writes && d[m].fpd && d[l].writes && d[l].fpd))  // one f register per cycle
          go[l] = 1'b0;
    end
  end
  assign take_o = irq ? '0 : go;

  // ---- Registers ----
  logic  [LANES-1:0]           wants_x, wants_f;
  logic  [LANES-1:0][4:0]      name;                   // of the result
  logic  [4:0]                 name_f;
  bank_t [LANES-1:0]           bank;                   // who writes it
  tag_t  [LANES-1:0]           new_x;
  tag_t                        new_f;
  logic  [LANES-1:0][2:0]      fp;                     // class and name of each source
  logic  [LANES-1:0][2:0][4:0] names;
  logic  [LANES-1:0][1:0][4:0] names_x;
  tag_t  [LANES-1:0][1:0]      from_x;
  bank_t [LANES-1:0][1:0]      bank_x;
  tag_t  [LANES-1:0][2:0]      from_f;
  always_comb begin
    name_f = '0;
    for (int l = LANES - 1; l >= 0; l--) begin
      wants_x[l] = d[l].writes && !d[l].fpd;
      wants_f[l] = d[l].writes && d[l].fpd;
      name[l] = d[l].rd;
      if (wants_f[l]) name_f = d[l].rd;                // the first one: a second one does not go
      bank[l] = for_alu[l] ? alu[l] : BANK_W'(BANK_L);
      fp[l] = {1'b1, d[l].fp2, d[l].fp1};
      names[l] = {d[l].rs3, d[l].rs2, d[l].rs1};
      names_x[l] = names[l][1:0];
    end
  end
  slop_ooo_map #(.LANES(NUM_LANES), .READS(2 * NUM_LANES), .PLACES(PLACES)) u_x (
      .clk_i, .rst_ni, .fill_i(!fill_q[5]), .fill_no_i(fill_q[4:0]), .wants_i(wants_x),
      .go_i(go), .name_i(name), .bank_i(bank), .new_o(new_x), .read_i(names_x), .from_o(from_x),
      .from_bank_o(bank_x), .com_i(com_x), .com_name_i(com_name), .flush_i(flush_i.valid));
  // Only the load pipe writes f registers. So nobody asks who, and the memory
  // for it goes away.
  /* verilator lint_off PINCONNECTEMPTY */
  slop_ooo_map #(.LANES(1), .READS(3 * NUM_LANES), .PLACES(PLACES)) u_f (
      .clk_i, .rst_ni, .fill_i(!fill_q[5]), .fill_no_i(fill_q[4:0]), .wants_i(wants_f != '0),
      .go_i((wants_f & go) != '0), .name_i(name_f), .bank_i(BANK_W'(BANK_L)), .new_o(new_f),
      .read_i(names), .from_o(from_f), .from_bank_o(), .com_i(com_f), .com_name_i(com_name_f),
      .flush_i(flush_i.valid));
  /* verilator lint_on PINCONNECTEMPTY */

  // ---- What goes out ----
  uop_t [LANES-1:0] uop, uop_q;
  logic [LANES-1:0] valid_q;
  always_comb
    for (int l = 0; l < LANES; l++) begin
      uop[l].d = d[l];
      uop[l].lane = alu[l];
      uop[l].rob = rob[l];
      uop[l].store = store[l];
      uop[l].dst = '{fp: d[l].fpd, bank: bank[l], tag: d[l].fpd ? new_f : new_x[l]};
      for (int s = 0; s < 3; s++) begin
        uop[l].src[s].used = (s == 0) ? d[l].uses1 : (s == 1) ? d[l].uses2 : d[l].uses3;
        uop[l].src[s].pair = 1'b0;
        uop[l].src[s].from = fp[l][s] ? '{fp: 1'b1, bank: BANK_W'(BANK_L), tag: from_f[l][s]}
                                      : '{fp: 1'b0, bank: bank_x[l][s[0]], tag: from_x[l][s[0]]};
        for (int m = 0; m < l; m++)
          if (d[m].writes && (d[m].fpd == fp[l][s]) && (d[m].rd == names[l][s])) begin
            uop[l].src[s].pair = 1'b1;
            uop[l].src[s].from = uop[m].dst;
          end
      end
    end
  always_ff @(posedge clk_i) uop_q <= uop;
  always_comb begin
    uop_o = uop_q;
    for (int l = 0; l < LANES; l++) uop_o[l].d.valid = valid_q[l];
  end

  // ---- State ----
  free_t [QUEUES-1:0] free;
  logic  [QUEUES-1:0] gone;
  logic  [LANES-1:0]  gone2;
  always_comb begin
    gone = '0;
    gone2 = '0;
    for (int a = 0; a < LANES; a++) begin
      gone[a] = places_i.gone[a] != '0;
      for (int i = 1; i < int'(ALUQ); i++)
        for (int j = 0; j < i; j++) if (places_i.gone[a][i] && places_i.gone[a][j]) gone2[a] = 1'b1;
    end
    gone[Q_MEM] = mem_gone_i;
    gone[Q_SLOW] = slow_gone_i;
    gone[Q_HEAD] = head_gone_i;
    for (int q = 0; q < QUEUES; q++) begin
      free[q] = gone_q[q] ? free_t'(plus1(rob_t'(free_q[q]))) : free_q[q];
      if ((q < LANES) && gone2_q[q%LANES]) free[q] = free_t'(plus1(rob_t'(free[q])));
      for (int l = 0; l < LANES; l++) if (go[l] && to[l][q]) free[q] = minus1(free[q]);
    end
  end
  always_ff @(posedge clk_i)
    for (int l = 0; l < LANES; l++) if (go[l] && (d[l].bars || (d[l].unit == U_STOP))) bar_rob_q <= rob[l];
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      fill_q <= '0;
      valid_q <= '0;
      empty_o <= 1'b0;
      rob_give_q <= '0;
      rob_take_q <= '0;
      store_give_q <= '0;
      store_take_q <= '0;
      gone_q <= '0;
      gone2_q <= '0;
      for (int q = 0; q < QUEUES; q++) free_q[q] <= size_of(q);
      {wrong_q, stop_q, bar_q, first_q} <= '0;
    end else begin
      if (!fill_q[5]) fill_q <= fill_q + 6'd1;
      valid_q <= go;
      empty_o <= empty && !dec_i[0].valid;
      rob_take_q <= rob_take;
      store_take_q <= store_take;
      gone_q <= gone;
      gone2_q <= gone2;
      free_q <= free;
      if (resolve_i.valid && resolve_i.redirect) wrong_q <= 1'b1;
      if (over_i.valid && (over_i.rob == bar_rob_q)) {stop_q, bar_q} <= '0;
      for (int l = 0; l < LANES; l++)
        if (go[l]) begin
          rob_give_q <= rob[l+1];
          store_give_q <= store[l+1];
          first_q <= 1'b0;
          if (d[l].unit == U_STOP) stop_q <= 1'b1;
          if (d[l].bars) bar_q <= 1'b1;
        end
      // The window is empty from now on. Of all that was said in this cycle
      // only the commits count.
      if (flush_i.valid) begin
        rob_give_q <= rob_take;
        store_give_q <= store_take;
        gone_q <= '0;
        gone2_q <= '0;
        for (int q = 0; q < QUEUES; q++) free_q[q] <= size_of(q);
        {wrong_q, stop_q, bar_q} <= '0;
        first_q <= flush_i.steer && flush_i.to_head;
      end
    end

`ifndef SYNTHESIS
  // Nobody gets a place that is not free. One in the reorder buffer is free in
  // the cycle after its commit, not in it. The rest is what others have to
  // keep to.
  logic [WINDOW-1:0]  chk_taken;
  free_t [QUEUES-1:0] chk_in;                          // instructions in each queue
  free_t [QUEUES-1:0] chk_out;                         // leave it now
  always_comb
    for (int q = 0; q < QUEUES; q++)
      chk_out[q] = (q < LANES) ? free_t'($countones(places_i.gone[q%LANES])) : free_t'(gone[q]);
  initial
    if ((PLACES != 1 << $clog2(PLACES)) || (NUM_STORES != 1 << STORE_W) || (NUM_LANES > 2))
      $error("slop_ooo_rename: not made for these sizes");
  always @(posedge clk_i or negedge rst_ni) begin : chk
    rob_t  at;
    free_t in;
    if (!rst_ni) begin
      chk_taken <= '0;
      chk_in <= '0;
    end else begin
      at = rob_take_q;
      for (int l = 0; l < LANES; l++) begin
        if (commit_i[l].valid) begin
          if (!chk_taken[at[ROB_W-1:0]]) $error("slop_ooo_rename: a commit, but the window is empty");
          chk_taken[at[ROB_W-1:0]] <= 1'b0;
          at = after(at);
        end
        if (go[l]) begin
          if (chk_taken[rob[l][ROB_W-1:0]])
            $error("slop_ooo_rename: this place in the reorder buffer is not free");
          chk_taken[rob[l][ROB_W-1:0]] <= 1'b1;
        end
        if ((l > 0) && dec_i[l].valid && !dec_i[l-1].valid)
          $error("slop_ooo_rename: a group with a gap");
        if (go[l] && d[l].writes && (d[l].fpd ? for_alu[l] : (d[l].rd == '0)))
          $error("slop_ooo_rename: an ALU writes no f register, and nobody writes x0");
      end
      if (flush_i.valid) chk_taken <= '0;
      for (int q = 0; q < QUEUES; q++) begin
        in = chk_in[q];
        if ((chk_out[q] > in) && !flush_i.valid)
          $error("slop_ooo_rename: an instruction leaves queue %0d, but it is empty", q);
        if (free_q[q] + free_t'(gone_q[q]) + free_t'((q < LANES) && gone2_q[q%LANES]) + in != size_of(q))
          $error("slop_ooo_rename: a place of queue %0d is lost", q);
        for (int l = 0; l < LANES; l++) if (go[l] && to[l][q]) in++;
        if (in > size_of(q)) $error("slop_ooo_rename: queue %0d is full", q);
        chk_in[q] <= flush_i.valid ? '0 : in - chk_out[q];
      end
      if ((store_t'(store_give_q - left_i.store) > store_t'(NUM_STORES)) ||
          (store_t'(store_take_q - left_i.store) > store_t'(NUM_STORES)))
        $error("slop_ooo_rename: a place in the store queue is not free");
      if (commit_i[0].valid && commit_i[0].writes && commit_i[0].fpd &&
          commit_i[LANES-1].valid && commit_i[LANES-1].writes && commit_i[LANES-1].fpd && (LANES > 1))
        $error("slop_ooo_rename: two f registers in one commit");
    end
  end
`endif
endmodule
`default_nettype wire
