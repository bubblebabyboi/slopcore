// Registers, ALUs and branches of the out-of-order core (#189, #190;
// docs/OOO_DESIGN.md).
//
//   G   the queues say what starts. Read its registers, and choose: the
//       register, the constant, or a result that is being made in this cycle
//   X   ALUs, branches; operands for all other units. An ALU result goes back
//       to G, and into its bank at the end of the cycle
//   +1  reports, and where fetch goes on after a wrong guess
//
// The loop is operand register -> ALU -> last multiplexer -> operand register,
// so a chain of additions runs at one per cycle. With two lanes that
// multiplexer is one LUT: ALU 0, ALU 1, load pipe in M2, everything else.
//
// The x registers have two read ports for each ALU, one for addresses and one
// for the data of stores. The slow units borrow those of the last ALU, the head
// the other two; their owner starts nothing in that cycle (pause_t). The f
// registers have one writer, the load pipe, and the three ports of the head.
// Stores use the second one.
//
// What starts may have bet on a load ("The early wakeup" in docs/OOO_DESIGN.md).
// In G it is seen whether all its operands are there (came_o). If not, nothing of
// it goes into X. So the bet of whoever started on its result is lost, too.
`default_nettype none
module slop_ooo_exec import slop_ooo_pkg::*; (
    input  wire                         clk_i,
    input  wire                         rst_ni,
    /* verilator lint_off UNUSEDSIGNAL */  // not every field is for this block
    input  var flush_t                  flush_i,
    input  var uop_t    [NUM_LANES-1:0] uop_i,         // new registers, only for the checks
    // G
    input  var alu_go_t [NUM_LANES-1:0] alu_go_i,
    input  var slow_go_t                slow_go_i,
    input  var mem_go_t                 mem_go_i,
    input  var data_go_t                data_go_i,
    input  var head_go_t                head_go_i,
    // Load pipe
    input  var wake_t                   wake_i,        // its bet, two cycles before M2
    input  var cache_tell_t             cache_tell_i,  // M2
    input  wire                         m2_ok_i,       // M2: that is the data of the one that has bet
    /* verilator lint_on UNUSEDSIGNAL */
    input  var write_t                  load_write_i,  // the cycle after
    output came_t                       came_o,        // G
    // X
    output logic [1:0][63:0]            slow_opnd_o,
    output logic [2:0][63:0]            opnd_o,        // address, store data; or for the head
    // The cycle after X
    output write_t      [NUM_LANES-1:0] write_o,       // what went into the bank
    output report_t     [NUM_LANES-1:0] report_o,
    output resolve_t                    resolve_o
);
  // The operands: two for each lane, address, data, and the third of the head.
  localparam int SLOW   = 2 * (NUM_LANES - 1);         // those of the last lane
  localparam int ADDR   = 2 * NUM_LANES;
  localparam int PORTS  = ADDR + 2;                    // the ones that can be x registers
  localparam int OPNDS  = ADDR + 3;
  localparam int PICK_W = $clog2(BANKS + 1);

  // ---- X: what is made in this cycle ----
  typedef struct packed {
    logic valid;
    rob_t rob;
    tag_t dst;                                         // 0: none
  } lane_t;
  lane_t [NUM_LANES-1:0]       x_q;
  logic  [NUM_LANES-1:0][63:0] result;
  logic  [OPNDS-1:0][63:0]     opnd_q;

  // Who needs a result in M2 has started on the bet, so that says which one it is.
  logic bet_q, bet_fp_q, m2_fp_q;                      // m2_fp_q: it is an f register
  tag_t bet_tag_q, m2_x_q, m2_f_q;                     // m2_x_q: 0 if it is no x register
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      bet_q   <= 1'b0;
      m2_x_q  <= '0;
      m2_fp_q <= 1'b0;
    end else begin
      bet_q   <= wake_i.bet && !flush_i.valid;
      m2_x_q  <= (bet_q && !bet_fp_q && !flush_i.valid) ? bet_tag_q : '0;
      m2_fp_q <= bet_q && bet_fp_q && !flush_i.valid;
    end
  end
  always_ff @(posedge clk_i) begin
    bet_fp_q  <= wake_i.bet_fp;
    bet_tag_q <= wake_i.bet_tag;
    m2_f_q    <= bet_tag_q;
  end

  tag_t [BANKS-1:0]       made;                        // x registers, 0: none
  logic [BANKS-1:0][63:0] bus;
  always_comb begin
    for (int l = 0; l < NUM_LANES; l++) made[l] = x_q[l].dst;
    made[BANK_L] = m2_x_q;
    bus = {cache_tell_i.data, result};
  end

  // ---- G: which operands ----
  reg_t [OPNDS-1:0]       src;
  logic [OPNDS-1:0]       other;                       // it is no x register but this:
  logic [OPNDS-1:0][63:0] extra;                       // a constant, or an f register
  logic [2:0][63:0]       from_f;
  tag_t [OPNDS-1:0]       tag;
  always_comb begin
    for (int l = 0; l < NUM_LANES; l++) begin
      src[2*l+:2]   = alu_go_i[l].src;
      other[2*l+:2] = {alu_go_i[l].use_konst, 1'b0};
      extra[2*l+:2] = {alu_go_i[l].konst, 64'd0};
    end
    if (slow_go_i.valid) begin
      src[SLOW+:2]   = slow_go_i.src;
      other[SLOW+:2] = '0;
    end
    src[ADDR+:3] = head_go_i.src;
    if (!head_go_i.valid) src[ADDR+:2] = {data_go_i.src, mem_go_i.base};
    other[ADDR+:3] = {1'b1, src[ADDR+1].fp, src[ADDR].fp};
    extra[ADDR+:3] = from_f;
    for (int p = 0; p < OPNDS; p++) tag[p] = src[p].tag;
  end

  // ---- G: the banks ----
  logic [BANKS-1:0][PORTS-1:0][63:0] from_x;
  for (genvar l = 0; l < NUM_LANES; l++) begin : g_bank
    slop_ooo_regfile #(.READS(PORTS)) u_x (
        .clk_i, .we_i(x_q[l].dst != '0), .waddr_i(x_q[l].dst), .wdata_i(result[l]),
        .raddr_i(tag[PORTS-1:0]), .rdata_o(from_x[l]));
  end
  slop_ooo_regfile #(.READS(PORTS)) u_x (
      .clk_i, .we_i(load_write_i.valid && !load_write_i.fp), .waddr_i(load_write_i.tag),
      .wdata_i(load_write_i.data), .raddr_i(tag[PORTS-1:0]), .rdata_o(from_x[BANK_L]));
  slop_ooo_regfile #(.READS(3)) u_f (
      .clk_i, .we_i(load_write_i.valid && load_write_i.fp), .waddr_i(load_write_i.tag),
      .wdata_i(load_write_i.data), .raddr_i(tag[ADDR+:3]), .rdata_o(from_f));

  // ---- G: their values ----
  logic [OPNDS-1:0] now;                               // it is made in this cycle
  for (genvar p = 0; p < OPNDS; p++) begin : g_opnd
    logic [BANKS:0][63:0] early, late;
    logic [63:0]          fallback, selected;
    logic [PICK_W-1:0]    bank, from, to;              // which of early, of late
    tag_t                 making;                      // by the writer of that bank
    always_comb begin
      bank = PICK_W'(src[p].bank);
      early = {extra[p], {BANKS{64'd0}}};
      if (p < PORTS) for (int b = 0; b < BANKS; b++) early[b] = from_x[b][p % PORTS];
      from = other[p] ? PICK_W'(BANKS) : bank;
      fallback = early[from];
      making = '0;                                     // not made[bank], that would multiply
      for (int b = 0; b < BANKS; b++) if (src[p].bank == BANK_W'(b)) making |= made[b];
      now[p] = other[p] ? (p >= ADDR) && m2_fp_q && (m2_f_q == tag[p])
                        : making == tag[p];
      to = now[p] ? bank : PICK_W'(BANKS);
      // Make x0 an early value. A zero destination means no writer and
      // may match the tag, so select the fallback even on that match.
      if (!other[p] && (tag[p] == '0)) begin
        fallback = '0;
        to = PICK_W'(BANKS);
      end
      late = {fallback, bus};
    end
    slop_ooo_operand_pick #(.INPUTS(BANKS + 1)) pick (.data_i(late), .sel_i(to), .data_o(selected));
    always_ff @(posedge clk_i) opnd_q[p] <= selected;
  end
  // An operand that is there only if a bet was won: it is made in this cycle, and if
  // that is in M2, the load has found its data.
  function automatic logic wins(input logic bet, input logic made_now, input bank_t from, input logic ok);
    return !bet || (made_now && ((from != BANK_W'(BANK_L)) || ok));
  endfunction
  always_comb begin
    for (int l = 0; l < NUM_LANES; l++)
      came_o.alu[l] = wins(alu_go_i[l].bet[0], now[2*l], src[2*l].bank, m2_ok_i) &&
                      wins(alu_go_i[l].bet[1], now[2*l+1], src[2*l+1].bank, m2_ok_i);
    came_o.mem = wins(mem_go_i.bet, now[ADDR], src[ADDR].bank, m2_ok_i);
    came_o.data = wins(data_go_i.bet, now[ADDR+1], src[ADDR+1].bank, m2_ok_i);
  end
  assign slow_opnd_o = opnd_q[SLOW+:2];
  assign opnd_o = opnd_q[ADDR+:3];

  // ---- G to X ----
  ctrl_t       ctrl_q [NUM_LANES];
  logic        jumps_q, is_jalr_q;                     // lane 0: a branch or JALR,
  logic        order_q, invert_q, guess_q;             // and all about it
  logic [11:0] offset_q;
  logic [63:0] target_q;
  branch_t     branch_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) x_q <= '0;
    else
      for (int l = 0; l < NUM_LANES; l++) begin
        x_q[l].valid <= alu_go_i[l].valid && came_o.alu[l] && !flush_i.valid;
        x_q[l].rob   <= alu_go_i[l].rob;
        x_q[l].dst   <= (alu_go_i[l].valid && came_o.alu[l] && !flush_i.valid) ? alu_go_i[l].dst : '0;
      end
  end
  always_ff @(posedge clk_i) begin
    for (int l = 0; l < NUM_LANES; l++) ctrl_q[l] <= decode(alu_go_i[l].op[5:0]);
    if (alu_go_i[0].is_branch)
      ctrl_q[0] <= decode(alu_go_i[0].is_jalr ? OP_COPY_B  // rd gets the address behind it
                                              : alu_go_i[0].op[1] ? OP_SLTU : OP_SLT);
    jumps_q   <= alu_go_i[0].is_branch;
    is_jalr_q <= alu_go_i[0].is_jalr;
    order_q   <= alu_go_i[0].op[2];                    // funct3
    invert_q  <= alu_go_i[0].op[0];
    guess_q   <= alu_go_i[0].taken;
    offset_q  <= alu_go_i[0].offset;
    target_q  <= alu_go_i[0].target;
    branch_q  <= alu_go_i[0].branch;
  end

  // ---- X ----
  /* verilator lint_off UNUSEDSIGNAL */  // lanes without branches
  logic [NUM_LANES-1:0] less;
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar l = 0; l < NUM_LANES; l++) begin : g_alu
    slop_ooo_alu u_alu (.c_i(ctrl_q[l]), .a_i(opnd_q[2*l]), .b_i(opnd_q[2*l+1]),
                        .result_o(result[l]), .less_o(less[l]));
  end
  logic        taken, wrong;
  logic [63:0] pc;
  slop_ooo_branch u_branch (
      .is_jalr_i(is_jalr_q), .order_i(order_q), .invert_i(invert_q), .guess_i(guess_q),
      .a_i(opnd_q[0]), .b_i(opnd_q[1]), .less_i(less[0]), .offset_i(offset_q),
      .target_i(target_q), .taken_o(taken), .wrong_o(wrong), .pc_o(pc));

  // The oldest wrong guess since the last flush: only an older one may still
  // send fetch elsewhere.
  logic known_q, resolves, fails, redirect;
  rob_t known_rob_q;
  always_comb begin
    resolves = x_q[0].valid && jumps_q && !flush_i.valid;
    fails = resolves && wrong;
    redirect = fails && (!known_q || rob_before(x_q[0].rob, known_rob_q));
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) known_q <= 1'b0;
    else known_q <= (known_q || fails) && !flush_i.valid;
  end
  always_ff @(posedge clk_i) if (redirect) known_rob_q <= x_q[0].rob;

  // ---- The cycle after X ----
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      write_o   <= '0;
      report_o  <= '0;
      resolve_o <= '0;
    end else begin
      for (int l = 0; l < NUM_LANES; l++) begin
        write_o[l]  <= '{valid: (x_q[l].dst != '0) && !flush_i.valid, fp: 1'b0,
                         tag: x_q[l].dst, data: result[l]};
        report_o[l] <= '{valid: x_q[l].valid && !flush_i.valid, at: x_q[l].rob[ROB_W-1:0],
                         done: 1'b1, shut: !(fails && (l == 0)), fail: fails && (l == 0)};
      end
      resolve_o <= '{valid: resolves, branch: branch_q, taken: taken, pc: pc, redirect: redirect};
    end
  end

`ifndef SYNTHESIS
  // ---- The promise: a register is written once after it was given out, and
  // read only when its value is there, from the bank that has it ----
  // Numbers are {fp, tag}. What the window says in the cycle of a flush does
  // not count, and nothing waits for a register after it.
  localparam int WRITERS = NUM_LANES + 1;
  localparam int NUMBERS = 2 << REG_W;
  logic [NUMBERS-1:0]          chk_there_q;            // the value is in a bank
  logic [NUMBERS-1:0]          chk_known_q;            // written since the reset,
  bank_t                       chk_bank_q [NUMBERS];   // and into this bank
  logic [OPNDS-1:0]            chk_reads, chk_has;     // reads a register; and it is there
  logic [NUM_LANES+1:0]        chk_go, chk_came, chk_all;  // came_t: what started, what is said, what is right
  logic [WRITERS-1:0]          chk_writes;
  logic [WRITERS-1:0][REG_W:0] chk_to;
  logic [REG_W:0]              chk_m2;                 // what M2 has, for who took it from there
  logic                        chk_took_q;
  logic [REG_W:0]              chk_took_tag_q;
  always_comb begin
    for (int l = 0; l < NUM_LANES; l++) begin
      chk_reads[2*l+:2] = {2{alu_go_i[l].valid}};
      chk_go[l] = alu_go_i[l].valid;
      chk_writes[l] = x_q[l].dst != '0;
      chk_to[l] = {1'b0, x_q[l].dst};
    end
    if (slow_go_i.valid) chk_reads[SLOW+:2] = '1;
    chk_reads[ADDR+:3] = {head_go_i.valid, head_go_i.valid || data_go_i.valid,
                          head_go_i.valid || mem_go_i.valid};
    for (int p = 0; p < OPNDS; p++) chk_reads[p] &= src[p].fp || ((tag[p] != '0) && !other[p]);
    chk_to[NUM_LANES] = {load_write_i.fp, load_write_i.tag};
    chk_writes[NUM_LANES] = load_write_i.valid && (chk_to[NUM_LANES] != '0);
    chk_m2 = m2_fp_q ? {1'b1, m2_f_q} : {1'b0, m2_x_q};
    for (int p = 0; p < OPNDS; p++)
      chk_has[p] = !chk_reads[p] || chk_there_q[{src[p].fp, tag[p]}] ||
                   (now[p] && (({src[p].fp, tag[p]} != chk_m2) || m2_ok_i));
    chk_go[NUM_LANES+:2] = {data_go_i.valid, mem_go_i.valid};
    chk_came = {came_o.data, came_o.mem, came_o.alu};
    for (int l = 0; l < NUM_LANES; l++) chk_all[l] = &chk_has[2*l+:2];
    chk_all[NUM_LANES+:2] = chk_has[ADDR+:2];
  end
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      chk_there_q <= '1;
      chk_known_q <= '0;
      chk_took_q  <= 1'b0;
    end else if (flush_i.valid) begin
      chk_there_q <= '1;
      chk_took_q  <= 1'b0;
    end else begin
      chk_took_q     <= 1'b0;
      chk_took_tag_q <= chk_m2;
      for (int p = 0; p < OPNDS; p++)
        if (chk_reads[p]) begin
          // Slow units and the head: no bet of theirs is ever lost.
          if (!chk_has[p] && (((p / 2 == NUM_LANES - 1) && slow_go_i.valid) || ((p >= ADDR) && head_go_i.valid)))
            $error("slop_ooo_exec: operand %0d reads register %0d before it is written", p, tag[p]);
          if (chk_there_q[{src[p].fp, tag[p]}] && chk_known_q[{src[p].fp, tag[p]}] &&
              (chk_bank_q[{src[p].fp, tag[p]}] != src[p].bank))
            $error("slop_ooo_exec: operand %0d reads register %0d from the wrong bank", p, tag[p]);
          if (chk_has[p] && now[p] && ({src[p].fp, tag[p]} == chk_m2)) chk_took_q <= 1'b1;
        end
      for (int i = 0; i < NUM_LANES + 2; i++)
        if (chk_go[i] && (chk_came[i] != chk_all[i]))
          $error("slop_ooo_exec: %0d starts without its operands, or not although they are there", i);
      if (chk_took_q && !(chk_writes[NUM_LANES] && (chk_to[NUM_LANES] == chk_took_tag_q)))
        $error("slop_ooo_exec: register %0d was used, but did not come out of M2", chk_took_tag_q);
      for (int w = 0; w < WRITERS; w++)
        if (chk_writes[w]) begin
          if (chk_there_q[chk_to[w]])
            $error("slop_ooo_exec: register %0d is written, but nobody has to", chk_to[w]);
          for (int v = 0; v < w; v++)
            if (chk_writes[v] && (chk_to[v] == chk_to[w]))
              $error("slop_ooo_exec: register %0d is written twice at once", chk_to[w]);
          chk_there_q[chk_to[w]] <= 1'b1;
          chk_known_q[chk_to[w]] <= 1'b1;
          chk_bank_q[chk_to[w]]  <= bank_t'(w);
        end
      for (int l = 0; l < NUM_LANES; l++) begin
        if (uop_i[l].d.valid && uop_i[l].d.writes)
          chk_there_q[{uop_i[l].dst.fp, uop_i[l].dst.tag}] <= 1'b0;
        if (alu_go_i[l].valid &&
            (alu_go_i[l].src[0].fp || (alu_go_i[l].src[1].fp && !alu_go_i[l].use_konst)))
          $error("slop_ooo_exec: lane %0d wants an f register", l);
        if (alu_go_i[l].valid && alu_go_i[l].is_branch && (l != 0))
          $error("slop_ooo_exec: a branch in lane %0d", l);
      end
      if (alu_go_i[0].valid && alu_go_i[0].is_branch &&
          (alu_go_i[0].is_jalr ? !alu_go_i[0].use_konst : (alu_go_i[0].dst != '0)))
        $error("slop_ooo_exec: a branch with a result, or a JALR without the address behind it");
      if ((slow_go_i.valid && alu_go_i[NUM_LANES-1].valid) ||
          (head_go_i.valid && (mem_go_i.valid || data_go_i.valid)))
        $error("slop_ooo_exec: two want the same read ports");
    end
  end
`endif
endmodule

// Keep the final bypass separate from the bank and x0 selection.
// Two ALUs, M2 and the fallback fit in one LUT6 with two select bits.
(* keep_hierarchy = "yes" *) module slop_ooo_operand_pick #(
    parameter int unsigned INPUTS = 4
) (
    input  wire [INPUTS-1:0][63:0]   data_i,
    input  wire [$clog2(INPUTS)-1:0] sel_i,
    output wire [63:0]               data_o
);
  assign data_o = data_i[sel_i];
endmodule
`default_nettype wire
