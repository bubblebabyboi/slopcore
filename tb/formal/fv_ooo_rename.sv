// slop_ooo_rename: every source gets the register of the last instruction
// before it that writes it, also after a flush; a new register is used by
// nobody else, so none is ever lost; and nobody gets a place that is not free.
//
// One name and one register are watched, any ones, chosen freely during the
// first reset, for x and f alike. The harness has a window of its own: who is
// in it, oldest first, and which registers they got. It says what commits next.
//
// Assumptions, all on inputs and built in by gating them:
//   - the lanes of dec_i have no gap, nobody writes x0, and no ALU an f register
//   - instructions commit in order, with at most one f register per cycle, and
//     not as long as their CSR, or their access for which loads wait, is not over
//   - such accesses come to an end in program order
//   - only what is in a queue can leave it, and only stores that have
//     committed free their places
//
// Pull requests prove it for 8 places and 40 registers of each kind, main also
// for the real 32 and 64 (LARGE=1).
`default_nettype none

// The registers of one class.
module fv_ooo_regs import slop_ooo_pkg::*; #(
    parameter bit ZERO   = 1'b0,               // name 0 is x0
    parameter int PLACES = 32                  // a power of two
) (
    input  wire                             clk_i,
    input  wire                             rst_ni,
    input  wire        [4:0]                reg_n_i,
    input  wire tag_t                       phys_n_i,
    input  wire        [NUM_LANES-1:0]      in_i,       // goes in and writes
    input  wire        [NUM_LANES-1:0][4:0] rd_i,
    input  wire tag_t  [NUM_LANES-1:0]      new_i,
    input  wire bank_t [NUM_LANES-1:0]      bank_i,
    input  wire        [NUM_LANES-1:0]      com_i,      // commits and writes
    input  wire                             flush_i,
    output logic       [NUM_LANES-1:0][4:0] com_rd_o,
    output tag_t       [NUM_LANES-1:0]      now_o,      // what reg_n stands for, before each lane
    output bank_t      [NUM_LANES-1:0]      now_bank_o,
    output logic                            new_ok_o,
    output logic       [$clog2(PLACES):0]   give_o,     // counts the writers
    output logic       [$clog2(PLACES):0]   take_o,
    // The inside of the circuit, and what is true there.
    input  wire        [5:0]                fill_i,
    input  wire tag_t  [31:0]               cmap_i,
    input  wire tag_t  [31:0]               smap_i,
    input  wire bank_t [31:0]               cbank_i,
    input  wire bank_t [31:0]               sbank_i,
    input  wire        [31:0]               spec_i,
    input  wire tag_t  [PLACES-1:0]         spare_i,
    input  wire bank_t [PLACES-1:0]         bank_q_i,
    output logic                            list_ok_o,
    output logic                            once_ok_o,
    output logic                            map_ok_o,
    output logic                            fresh_ok_o  // as after the reset
);
  localparam int LANES = int'(NUM_LANES);
  localparam int RINGS = ZERO ? LANES : 1;     // RAMs that the ring is made of
  localparam int AT_W = $clog2(PLACES);
  typedef logic [AT_W-1:0] spot_t;             // unsigned: a cast to a width alone keeps the sign
  typedef logic [AT_W:0]   count_t;            // with the lap
  logic [PLACES-1:0][4:0] list_rd;             // those in the window, by number
  tag_t  [PLACES-1:0]     list_tag;
  bank_t [PLACES-1:0]     list_bank;
  count_t                 give_q, take_q, count;
  tag_t                   done_q, now_q;       // reg_n: after the last commit, after the newest one
  bank_t                  done_bank_q, now_bank_q;
  count_t [LANES:0]       give, take;
  tag_t  [LANES:0]        now;
  bank_t [LANES:0]        now_bank;
  // phys_n belongs to name at_reg after the last commit, or has a place in the ring.
  logic                   at_done_q, at_done;
  logic [4:0]             at_reg_q, at_reg;
  spot_t                  at_slot_q, at_slot;
  assign count = give_q - take_q;
  assign give_o = give_q;
  assign take_o = take_q;
  always_comb begin
    logic used;
    used = at_done_q || (count_t'({1'b0, at_slot_q - take_q[AT_W-1:0]}) < count);
    new_ok_o = 1'b1;
    give = {(LANES+1){give_q}};
    now = {(LANES+1){now_q}};
    now_bank = {(LANES+1){now_bank_q}};
    for (int l = 0; l < LANES; l++) begin
      give[l+1] = give[l] + count_t'(in_i[l]);
      now[l+1] = now[l];
      now_bank[l+1] = now_bank[l];
      now_o[l] = now[l];
      now_bank_o[l] = now_bank[l];
      if (in_i[l]) begin
        if (rd_i[l] == reg_n_i) begin
          now[l+1] = new_i[l];
          now_bank[l+1] = bank_i[l];
        end
        if (used && (new_i[l] == phys_n_i)) new_ok_o = 1'b0;
        if (new_i[l] == phys_n_i) used = 1'b1;
      end
    end
  end
  always_comb begin
    take = {(LANES+1){take_q}};
    at_done = at_done_q;
    at_reg = at_reg_q;
    at_slot = at_slot_q;
    for (int l = 0; l < LANES; l++) begin
      com_rd_o[l] = list_rd[take[l][AT_W-1:0]];
      take[l+1] = take[l] + count_t'(com_i[l]);
      if (com_i[l]) begin
        if (list_tag[take[l][AT_W-1:0]] == phys_n_i) begin
          at_done = 1'b1;
          at_reg = com_rd_o[l];
        end else if (at_done && (at_reg == com_rd_o[l])) begin
          at_done = 1'b0;
          at_slot = take[l][AT_W-1:0];
        end
      end
    end
  end
  tag_t  done;
  bank_t done_bank;
  always_comb begin
    done = done_q;
    done_bank = done_bank_q;
    for (int l = 0; l < LANES; l++)
      if (com_i[l] && (com_rd_o[l] == reg_n_i)) begin
        done = list_tag[take[l][AT_W-1:0]];
        done_bank = list_bank[take[l][AT_W-1:0]];
      end
  end
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      give_q <= '0;
      take_q <= '0;
      done_q <= tag_t'(reg_n_i);
      now_q <= tag_t'(reg_n_i);
      done_bank_q <= ZERO ? '0 : BANK_W'(BANK_L);
      now_bank_q <= ZERO ? '0 : BANK_W'(BANK_L);
      at_done_q <= phys_n_i < 6'd32;
      at_reg_q <= phys_n_i[4:0];
      at_slot_q <= phys_n_i[AT_W-1:0];
    end else begin
      take_q <= take[LANES];
      give_q <= flush_i ? take[LANES] : give[LANES];
      done_q <= done;
      done_bank_q <= done_bank;
      now_q <= flush_i ? done : now[LANES];
      now_bank_q <= flush_i ? done_bank : now_bank[LANES];
      at_done_q <= at_done;
      at_reg_q <= at_reg;
      at_slot_q <= at_slot;
      for (int l = 0; l < LANES; l++)
        if (in_i[l]) begin
          list_rd[give[l][AT_W-1:0]] <= rd_i[l];
          list_tag[give[l][AT_W-1:0]] <= new_i[l];
          list_bank[give[l][AT_W-1:0]] <= bank_i[l];
        end
    end
  // The tables are filled row by row after the reset.
  always_comb begin
    list_ok_o = 1'b1;
    once_ok_o = 1'b1;
    for (int i = 0; i < PLACES; i++) begin
      if (count_t'({1'b0, spot_t'(i) - take_q[AT_W-1:0]}) < count)
        list_ok_o &= (list_tag[i] == spare_i[i]) &&
                     (ZERO ? (list_bank[i] == bank_q_i[i]) && (list_rd[i] != '0) : list_bank[i] == BANK_W'(BANK_L)) && ((list_rd[i] != reg_n_i) || spec_i[reg_n_i]);
      if (i / RINGS < int'(fill_i))
        once_ok_o &= (spare_i[i] == phys_n_i) == (!at_done_q && (at_slot_q == spot_t'(i)));
    end
    for (int n = 0; n < 32; n++)
      if (n < int'(fill_i)) once_ok_o &= (cmap_i[n] == phys_n_i) == (at_done_q && (at_reg_q == 5'(n)));
    map_ok_o = !(ZERO && (reg_n_i == '0)) || !spec_i[0];
    if (spec_i[reg_n_i])
      map_ok_o &= (smap_i[reg_n_i] == now_q) && (!ZERO || (sbank_i[reg_n_i] == now_bank_q));
    else map_ok_o &= (now_q == done_q) && (now_bank_q == done_bank_q);
    if (6'(reg_n_i) < fill_i)
      map_ok_o &= (cmap_i[reg_n_i] == done_q) && (!ZERO || (cbank_i[reg_n_i] == done_bank_q));
    if (!ZERO) map_ok_o &= (now_bank_q == BANK_W'(BANK_L)) && (done_bank_q == BANK_W'(BANK_L));
    fresh_ok_o = (give_q == '0) && (take_q == '0) && !spec_i[reg_n_i] && (done_q == tag_t'(reg_n_i)) &&
                 (done_bank_q == (ZERO ? '0 : BANK_W'(BANK_L))) && (at_done_q == (phys_n_i < 6'd32)) &&
                 (at_reg_q == phys_n_i[4:0]) && (at_slot_q == phys_n_i[AT_W-1:0]);
  end
endmodule

module fv_ooo_rename import slop_ooo_pkg::*; #(
    parameter int PLACES = 32                    // a power of two
) (
    input wire                           clk_i,
    input wire                           rst_ni,
    input wire dec_t   [NUM_LANES-1:0]   dec_i,
    input wire                           irq_i,
    input wire         [NUM_LANES-1:0]   com_i,        // this lane commits
    input wire                           flush_i,
    input wire                           steer_i,
    input wire                           to_head_i,
    input wire resolve_t                 resolve_i,
    input wire         [NUM_LANES+2:0]   leaves_i,     // one leaves this queue,
    input wire         [NUM_LANES-1:0]   also_i,       // and a second one this ALU queue
    input wire                           written_i,    // a store is in the cache
    input wire                           over_i,
    input wire         [4:0]             reg_n_i,
    input wire tag_t                     phys_n_i
);
  localparam int LANES = int'(NUM_LANES);
  localparam int QUEUES = LANES + 3;             // the ALUs, then memory, slow units, head
  localparam int AT_W = $clog2(PLACES);
  typedef logic [AT_W-1:0] spot_t;               // unsigned: a cast to a width alone keeps the sign of i
  typedef logic [AT_W:0]   place_t;              // with the lap
  function automatic rob_t rob_of(input place_t p);
    return {p[AT_W], ROB_W'(p[AT_W-1:0])};
  endfunction
  typedef logic [4:0] count_t;
  function automatic count_t size_of(input int q);
    return count_t'((q < LANES) ? ALUQ : (q == LANES) ? MEMQ : (q == LANES + 1) ? SLOWQ : HEADQ);
  endfunction

  logic       started = 1'b0;
  logic [4:0] reg_n, reg_q;
  tag_t       phys_n, phys_q;
  assign reg_n = started ? reg_q : reg_n_i;
  assign phys_n = started ? phys_q : (int'(phys_n_i) < 32 + PLACES) ? phys_n_i : '0;   // one that is there
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    reg_q <= reg_n;
    phys_q <= phys_n;
  end

  // ---- The window ----
  typedef struct packed {
    logic   writes, fpd, is_store;
    place_t   rob;                                 // its place, with the lap
    place_t   x, f;                                // writers before it
    store_t store;                               // stores before it
  } who_t;
  who_t [PLACES-1:0]        who;
  logic [PLACES-1:0]        in_window_q;         // who counts
  logic [PLACES-1:0]        waits_q;             // an access or CSR that is not over: nothing goes in behind a CSR
  place_t                     give_q, take_q, count;
  store_t                   s_give_q, s_take_q, s_left_q;  // stores: given out, committed, written
  count_t [QUEUES-1:0]      in_q;                // how many are in each queue
  count_t [QUEUES-1:0]      left_q;              // so many left it in the last cycle
  logic                     wrong_q, stop_q, first_q;
  logic                     stop_over_q;         // in the last cycle a stop instruction was over
  spot_t                    stop_at_q;           // the last one
  assign count = give_q - take_q;

  // ---- Inputs ----
  dec_t    [LANES-1:0]      dec, d;              // from decode; what goes in
  logic    [LANES-1:0]      com, com_x, com_f, go, take;
  commit_t [LANES-1:0]      commit;
  place_t    [LANES:0]        com_at;
  store_t                   s_take;
  logic    [LANES-1:0][4:0] rd_x, rd_f;
  count_t  [QUEUES-1:0]     leaves;
  logic                     marker, over, empty;
  logic    [AT_W-1:0]      over_at;
  flush_t                   flush;
  places_t                  places;
  mem_left_t                left;
  head_runs_t               runs;
  uop_t    [LANES-1:0]      uop;
  assign marker = irq_i && !first_q && dec[0].valid;
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      dec[l] = dec_i[l];
      if (l > 0) dec[l].valid = dec_i[l].valid && dec[l-1].valid;
      if (dec_i[l].unit != U_HEAD) dec[l].alu = (dec_i[l].unit == U_ALU) || (dec_i[l].unit == U_BRANCH);
      if (dec_i[l].fpd ? dec[l].alu : dec_i[l].rd == '0)
        dec[l].writes = 1'b0;
    end
    // What the design says of the marker, and of an instruction that is done again.
    d = dec;
    if (marker) begin
      d[0].unit = U_STOP;
      d[0].op = OP_W'(STOP_IRQ);
      d[0].bars = 1'b0;
      d[0].safe = 1'b0;
      d[0].alu = 1'b0;
      d[0].uses1 = 1'b0;
      d[0].uses2 = 1'b0;
      d[0].uses3 = 1'b0;
      d[0].writes = 1'b0;
    end else if (first_q && ((dec[0].unit == U_LOAD) || (dec[0].unit == U_STORE))) begin
      d[0].unit = U_HEAD;
      d[0].bars = 1'b1;
    end
  end
  always_comb begin
    logic f_seen;
    f_seen = 1'b0;
    com_at = {(LANES+1){take_q}};
    s_take = s_take_q;
    for (int l = 0; l < LANES; l++) begin
      who_t w;
      w = who[com_at[l][AT_W-1:0]];
      com[l] = com_i[l] && (com_at[l] != give_q) && !waits_q[com_at[l][AT_W-1:0]] &&
               !(f_seen && w.writes && w.fpd);
      if (l > 0) com[l] &= com[l-1];
      com_x[l] = com[l] && w.writes && !w.fpd;
      com_f[l] = com[l] && w.writes && w.fpd;
      f_seen |= com_f[l];
      com_at[l+1] = com_at[l] + place_t'(com[l]);
      s_take += store_t'(com[l] && w.is_store);
      commit[l] = '{valid: com[l], writes: w.writes, fpd: w.fpd,
                    rd: w.fpd ? rd_f[l] : rd_x[l],
                    is_store: w.is_store, is_branch: 1'b0, is_load: 1'b0, is_call: 1'b0};
    end
  end
  always_comb begin
    logic found;
    logic [AT_W-1:0] at;
    found = 1'b0;
    over_at = '0;
    for (int i = 0; i < PLACES; i++) begin
      at = take_q[AT_W-1:0] + spot_t'(i);
      if (!found && waits_q[at]) begin
        found = 1'b1;
        over_at = at;
      end
    end
    over = over_i && found;
  end
  always_comb begin
    for (int q = 0; q < QUEUES; q++) begin
      leaves[q] = count_t'(leaves_i[q] && ((in_q[q] != '0) || flush_i));
      if (q < LANES) leaves[q] += count_t'(also_i[q] && leaves_i[q] && ((in_q[q] > count_t'(1)) || flush_i));
    end
    places = '0;
    for (int a = 0; a < LANES; a++) places.gone[a][1:0] = {leaves[a] == count_t'(2), leaves[a] != '0};
    left = '0;
    left.store = s_left_q;
    flush = '0;
    flush.valid = flush_i;
    flush.steer = steer_i;
    flush.to_head = to_head_i;                   // without steer it means nothing
    runs.valid = over;
    runs.rob = rob_of(take_q + place_t'(spot_t'(over_at - take_q[AT_W-1:0])));
  end
  slop_ooo_rename #(.PLACES(PLACES)) dut (
      .clk_i, .rst_ni, .dec_i(dec), .take_o(take), .uop_o(uop), .empty_o(empty), .irq_i,
      .commit_i(commit), .flush_i(flush), .resolve_i, .places_i(places), .left_i(left),
      .mem_gone_i(leaves[LANES][0]), .slow_gone_i(leaves[LANES+1][0]), .head_gone_i(leaves[LANES+2][0]),
      .over_i(runs));

  // ---- What goes in. The outputs have to say the same one cycle later ----
  logic   [LANES-1:0]             in_x, in_f;
  logic   [LANES-1:0][4:0]        rd;
  tag_t   [LANES-1:0]             new_f, now_x, now_f;
  bank_t  [LANES-1:0]             bank, now_bank_x, now_bank_f;
  logic   [LANES-1:0][QUEUES-1:0] to;
  place_t   [LANES:0]               at;
  store_t [LANES:0]               s_at;
  place_t                           x_give, x_take, f_give, f_take;
  assign go = dut.go;
  always_comb begin
    at = {(LANES+1){give_q}};
    s_at = {(LANES+1){s_give_q}};
    for (int l = 0; l < LANES; l++) begin
      in_x[l] = go[l] && d[l].writes && !d[l].fpd;
      in_f[l] = go[l] && d[l].writes && d[l].fpd;
      rd[l] = d[l].rd;
      new_f[l] = dut.new_f;
      to[l] = '0;
      bank[l] = BANK_W'(BANK_L);
      case (d[l].unit)
        U_ALU, U_BRANCH: begin
          for (int a = 0; a < LANES; a++) to[l][a] = go[l] && (dut.alu[l] == bank_t'(a));
          bank[l] = dut.alu[l];
        end
        U_LOAD, U_STORE: to[l][LANES] = go[l];
        U_SLOW: to[l][LANES+1] = go[l];
        U_HEAD, U_STOP: to[l][LANES+2] = go[l];
        default: ;
      endcase
      if (d[l].alu) begin
        for (int a = 0; a < LANES; a++) to[l][a] = go[l] && (dut.alu[l] == bank_t'(a));
        bank[l] = dut.alu[l];
      end
      at[l+1] = at[l] + place_t'(go[l]);
      s_at[l+1] = s_at[l] + store_t'(go[l] && (d[l].unit == U_STORE));
    end
  end
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      give_q <= '0;
      take_q <= '0;
      s_give_q <= '0;
      s_take_q <= '0;
      s_left_q <= '0;
      in_q <= '0;
      left_q <= '0;
      waits_q <= '0;
      in_window_q <= '0;
      {wrong_q, stop_q, first_q, stop_over_q} <= '0;
    end else begin
      take_q <= com_at[LANES];
      give_q <= flush_i ? com_at[LANES] : at[LANES];
      s_take_q <= s_take;
      s_give_q <= flush_i ? s_take : s_at[LANES];
      if (written_i && (s_left_q != s_take_q)) s_left_q <= s_left_q + store_t'(1);
      left_q <= flush_i ? '0 : leaves;
      wrong_q <= !flush_i && (wrong_q || (resolve_i.valid && resolve_i.redirect));
      stop_over_q <= stop_q && over && (over_at == stop_at_q);
      if (over && (over_at == stop_at_q)) stop_q <= 1'b0;
      if (over) waits_q[over_at] <= 1'b0;
      for (int l = 0; l < LANES; l++) if (com[l]) in_window_q[com_at[l][AT_W-1:0]] <= 1'b0;
      for (int l = 0; l < LANES; l++)
        if (go[l]) begin
          who[at[l][AT_W-1:0]] <= '{writes: d[l].writes, fpd: d[l].fpd, is_store: d[l].unit == U_STORE,
                                     rob: at[l],
                                     x: x_give + place_t'((l > 0) && in_x[0]),
                                     f: f_give + place_t'((l > 0) && in_f[0]), store: s_at[l]};
          waits_q[at[l][AT_W-1:0]] <= d[l].bars || (d[l].unit == U_STOP);
          in_window_q[at[l][AT_W-1:0]] <= 1'b1;
          if (d[l].unit == U_STOP) begin
            stop_q <= 1'b1;
            stop_at_q <= at[l][AT_W-1:0];
          end
          first_q <= 1'b0;
        end
      for (int q = 0; q < QUEUES; q++) begin
        count_t n;
        n = in_q[q] - leaves[q];
        for (int l = 0; l < LANES; l++) n += count_t'(to[l][q]);
        in_q[q] <= flush_i ? '0 : n;
      end
      if (flush_i) begin
        waits_q <= '0;
        in_window_q <= '0;
        stop_q <= 1'b0;
        first_q <= steer_i && to_head_i;
      end
    end

  // ---- The registers ----
  tag_t  [31:0]       cmap_x, smap_x, cmap_f, smap_f;
  bank_t [31:0]       cbank_x, sbank_x, cbank_f, sbank_f;
  tag_t  [PLACES-1:0] spare_x, spare_f;
  bank_t [PLACES-1:0] bank_x, bank_f;
  logic               new_x_ok, new_f_ok;
  logic  [1:0]        list_ok, once_ok, map_ok, fresh_ok;
  localparam int NAME_W = $bits(bank_t) + $bits(tag_t);
  for (genvar n = 0; n < 32; n++) begin : g_name
    logic [NAME_W:0] ca, cb, sa, sb;
    assign ca = dut.u_x.u_cmap.g_two.a_q[n];
    assign cb = dut.u_x.u_cmap.g_two.b_q[n];
    assign sa = dut.u_x.u_smap.g_two.a_q[n];
    assign sb = dut.u_x.u_smap.g_two.b_q[n];
    assign {cbank_x[n], cmap_x[n]} = NAME_W'((ca[NAME_W] ^ cb[NAME_W]) ? cb : ca);
    assign {sbank_x[n], smap_x[n]} = NAME_W'((sa[NAME_W] ^ sb[NAME_W]) ? sb : sa);
    assign {cbank_f[n], cmap_f[n]} = dut.u_f.u_cmap.g_one.a_q[n];
    assign {sbank_f[n], smap_f[n]} = dut.u_f.u_smap.g_one.a_q[n];
  end
  for (genvar i = 0; i < PLACES; i++) begin : g_place
    assign spare_x[i] = dut.u_x.g_ring[i%LANES].spare_q[i/LANES];
    assign bank_x[i] = dut.u_x.g_ring[i%LANES].bank_q[i/LANES];
    assign spare_f[i] = dut.u_f.g_ring[0].spare_q[i];
    assign bank_f[i] = dut.u_f.g_ring[0].bank_q[i];
  end
  fv_ooo_regs #(.ZERO(1'b1), .PLACES(PLACES)) u_regs_x (
      .clk_i, .rst_ni, .reg_n_i(reg_n), .phys_n_i(phys_n), .in_i(in_x), .rd_i(rd), .new_i(dut.new_x),
      .bank_i(bank), .com_i(com_x), .flush_i, .com_rd_o(rd_x), .now_o(now_x), .now_bank_o(now_bank_x),
      .new_ok_o(new_x_ok), .give_o(x_give), .take_o(x_take), .fill_i(dut.fill_q), .cmap_i(cmap_x),
      .smap_i(smap_x), .cbank_i(cbank_x), .sbank_i(sbank_x), .spec_i(dut.u_x.spec_q), .spare_i(spare_x),
      .bank_q_i(bank_x), .list_ok_o(list_ok[0]), .once_ok_o(once_ok[0]), .map_ok_o(map_ok[0]),
      .fresh_ok_o(fresh_ok[0]));
  fv_ooo_regs #(.ZERO(1'b0), .PLACES(PLACES)) u_regs_f (
      .clk_i, .rst_ni, .reg_n_i(reg_n), .phys_n_i(phys_n), .in_i(in_f), .rd_i(rd), .new_i(new_f),
      .bank_i(bank), .com_i(com_f), .flush_i, .com_rd_o(rd_f), .now_o(now_f), .now_bank_o(now_bank_f),
      .new_ok_o(new_f_ok), .give_o(f_give), .take_o(f_take), .fill_i(dut.fill_q), .cmap_i(cmap_f),
      .smap_i(smap_f), .cbank_i(cbank_f), .sbank_i(sbank_f), .spec_i(dut.u_f.spec_q), .spare_i(spare_f),
      .bank_q_i(bank_f), .list_ok_o(list_ok[1]), .once_ok_o(once_ok[1]), .map_ok_o(map_ok[1]),
      .fresh_ok_o(fresh_ok[1]));

  // ---- Promises ----
  // In the cycle in which something goes in.
  logic room_ok, wait_ok, group_ok;
  logic [LANES-1:0] can_go;                      // has all it needs, and so have those before it
  always_comb begin
    count_t n;
    room_ok = 1'b1;
    wait_ok = 1'b1;
    group_ok = 1'b1;
    for (int l = 0; l < LANES; l++)
      if (go[l]) begin
        // A place is free in the cycle after its commit, not in it.
        if (place_t'(at[l] - take_q) >= place_t'(PLACES)) room_ok = 1'b0;
        if ((d[l].unit == U_STORE) && (store_t'(s_at[l] - s_left_q) >= store_t'(NUM_STORES))) room_ok = 1'b0;
        if (flush_i || wrong_q || stop_q || !dec[l].valid) wait_ok = 1'b0;
        for (int m = 0; m < l; m++)
          if (!go[m] || (d[m].unit == U_STOP) || ((to[m] & to[l] & {{(QUEUES-LANES){1'b0}}, {LANES{1'b1}}}) != '0) ||
              (in_f[m] && in_f[l]) || marker) group_ok = 1'b0;
        if ((d[l].unit == U_BRANCH) && !to[l][0]) group_ok = 1'b0;
        if (d[l].alu && (int'(dut.alu[l]) >= LANES))
          group_ok = 1'b0;
      end
    for (int q = 0; q < QUEUES; q++) begin
      n = in_q[q] + left_q[q];
      for (int l = 0; l < LANES; l++) n += count_t'(to[l][q]);
      if (n > size_of(q)) room_ok = 1'b0;
    end
  end
  // Nobody waits without a reason. An ALU queue takes one per cycle, and only
  // one f register is given out.
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      logic room, head_room;                     // in its queue, and in that of the head for a vset*
      room = 1'b1;
      head_room = 1'b1;
      for (int q = 0; q < QUEUES; q++) begin
        logic   full;
        count_t n;
        full = 1'b0;
        n = in_q[q] + left_q[q];
        for (int m = 0; m < l; m++) begin
          full |= to[m][q] && (q < LANES);
          n += count_t'(to[m][q]);
        end
        full |= n >= size_of(q);
        if (d[l].alu && (d[l].unit == U_HEAD) && (q == LANES + 2) && full) head_room = 1'b0;
        case ((d[l].alu && (d[l].unit == U_HEAD)) ? U_ALU : d[l].unit)
          U_ALU: if (q == 0) room = !full; else if (q < LANES) room |= !full;
          U_BRANCH: if ((q == 0) && full) room = 1'b0;
          U_LOAD, U_STORE: if ((q == LANES) && full) room = 1'b0;
          U_SLOW: if ((q == LANES + 1) && full) room = 1'b0;
          U_HEAD, U_STOP: if ((q == LANES + 2) && full) room = 1'b0;
          default: ;
        endcase
      end
      can_go[l] = dec[l].valid && dut.fill_q[5] && room && head_room && !flush_i && !wrong_q &&
                  !stop_q && (place_t'(count + place_t'(l)) < place_t'(PLACES)) &&
                  !((d[l].unit == U_STORE) && (store_t'(s_at[l] - s_left_q) == store_t'(NUM_STORES)));
      for (int m = 0; m < l; m++)
        if (!can_go[m] || marker || (d[m].unit == U_STOP) ||
            (d[m].writes && d[m].fpd && d[l].writes && d[l].fpd)) can_go[l] = 1'b0;
    end
  end
  // At the outputs.
  uop_t  [LANES-1:0]      want_q;                // dst and src: only what is watched, below
  logic  [LANES-1:0]      go_q;
  logic                   empty_q;
  tag_t  [LANES-1:0]      now_x_q, now_f_q, tag_q;
  bank_t [LANES-1:0]      now_bank_x_q, now_bank_f_q;
  logic                   out_ok, src_ok;
  always_ff @(posedge clk_i) begin
    go_q <= rst_ni ? go : '0;
    empty_q <= rst_ni && (count == '0) && !dec[0].valid;
    now_x_q <= now_x;
    now_f_q <= now_f;
    now_bank_x_q <= now_bank_x;
    now_bank_f_q <= now_bank_f;
    for (int l = 0; l < LANES; l++) begin
      want_q[l].d <= d[l];
      want_q[l].lane <= dut.alu[l];
      want_q[l].rob <= rob_of(at[l]);
      want_q[l].store <= s_at[l];
      want_q[l].dst <= '{fp: d[l].fpd, bank: bank[l], tag: '0};
      tag_q[l] <= d[l].fpd ? dut.new_f : dut.new_x[l];
      want_q[l].src <= '0;
    end
  end
  always_comb begin
    out_ok = 1'b1;
    src_ok = 1'b1;
    for (int l = 0; l < LANES; l++) begin
      dec_t w;
      w = want_q[l].d;
      out_ok &= uop[l].d.valid == go_q[l];
      if (go_q[l]) begin
        out_ok &= (uop[l].d == w) && (uop[l].rob == want_q[l].rob) && (uop[l].store == want_q[l].store);
        if (w.alu) out_ok &= uop[l].lane == want_q[l].lane;
        if (w.writes) out_ok &= uop[l].dst == {w.fpd, want_q[l].dst.bank, tag_q[l]};
      end
      for (int s = 0; s < 3; s++) begin
        logic [4:0] name;
        logic       fp, used, pair;
        name = (s == 0) ? w.rs1 : (s == 1) ? w.rs2 : w.rs3;
        fp = (s == 0) ? w.fp1 : (s == 1) ? w.fp2 : 1'b1;
        used = (s == 0) ? w.uses1 : (s == 1) ? w.uses2 : w.uses3;
        pair = 1'b0;
        for (int m = 0; m < l; m++)
          pair |= want_q[m].d.writes && (want_q[m].d.fpd == fp) && (want_q[m].d.rd == name);
        src_ok &= !go_q[l] || ((uop[l].src[s].used == used) && (uop[l].src[s].pair == pair));
        if (go_q[l] && (name == reg_n))
          src_ok &= uop[l].src[s].from == {fp, fp ? {now_bank_f_q[l], now_f_q[l]}
                                                 : {now_bank_x_q[l], now_x_q[l]}};
      end
    end
  end
  always_comb if (started && rst_ni) begin
    a_out:    assert (out_ok);
    a_source: assert (src_ok);
    a_new:    assert (new_x_ok && new_f_ok);
    if (reg_n == '0) a_zero: assert (now_x[0] == '0);
    a_take:   assert (take == (marker ? '0 : go));
    a_room:   assert (room_ok);
    a_wait:   assert (wait_ok);
    a_group:  assert (group_ok);
    a_goes:   assert (go == can_go);
    a_empty:  assert (empty == empty_q);
    c_nested: cover (flush_i && wrong_q && com_x[0] && (rd_x[0] == reg_n) && (count > place_t'(3)) &&
                     (now_x[0] != u_regs_x.done_q));
    c_again:  cover (u_regs_x.at_done_q && u_regs_f.at_done_q && (phys_n >= 6'd32));
    c_marker: cover (marker && go[0] && (count != '0));
    c_redo:   cover (first_q && go[0] && (dec[0].unit == U_LOAD) && dec[1].valid && (dec[1].unit == U_LOAD));
    c_queue:  cover ((in_q[0] == count_t'(ALUQ)) && (in_q[1] == count_t'(ALUQ)) && dec[0].valid);
    c_vsets:  cover (go[0] && go[1] && d[0].alu && d[1].alu && (d[0].unit == U_HEAD) && (d[1].unit == U_HEAD));
    c_stop:   cover (stop_over_q && (count != '0) && (go == '1));
    c_other:  cover (stop_q && over && (over_at != stop_at_q));
  end

  // ---- How the unit keeps it, for the induction ----
  // Not promises to the outside: they are proven like the rest.
  logic who_ok, x_ok, f_ok, store_ok, stop_ok, queue_ok;
  logic x_few, f_few, store_few;                 // not more writers, or stores, than instructions
  always_comb begin
    who_ok = 1'b1;
    x_ok = 1'b1;
    x_few = 1'b1;
    f_few = 1'b1;
    store_few = 1'b1;
    f_ok = 1'b1;
    store_ok = 1'b1;
    // Nothing is behind a stop instruction that is not over.
    stop_ok = !stop_q || ((dut.stop_rob_q[AT_W-1:0] == stop_at_q) && waits_q[stop_at_q] &&
                          (rob_of(who[stop_at_q].rob) == dut.stop_rob_q) &&
                          (place_t'(who[stop_at_q].rob + place_t'(1)) == give_q));
    for (int i = 0; i < PLACES; i++) begin
      who_t w, next;
      w = who[i];
      next = who[spot_t'(i+1)];
      if (place_t'(w.rob + place_t'(1)) == give_q) begin   // it is the newest one
        next.x = x_give;
        next.f = f_give;
        next.store = s_give_q;
      end
      who_ok &= in_window_q[i] == (place_t'({1'b0, spot_t'(i) - take_q[AT_W-1:0]}) < count);
      if (in_window_q[i]) begin
        who_ok &= (w.rob[AT_W-1:0] == spot_t'(i)) && (place_t'(w.rob - take_q) < count);
        x_ok &= (next.x == w.x + place_t'(w.writes && !w.fpd)) && ((w.rob != take_q) || (w.x == x_take));
        x_few &= (place_t'(x_give - w.x) <= place_t'(give_q - w.rob));
        f_ok &= (next.f == w.f + place_t'(w.writes && w.fpd)) && ((w.rob != take_q) || (w.f == f_take));
        f_few &= (place_t'(f_give - w.f) <= place_t'(give_q - w.rob));
        store_ok &= (next.store == w.store + store_t'(w.is_store)) && ((w.rob != take_q) || (w.store == s_take_q));
        store_few &= (store_t'(w.store - s_left_q) <= store_t'(s_give_q - s_left_q));
      end
      if (waits_q[i])
        stop_ok &= in_window_q[i];
    end
    if (count == '0) begin
      x_ok &= x_give == x_take;
      f_ok &= f_give == f_take;
      store_ok &= s_give_q == s_take_q;
    end
    queue_ok = 1'b1;
    for (int q = 0; q < QUEUES; q++)
      queue_ok &= (left_q[q] == count_t'(dut.gone_q[q]) + count_t'((q < LANES) && dut.gone2_q[q%LANES])) &&
                  (count_t'(dut.free_q[q]) + in_q[q] + left_q[q] == size_of(q)) &&
                  (in_q[q] <= size_of(q));
  end
  always_comb if (started) h_exists: assert (int'(phys_n) < 32 + PLACES);  // in a reset too
  always_comb if (started && rst_ni) begin
    h_count: assert ((count <= place_t'(PLACES)) && (place_t'(x_give - x_take) <= count) &&
                     (place_t'(f_give - f_take) <= count) &&
                     (store_t'(s_give_q - s_left_q) <= store_t'(NUM_STORES)) &&
                     (store_t'(s_take_q - s_left_q) <= store_t'(s_give_q - s_left_q)));
    h_same:  assert ((dut.rob_give_q == rob_of(give_q)) && (dut.rob_take_q == rob_of(take_q)) &&
                     (dut.store_give_q == s_give_q) && (dut.store_take_q == s_take_q) &&
                     (dut.wrong_q == wrong_q) && (dut.stop_q == stop_q) &&
                     (dut.first_q == first_q) && (dut.u_x.give_q == x_give[AT_W-1:0]) &&
                     (dut.u_x.take_q == x_take[AT_W-1:0]) && (dut.u_f.give_q == f_give[AT_W-1:0]) &&
                     (dut.u_f.take_q == f_take[AT_W-1:0]));
    h_who:   assert (who_ok);
    h_x:     assert (x_ok);
    h_few_x: assert (x_few);
    h_f:     assert (f_ok);
    h_few_f: assert (f_few);
    h_store: assert (store_ok);
    h_few_s: assert (store_few);
    h_stop:  assert (stop_ok);
    h_queue: assert (queue_ok);
    h_list:  assert (list_ok == '1);
    h_once:  assert (once_ok == '1);
    h_map:   assert (map_ok == '1);
    h_fill:  assert (dut.fill_q <= 6'd32);
    if (!dut.fill_q[5]) h_fresh: assert ((fresh_ok == '1) && (count == '0));
  end
endmodule
`default_nettype wire
