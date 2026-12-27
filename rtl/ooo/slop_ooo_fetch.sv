// Front end of the out-of-order core (#155, #181): from the next PC to
// instructions for decode. docs/OOO_DESIGN.md, "Front end", explains it with
// an example.
//
// Fetch goes in steps. A step begins at some address and ends at the end of
// that doubleword, or before it behind a branch or jump: one that is taken, or
// one with another one behind it. A table says what a step will meet, so every
// cycle can make one step, also across a jump, long before the bytes are here.
// (An FTB, Reinman, Austin and Calder, 1999, for one doubleword at a time.)
//
//   F1  what does the step at pc_q meet, and where does it lead? The predictors
//       hear of it. The I$ gets the request
//   F2  the I$ answers. So does the second level of the table, if the first one
//       did not know the step: then F1 makes the step again
//   D1  the bytes say what the step really meets. If F1 thought otherwise, the
//       step and all behind it are taken back, and F1 makes it again with what
//       is known now. Otherwise the parcels (16 bits) go into the queue: there
//       they lie behind each other as the program runs, without gaps
//   D2  two instructions leave the queue for slop_ooo_decode
//
// So nothing that a table says can do harm: it holds addresses, never code, and
// nobody has to empty it. A wrong entry costs a few cycles.
//
// The predictors are asked in F1 and know what every step before it did. To take
// steps back, fetch uses what they have for wrong guesses: every step leaves a
// mark there, a branch or JALR under its number, any other step under one of the
// numbers from NUM_BRANCHES on. Taking back a step is a wrong guess of the step
// before it, whose outcome was right.
`default_nettype none
/* verilator lint_off UNUSEDSIGNAL */     // of structs and addresses many use only some bits

package slop_ooo_fetch_pkg;
  typedef enum logic [2:0] {
    NOTHING, BRANCH, JUMP, CALL,        // the last two: JAL
    RETURN, INDIRECT, INDIRECT_CALL     // JALR
  } kind_e;
  // The first branch or jump that ends in a step.
  typedef struct packed {
    kind_e      kind;
    logic [1:0] last;                   // the parcel with its end
    logic       wide;                   // it has 32 bits
    logic       more;                   // a branch, and another one or a jump ends behind it
  } meets_t;
  // A place to which the predictors can go back: behind this step.
  typedef struct packed {
    logic [4:0] no;                     // under this number,
    logic       taken;                  // and it went on somewhere else
  } mark_t;
  function automatic logic has_number(input kind_e kind);
    return (kind == BRANCH) || kind[2];
  endfunction
endpackage

// The pages that fetch may read: where they are, and whether the PMP allows
// all of each. A new one is asked for from a register and the answer goes into a
// register, so neither the MMU nor the PMP has to be fast. In a page that the PMP
// splits every word is asked for.
//   pc_i     fetch waits here until ok_o or fault_o
//   moves_i  pc_i will be another one
//   empty_i  with moves_i: translation, PMP or privilege may be others from
//            now on, and fetch goes on at next_i
module slop_ooo_fetch_pages #(
    parameter int unsigned PAGES = 16
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire  [63:1] pc_i,
    input  wire         wants_i,
    input  wire         moves_i,
    input  wire         empty_i,
    input  wire  [63:1] next_i,
    output wire         ok_o,
    output wire  [43:0] page_o,
    output wire         split_o,        // only the word at pc_i is allowed
    output wire         fault_o,
    output wire         fault_page_o,   // a page fault, not an access fault
    // MMU and PMP, as in slop_fetch
    output wire  [63:0] va_o,
    input  wire         pa_ok_i,
    input  wire  [63:0] pa_i,
    input  wire         fault_i,
    input  wire         fault_page_i,
    input  wire         allow_i,
    output wire  [43:0] ask_page_o,
    input  wire         page_allow_i
);
  localparam int unsigned AW = $clog2(PAGES);
  typedef struct packed {
    logic [63:12+AW] tag;
    logic [43:0]     page;
    logic            split;
  } entry_t;
  (* ram_style = "distributed" *) entry_t ram [PAGES];
  logic [PAGES-1:0] valid_q;
  entry_t           e;
  logic             hit;
  logic             ask_q, judge_q;     // the MMU is asked; the PMP says how much of the page is allowed
  logic             word_q, fault_q, fault_page_q;  // answers for pc_i
  logic [63:2]      va_q;
  logic [43:0]      page_q;
  assign e = ram[pc_i[12+:AW]];
  assign hit = valid_q[pc_i[12+:AW]] && (e.tag == pc_i[63:12+AW]);
  assign ok_o = hit && (!e.split || word_q);
  assign page_o = e.page;
  assign split_o = e.split;
  assign fault_o = fault_q;
  assign fault_page_o = fault_page_q;
  assign va_o = {va_q, 2'b00};
  assign ask_page_o = page_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      valid_q <= '0;
      {ask_q, judge_q, word_q, fault_q} <= '0;
    end else begin
      if (ask_q) begin
        // Physical addresses have 56 bits.
        judge_q <= pa_ok_i && allow_i && !(|pa_i[63:56]) && !fault_i;
        fault_q <= fault_i || (pa_ok_i && (!allow_i || (|pa_i[63:56])));
        ask_q <= !fault_i && !pa_ok_i;
      end else if (judge_q) begin
        if (pa_ok_i) begin
          valid_q[va_q[12+:AW]] <= 1'b1;
          word_q <= 1'b1;
          judge_q <= 1'b0;
        end
      end else begin
        ask_q <= wants_i && !ok_o && !fault_q;
      end
      if (moves_i) begin
        {ask_q, judge_q, word_q, fault_q} <= '0;
        ask_q <= empty_i;
      end
      if (empty_i) valid_q <= '0;
    end
  always_ff @(posedge clk_i) begin
    if (ask_q) begin
      page_q <= pa_i[55:12];
      fault_page_q <= fault_i && fault_page_i;
    end
    if (judge_q && pa_ok_i)
      ram[va_q[12+:AW]] <= '{tag: va_q[63:12+AW], page: page_q, split: !page_allow_i};
    if (empty_i) va_q <= next_i[63:2];
    else if (!ask_q && !judge_q) va_q <= pc_i[63:2];
  end
endmodule

// What a step meets, from its bytes, and where a direct jump in it leads.
module slop_ooo_fetch_look import slop_ooo_fetch_pkg::*; (
    input  wire [3:0][15:0] parcel_i,
    input  wire [63:3]      pc_i,       // of the doubleword
    input  wire [1:0]       start_i,    // the step begins with this parcel,
    input  wire             word_i,     // and ends with this word
    input  wire             half_i,     // which is the second half of an instruction:
    input  wire [15:0]      low_i,      // its first half,
    input  wire [63:1]      low_pc_i,   // and its address
    output meets_t          meets_o,
    output wire  [3:0]      opens_o,    // by parcel: a 32-bit instruction begins here
    input  wire meets_t     jump_i,     // the one whose target is wanted
    output wire  [63:1]     to_o
);
  // As a 16-bit instruction, and as the first half of a 32-bit one with the
  // rest of rs1 behind it.
  function automatic logic links(input logic [4:0] r);
    return (r == 5'd1) || (r == 5'd5);
  endfunction
  function automatic kind_e short_kind(input logic [15:0] p);
    if ((p[1:0] == 2'b01) && (p[15:13] == 3'b101)) return JUMP;
    if ((p[1:0] == 2'b01) && (p[15:14] == 2'b11)) return BRANCH;
    if ((p[1:0] == 2'b10) && (p[15:13] == 3'b100) && (p[6:2] == 5'd0) && (p[11:7] != 5'd0))
      return p[12] ? INDIRECT_CALL : links(p[11:7]) ? RETURN : INDIRECT;
    return NOTHING;
  endfunction
  function automatic kind_e wide_kind(input logic [15:0] p, input logic [3:0] rs1);
    if ((p[6:0] == 7'b1100011) && (p[14:13] != 2'b01)) return BRANCH;
    if (p[6:0] == 7'b1101111) return links(p[11:7]) ? CALL : JUMP;
    if ((p[6:0] == 7'b1100111) && (p[14:12] == 3'b000))
      return links(p[11:7]) ? INDIRECT_CALL : links({rs1, p[15]}) ? RETURN : INDIRECT;
    return NOTHING;
  endfunction

  logic [3:0]       in, begins, long_p, ends;
  kind_e [3:0]      kind;
  logic [3:0]       met;
  assign opens_o = in & begins & long_p;
  always_comb begin
    for (int i = 0; i < 4; i++) begin
      in[i] = (2'(i) >= start_i) && !(word_i && (i >= 2) && !start_i[1]);
      long_p[i] = parcel_i[i][1:0] == 2'b11;
      if (2'(i) == start_i) begins[i] = !half_i;
      else begins[i] = (i == 0) || !(in[i-1] && begins[i-1] && long_p[i-1]);
      ends[i] = in[i] && !(begins[i] && long_p[i]);
      kind[i] = begins[i] ? short_kind(parcel_i[i]) :
                wide_kind(((i == 0) || (2'(i) == start_i)) ? low_i : parcel_i[(i+3)%4], parcel_i[i][3:0]);
      met[i] = ends[i] && (kind[i] != NOTHING);
    end
    meets_o = '0;
    for (int i = 3; i >= 0; i--)
      if (met[i]) meets_o = '{kind: kind[i], last: 2'(i), wide: !begins[i],
                              more: (kind[i] == BRANCH) && (meets_o.kind != NOTHING)};
  end

  // The target. Low bits first: an instruction of 32 bits begins one parcel before its last one.
  logic [31:0] code;
  logic [20:0] imm;
  logic [63:1] at;
  logic [1:0]  first;                   // its first parcel
  logic        split;                   // which came with the step before
  assign first = jump_i.last - 2'(jump_i.wide);
  assign split = jump_i.wide && (jump_i.last == start_i);
  always_comb begin
    code[31:16] = parcel_i[jump_i.last];
    code[15:0] = split ? low_i : parcel_i[first];
    if (jump_i.wide && (jump_i.kind == BRANCH))
      imm = {{9{code[31]}}, code[7], code[30:25], code[11:8], 1'b0};
    else if (jump_i.wide)
      imm = {code[31], code[19:12], code[20], code[30:21], 1'b0};
    else if (jump_i.kind == BRANCH)
      imm = {{13{code[12]}}, code[6:5], code[2], code[11:10], code[4:3], 1'b0};
    else
      imm = {{10{code[12]}}, code[8], code[10:9], code[6], code[7], code[2], code[11], code[5:3], 1'b0};
    at = split ? low_pc_i : {pc_i, first};
  end
  assign to_o = at + {{43{imm[20]}}, imm[20:1]};
endmodule

// The queue of parcels, and the two oldest instructions in it. If it is empty, D1
// offers its step directly to decode, before it knows whether F1 was right. If F1
// was not, take_back_o says so one cycle later.
module slop_ooo_fetch_queue import slop_ooo_fetch_pkg::*, slop_ooo_pkg::*; #(
    parameter int unsigned PARCELS = 32,
    localparam int unsigned AW = $clog2(PARCELS)
) (
    input  wire              clk_i,
    input  wire              rst_ni,
    input  wire              clear_i,
    // A step: its parcels from first_i to last_i
    input  wire              offer_i,
    input  wire              put_i,     // and it is right
    input  wire [3:0][15:0]  parcel_i,
    input  wire [63:3]       pc_i,
    input  wire [1:0]        first_i,
    input  wire [1:0]        last_i,
    input  wire              jumps_i,   // a branch or jump ends in it,
    input  wire [1:0]        jump_i,    // here:
    input  wire              taken_i,
    input  wire [63:1]       to_i,
    input  wire branch_t     no_i,
    input  wire              fault_i,   // instead: the parcel first_i could not be fetched
    input  wire              fault_page_i,
    output wire [AW:0]       used_o,
    output wire              idle_o,    // no whole instruction is here
    // Decode
    input  wire              room_i,
    output wire  [1:0]       give_o,
    output logic             take_back_o,
    output slop_pkg::fetched_t [1:0] instr_o,
    output branch_t          branch_o,
    output wire              fault_o,
    output wire              fault_page_o,
    output wire  [63:0]      fault_addr_o
);
  typedef logic [AW:0]   at_t;          // a place, with a lap bit
  typedef struct packed {
    logic [15:0]   bits;                // of a fault: is it a page fault?
    logic [AW-1:0] step;                // of its step
    logic [1:0]    offset;              // in the doubleword
    logic          jumps;
    logic          fault;
  } parcel_t;
  typedef struct packed {
    logic        taken;
    logic [63:1] to;
    branch_t     no;
  } jump_t;
  // Neighbours are in different RAMs. The first of the next parcels is in RAM
  // at_q[1:0], and those before it have wrapped around into the next row.
  at_t           put_q, take_q;
  logic [AW-1:0] step_q;                // the next step
  parcel_t [3:0] read, p;
  function automatic logic [AW-3:0] row(input logic [AW-1:0] at, input logic [1:0] ram);
    return at[AW-1:2] + (AW-2)'(ram < at[1:0]);
  endfunction
  for (genvar b = 0; b < 4; b++) begin : g_ram
    (* ram_style = "distributed" *) parcel_t ram [PARCELS/4];
    logic [1:0] i;                      // the parcel that goes into this RAM
    assign i = 2'(b) - put_q[1:0] + first_i;
    // Always four: what lies behind the new ones does not matter, and there is room.
    always_ff @(posedge clk_i) if (put_i)
      ram[row(put_q[AW-1:0], 2'(b))] <= '{bits: fault_i ? 16'(fault_page_i) : parcel_i[i], step: step_q,
                                          offset: i, jumps: jumps_i && (i == jump_i), fault: fault_i};
    assign read[b] = ram[row(take_q[AW-1:0], 2'(b))];
  end
  (* ram_style = "distributed" *) logic [63:3] pc_ram [PARCELS];
  (* ram_style = "distributed" *) jump_t       jump_ram [PARCELS];
  always_ff @(posedge clk_i) if (put_i) begin
    pc_ram[step_q] <= pc_i;
    jump_ram[step_q] <= '{taken: taken_i, to: to_i, no: no_i};
  end

  // The first instruction begins with parcel 0, the second one with 1 or 2.
  logic [3:0]        long_p, there;
  logic              wide1, wide2, jumps1, jumps2, bad1, bad2, give1, give2;
  parcel_t           end1, begin2, end2;
  logic [2:0][31:0]  whole;
  logic [2:0]        taken_away;
  jump_t             jump;
  logic [AW:0]       used;
  logic              direct;            // from D1
  logic [2:0]        count;             // parcels of its step
  logic [1:0][63:1]  pc;
  assign used = put_q - take_q;
  assign used_o = used;
  assign direct = used == '0;
  assign count = fault_i ? 3'd1 : 3'(2'(last_i - first_i)) + 3'd1;
  for (genvar i = 0; i < 4; i++) begin : g_parcel
    logic [1:0] n;
    assign n = first_i + 2'(i);
    assign p[i] = !direct ? read[2'(take_q[1:0] + 2'(i))] :
                  '{bits: fault_i ? 16'(fault_page_i) : parcel_i[n], step: step_q, offset: n,
                    jumps: jumps_i && (n == jump_i), fault: fault_i};
    assign long_p[i] = (p[i].bits[1:0] == 2'b11) && !p[i].fault;
    assign there[i] = direct ? offer_i && (3'(i) < count) : used > (AW + 1)'(i);
  end
  for (genvar i = 0; i < 3; i++) begin : g_expand
    logic [31:0] expanded;
    logic        illegal;
    slop_rvc u_rvc (.in_i(p[i].bits), .out_o(expanded), .illegal_o(illegal));
    assign whole[i] = long_p[i] ? {p[i+1].bits, p[i].bits} : illegal ? 32'd0 : expanded;
  end
  assign wide1 = long_p[0];
  assign end1 = wide1 ? p[1] : p[0];
  assign bad1 = p[0].fault || (wide1 && p[1].fault);
  assign jumps1 = end1.jumps && !bad1;
  assign begin2 = (wide1 && !bad1) ? p[2] : p[1];   // of a fault: its parcel
  assign wide2 = wide1 ? long_p[2] : long_p[1];
  assign end2 = wide1 ? (long_p[2] ? p[3] : p[2]) : (long_p[1] ? p[2] : p[1]);
  assign bad2 = begin2.fault || end2.fault;
  assign jumps2 = end2.jumps;
  assign idle_o = !there[0] || (wide1 && !there[1]);
  assign give1 = room_i && !idle_o && !clear_i;
  // At most one with a number in a cycle, and one RAM port for its guess.
  assign give2 = give1 && !bad1 && !bad2 && !(jumps1 && jumps2) &&
                     (wide1 ? (wide2 ? there[3] : there[2]) : (wide2 ? there[2] : there[1]));
  assign give_o = {give2, give1};
  assign taken_away = !give1 ? 3'd0 : 3'd1 + 3'(wide1) + (give2 ? 3'd1 + 3'(wide2) : 3'd0);
  assign jump = direct ? '{taken: taken_i, to: to_i, no: no_i} : jump_ram[jumps1 ? end1.step : end2.step];
  assign pc[0] = {direct ? pc_i : pc_ram[p[0].step], p[0].offset};
  assign pc[1] = {direct ? pc_i : pc_ram[begin2.step], begin2.offset};
  assign branch_o = jump.no;
  assign instr_o[0] = '{pc: {pc[0], 1'b0}, instr: whole[0], rvc: !wide1,
                        parcel: p[0].bits, pred: jumps1 && jump.taken, ptgt: {jump.to, 1'b0}};
  assign instr_o[1] = '{pc: {pc[1], 1'b0}, instr: wide1 ? whole[2] : whole[1],
                        rvc: !wide2, parcel: begin2.bits, pred: jumps2 && jump.taken, ptgt: {jump.to, 1'b0}};
  assign fault_o = bad1;
  assign fault_page_o = p[0].fault ? p[0].bits[0] : p[1].bits[0];
  assign fault_addr_o = p[0].fault ? instr_o[0].pc : instr_o[1].pc;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      put_q <= '0;
      take_q <= '0;
      step_q <= '0;
      take_back_o <= 1'b0;
    end else if (clear_i) begin
      put_q <= '0;
      take_q <= '0;
      take_back_o <= 1'b0;
    end else begin
      if (put_i) begin
        put_q <= put_q + (AW + 1)'(count);
        step_q <= step_q + 1'b1;
      end
      if (put_i || !direct) take_q <= take_q + (AW + 1)'(taken_away);
      take_back_o <= direct && give1 && !put_i;
    end
endmodule

module slop_ooo_fetch import slop_ooo_fetch_pkg::*, slop_ooo_pkg::*, slop_cache_pkg::*; #(
    parameter int unsigned NEAR    = 256,   // steps that the table of F1 knows,
    parameter int unsigned FAR     = 4096,  // and its second level in block RAM. 0: there is none
    parameter int unsigned TAG     = 14,    // bits of an address that the tables compare
    parameter int unsigned PAGES   = 16,
    parameter int unsigned PARCELS = 32     // places in the queue: at least 16 instructions
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire  [63:0] boot_pc_i,          // a strap
    // Decode
    input  wire         room_i,             // for two
    output wire  [1:0]  give_o,
    output wire         take_back_o,        // what was given in the last cycle was wrong
    output slop_pkg::fetched_t [1:0] instr_o,
    output branch_t     branch_o,           // number of the branch or JALR, if one is given. Never two
    output wire         fault_o,            // lane 0, which is alone then, could not be fetched
    output wire         fault_page_o,       // a page fault, not an access fault,
    output wire  [63:0] fault_addr_o,       // at this address
    // Going on somewhere else, and what came of the guesses
    input  wire flush_t   flush_i,
    input  wire resolve_t resolve_i,
    input  wire         commit_i,           // the oldest branch or JALR commits
    input  wire  [1:0]  calls_i,            // direct calls that commit
    // Translation and PMP of va_o, which stays until there is an answer
    output wire  [63:0] va_o,
    input  wire         pa_ok_i,            // translated, and the PMP's verdict is known
    input  wire  [63:0] pa_i,
    input  wire         fault_i,            // the translation failed:
    input  wire         fault_page_i,       // with a page fault, not an access fault
    input  wire         allow_i,            // the PMP allows the word
    output wire  [43:0] page_o,             // the page of the last pa_i,
    input  wire         page_allow_i,       // and the PMP allows all of it
    // I$
    input  wire         block_i,            // no requests
    output wire         ireq_valid_o,
    input  wire         ireq_ready_i,
    output wire  [63:0] ireq_addr_o,
    output wire         ireq_first_o,       // nothing older than this request waits in here
    input  wire         irsp_valid_i,
    input  wire  [63:0] irsp_rdata_i,
    input  wire         irsp_wide_i
);
  localparam int unsigned STEPS = 4;        // on their way from F1 to D1
  localparam int unsigned SW = $clog2(STEPS);
  typedef logic [SW:0]       step_no_t;     // with a lap bit
  typedef logic [BRANCH_W:0] number_t;      // the same
  typedef struct packed {
    logic [63:1] pc;
    meets_t      meets;                     // what F1 thought
    logic        word;                      // it ends with the word
    logic        taken;                     // it goes on
    logic [63:1] to;                        // here
    logic        fault, fault_page;         // instead of all that: pc could not be fetched
  } step_t;
  typedef struct packed {                   // the tables
    meets_t      meets;
    logic [38:1] to;                        // bit 38 is the sign (Sv39)
  } entry_t;
  function automatic logic [63:1] address(input logic [38:1] to);
    return {{25{to[38]}}, to};
  endfunction

  // ------------------------------------------------------------
  // Who says where fetch goes on. The first one wins
  // ------------------------------------------------------------
  logic        steer;                       // a trap, or the oldest instruction in the core
  logic        wrong_guess;
  logic        clear;                       // one of these two
  logic        undo;                        // D1 takes back steps
  logic        late;                        // D1 found a branch or jump that F1 did not know, in time:
  logic        late_moves;                  // it is guessed now, and here it goes on somewhere else
  logic        known_far;                   // F2: the step was not what F1 thought
  logic        go;                          // the step at pc_q is made
  assign steer = flush_i.valid && flush_i.steer;
  assign wrong_guess = resolve_i.valid && resolve_i.redirect && !flush_i.valid;
  assign clear = steer || wrong_guess;

  // ------------------------------------------------------------
  // F1: the path
  // ------------------------------------------------------------
  logic        boot_q;                      // pc_q comes from a strap in the first cycle: no flip-flop with a loaded reset
  logic        leave_mark_q;                // behind a steer: a mark for the predictors, for the first steps to come back to
  logic        stop_q;                      // behind a fault
  logic [63:1] pc_q, pc_d;
  logic        redo_q;                      // this step was made before. Now it is known
  logic        redo_word_q;
  meets_t      redo_meets_q;
  logic [63:1] redo_to_q;
  number_t     next_q, oldest_q;            // numbers
  logic [3:0]  mark_q;                      // the next mark without a number
  logic [18:1] went_q;                      // where the code went on after the last branch or jump
  // Pages
  logic        page_ok, page_split, page_fault, page_fault_page;
  logic [43:0] page;
  // The step. In a cycle with bad_q it is that of D1 (d1), else that at pc_q.
  logic        bad_q;
  step_t       d1;
  meets_t      really_q;                    // what D1 found
  logic        really_word_q;
  logic [63:1] d1_to;
  entry_t      near;
  logic        near_hit;
  meets_t      meets;
  logic [63:1] at;
  logic        word, is_branch, is_direct, is_return, is_indirect, met, numbered, taken, waits, rest;
  logic [63:1] to, behind, next_block;
  logic [1:0]  guesses;                     // for a branch at pc_q, at d1.pc
  logic        guess, jump_known, jump_busy;
  logic [38:1] return_to, jump_to;
  always_comb begin
    at = bad_q ? d1.pc : pc_q;
    word = bad_q ? really_word_q : redo_q ? redo_word_q : page_split;
    meets = bad_q ? really_q : redo_q ? redo_meets_q : near_hit ? near.meets : '0;
    // Behind the word that this step ends with, or pc_q lies there: no matter
    if ((page_fault && !bad_q) || (word && meets.last[1] && !at[2])) meets = '0;
    is_branch = meets.kind == BRANCH;
    is_direct = (meets.kind == JUMP) || (meets.kind == CALL);
    is_return = meets.kind == RETURN;
    is_indirect = (meets.kind == INDIRECT) || (meets.kind == INDIRECT_CALL);
    met = meets.kind != NOTHING;
    numbered = has_number(meets.kind);
    guess = guesses[bad_q];
    taken = is_direct || is_return || (is_branch && guess) || (is_indirect && jump_known);
    waits = (numbered && (next_q == {!oldest_q[BRANCH_W], oldest_q[BRANCH_W-1:0]})) ||
            (is_indirect && jump_busy);
    to = is_return ? address(return_to) : is_indirect ? address(jump_to) :
         bad_q ? d1_to : redo_q ? redo_to_q : address(near.to);
    next_block = {at[63:3] + 61'd1, 2'b00};
    behind = (meets.last == 2'd3) ? next_block : {at[63:3], meets.last + 2'd1};
    rest = meets.more || is_indirect;       // it ends behind the branch or jump
    pc_d = taken ? to : rest ? behind : (word && !at[2]) ? {at[63:3], 2'b10} : next_block;
  end

  // Steps on their way: put_q is the place of the next one, take_q that of the one in D1.
  step_no_t    put_q, take_q;
  logic        room, runs, hold;
  logic        commit_waits_q;              // the last wrong guess has not committed
  // The last branch or jump that D1 has let pass: what F1 goes back to
  number_t     sure_no_q;                   // the next number,
  logic [3:0]  sure_mark_q;                 // the next mark without one,
  logic [4:0]  sure_at_q;                   // its mark,
  logic        sure_taken_q;                // its guess,
  logic [18:1] sure_went_q;                 // where the code went on
  logic        late_q, bad_target_q;        // bad_q: F1 knew nothing of a jump there; F1 went on at the wrong address
  logic [63:1] checked_to_q;                // this is the right one
  assign late = bad_q && late_q && (next_q == sure_no_q) && (mark_q == sure_mark_q);
  assign undo = bad_q && !late && !commit_waits_q && !clear;
  assign late_moves = late && go && (taken || rest);
  assign runs = !boot_q && !leave_mark_q && !stop_q && !clear && !bad_q && !known_far && room;
  assign go = (late ? !clear : runs && !hold && (page_ok || page_fault)) && !waits;

  logic        f2_new_q;                    // the last step: the table of F1 did not know it
  logic [63:1] f2_pc_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      boot_q <= 1'b1;
      leave_mark_q <= 1'b1;
      stop_q <= 1'b0;
      redo_q <= 1'b0;
      next_q <= '0;
      oldest_q <= '0;
      mark_q <= '0;
      f2_new_q <= 1'b0;
      commit_waits_q <= 1'b0;
    end else begin
      boot_q <= 1'b0;
      leave_mark_q <= steer;
      oldest_q <= oldest_q + number_t'(commit_i);
      f2_new_q <= go && !bad_q && !page_fault && !redo_q && !near_hit;
      if (wrong_guess) commit_waits_q <= 1'b1;
      else if (flush_i.valid) commit_waits_q <= 1'b0;
      if (steer) next_q <= oldest_q;
      else if (wrong_guess)
        next_q <= {oldest_q[BRANCH_W] ^ (resolve_i.branch < oldest_q[BRANCH_W-1:0]), resolve_i.branch} + number_t'(1);
      else if (undo) next_q <= sure_no_q;
      else if (go) next_q <= next_q + number_t'(numbered);
      if (undo) mark_q <= sure_mark_q;
      else if ((leave_mark_q && !clear) || (go && met && !numbered)) mark_q <= mark_q + 4'd1;
      if (clear || undo || late_moves || known_far) stop_q <= 1'b0;
      else if (go && !bad_q) stop_q <= page_fault;
      if (clear) redo_q <= 1'b0;
      else if (undo) redo_q <= !bad_target_q;
      else if (late_moves || known_far || (go && !bad_q)) redo_q <= 1'b0;
    end
  always_ff @(posedge clk_i) begin
    if (boot_q) pc_q <= boot_pc_i[63:1];
    else if (steer) pc_q <= flush_i.pc[63:1];
    else if (wrong_guess) pc_q <= resolve_i.pc[63:1];
    else if (undo) pc_q <= bad_target_q ? checked_to_q : d1.pc;
    else if (late_moves) pc_q <= pc_d;
    else if (known_far) pc_q <= f2_pc_q;
    else if (go && !bad_q) pc_q <= pc_d;
    if (undo) begin
      redo_meets_q <= really_q;
      redo_word_q <= really_word_q;
      redo_to_q <= d1_to;
    end
    if (go) f2_pc_q <= pc_q;
  end

  // After a wrong guess the I$ is asked at once, one cycle before F1 makes the step.
  logic [63:1] look_pc;
  assign look_pc = wrong_guess ? resolve_i.pc[63:1] : pc_q;
  slop_ooo_fetch_pages #(.PAGES(PAGES)) u_pages (
      .clk_i, .rst_ni, .pc_i(look_pc), .wants_i(!boot_q && !stop_q && !clear),
      .moves_i(clear || undo || late_moves || known_far || (go && !bad_q) || boot_q),
      .empty_i(steer && !flush_i.to_head), .next_i(flush_i.pc[63:1]), .ok_o(page_ok), .page_o(page),
      .split_o(page_split), .fault_o(page_fault), .fault_page_o(page_fault_page), .va_o, .pa_ok_i, .pa_i, .fault_i,
      .fault_page_i, .allow_i, .ask_page_o(page_o), .page_allow_i);

  // ------------------------------------------------------------
  // The tables: what a step meets, by its address
  // ------------------------------------------------------------
  // Steps that meet nothing are not in them, only if an entry said otherwise.
  // Whatever an entry holds, D1 checks it, so nothing needs a valid bit.
  //
  // Both levels have a RAM for each of the four doublewords in 32 bytes, and a row
  // is for 32 bytes and one parcel at which steps start there. So F2 can put a whole
  // row of the second level into the first one. It reads the row of a step that
  // comes behind a jump, and then those of the code behind it (they start with
  // parcel 0), before F1 gets there.
  localparam int unsigned NW = $clog2(NEAR/4);
  localparam int unsigned FW = (FAR != 0) ? $clog2(FAR/4) : NW;
  localparam int unsigned LW = FW + TAG;    // address bits of a line that count
  typedef struct packed {
    logic [LW-1:0] line;
    logic [1:0]    start;
  } row_t;
  function automatic row_t row_of(input logic [63:1] pc);
    return '{line: pc[5+:LW], start: pc[2:1]};
  endfunction
  function automatic logic [NW-1:0] near_at(input row_t r);
    return r.line[NW-1:0] ^ (NW'(r.start) << (NW - 2));
  endfunction
  function automatic logic [TAG+1:0] near_tag(input row_t r);
    return {r.line[NW+:TAG], r.start};
  endfunction
  // What D1 found out, one cycle later
  logic        learn_q;
  logic [63:1] learn_pc_q;
  entry_t      learn_entry_q;
  meets_t      checked_meets_q;
  logic [63:1] checked_pc_q;
  logic        checked_word_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) learn_q <= 1'b0;
    else learn_q <= (undo || (late && go)) && (bad_target_q ? !checked_word_q : !really_word_q);
  always_ff @(posedge clk_i) begin
    learn_pc_q <= bad_target_q ? checked_pc_q : d1.pc;
    learn_entry_q <= bad_target_q ? '{meets: checked_meets_q, to: checked_to_q[38:1]}
                                  : '{meets: really_q, to: d1_to[38:1]};
  end
  // The row that has come from the second level
  logic         fill_q, fill_own_q;         // there is one; for the last step of F1
  row_t         fill_row_q;
  entry_t [3:0] fill;
  logic   [3:0] fill_hit;
  entry_t [3:0]          near_read;
  logic   [3:0][TAG+1:0] near_read_tag;
  for (genvar b = 0; b < 4; b++) begin : g_near
    (* ram_style = "distributed" *) logic [TAG+1:0] tag_ram [NEAR/4];
    (* ram_style = "distributed" *) entry_t         ram [NEAR/4];
    logic learns;
    row_t put;
    assign learns = learn_q && (learn_pc_q[4:3] == 2'(b));
    assign put = learns ? row_of(learn_pc_q) : fill_row_q;
    always_ff @(posedge clk_i)
      if (learns || (fill_q && fill_hit[b])) begin
        ram[near_at(put)] <= learns ? learn_entry_q : fill[b];
        tag_ram[near_at(put)] <= near_tag(put);
      end
    assign near_read[b] = ram[near_at(row_of(pc_q))];
    assign near_read_tag[b] = tag_ram[near_at(row_of(pc_q))];
  end
  assign near = near_read[pc_q[4:3]];
  assign near_hit = near_read_tag[pc_q[4:3]] == near_tag(row_of(pc_q));

  if (FAR != 0) begin : g_far
    typedef struct packed {
      logic [TAG+1:0] tag;
      entry_t         e;
    } far_t;
    function automatic logic [FW-1:0] far_at(input row_t r);
      return r.line[FW-1:0] ^ (FW'(r.start) << (FW - 2));
    endfunction
    function automatic logic [TAG+1:0] far_tag(input row_t r);
      return {r.line[FW+:TAG], r.start};
    endfunction
    logic          fresh_q;                 // F1 has come from somewhere else
    logic [LW-1:0] ahead_q;                 // the next line to read, at most the one behind that of pc_q
    logic          reads_ahead;
    logic [1:0]    distance;
    row_t          read_row;
    assign distance = ahead_q[1:0] - pc_q[6:5];
    assign reads_ahead = !fresh_q && !distance[1];
    assign read_row = fresh_q ? row_of(pc_q) : '{line: ahead_q, start: 2'd0};
    always_ff @(posedge clk_i or negedge rst_ni)
      if (!rst_ni) begin
        fresh_q <= 1'b1;
        fill_q <= 1'b0;
        fill_own_q <= 1'b0;
      end else begin
        if (clear || undo || late_moves || boot_q) fresh_q <= 1'b1;
        else if (known_far) fresh_q <= 1'b0;
        else if (go && !bad_q) fresh_q <= taken || rest;
        fill_q <= fresh_q || reads_ahead;
        fill_own_q <= fresh_q;
      end
    always_ff @(posedge clk_i) begin
      fill_row_q <= read_row;
      // The first row has all that the rest of its line needs, if it starts with parcel 0.
      if (fresh_q) ahead_q <= pc_q[5+:LW] + LW'((pc_q[2:1] == 2'd0) || pc_q[4]);
      else if (reads_ahead) ahead_q <= ahead_q + LW'(1);
    end
    for (genvar b = 0; b < 4; b++) begin : g_ram
      (* ram_style = "block" *) far_t ram [FAR/4];
      far_t read_q;
      always_ff @(posedge clk_i) begin
        if (learn_q && (learn_pc_q[4:3] == 2'(b)))
          ram[far_at(row_of(learn_pc_q))] <= '{tag: far_tag(row_of(learn_pc_q)), e: learn_entry_q};
        read_q <= ram[far_at(read_row)];
      end
      assign fill[b] = read_q.e;
      assign fill_hit[b] = (read_q.tag == far_tag(fill_row_q)) && (read_q.e.meets.kind != NOTHING);
    end
    // F1 has made a step, or is about to make one, without the entry that comes now.
    assign known_far = f2_new_q && fill_own_q && fill_hit[f2_pc_q[4:3]] && !clear;
    assign hold = fill_q && !fresh_q && !redo_q && !near_hit && fill_hit[pc_q[4:3]] &&
                  (fill_row_q.line[1:0] == pc_q[6:5]) && (fill_row_q.start == pc_q[2:1]);
  end else begin : g_no_far
    assign {fill_q, fill_own_q, fill_row_q, fill, fill_hit, known_far, hold} = '0;
  end

  // ------------------------------------------------------------
  // The predictors
  // ------------------------------------------------------------
  // Steps that meet nothing change nothing in them.
  logic [4:0]  mark;                        // for this step
  logic        leaves_mark;                 // behind a steer
  logic        redirect, back_taken;
  logic [4:0]  back_no;
  assign leaves_mark = leave_mark_q && !clear;
  assign mark = (numbered && !leave_mark_q) ? 5'(next_q[BRANCH_W-1:0]) : {1'b1, mark_q};
  assign redirect = clear || undo;
  assign back_no = wrong_guess ? 5'(resolve_i.branch) : sure_at_q;
  assign back_taken = wrong_guess ? resolve_i.taken : sure_taken_q;
  always_ff @(posedge clk_i)
    if (steer) went_q <= flush_i.pc[18:1];
    else if (wrong_guess) went_q <= resolve_i.pc[18:1];
    else if (undo) went_q <= bad_target_q ? checked_to_q[18:1] : sure_went_q;
    else if (go && met) went_q <= taken ? to[18:1] : behind[18:1];
  slop_bpred #(.IW(BPRED_IW), .ANY_ORDER(1'b1), .BRANCHES(NUM_BRANCHES), .PLACES(32)) u_bpred (
      .clk_i, .rst_ni, .pc_i(went_q[15:1]), .pc2_i({d1.pc[6:1], pc_q[6:1]}), .br_i(1'b0),
      /* verilator lint_off PINCONNECTEMPTY */
      .taken_o(),
      /* verilator lint_on PINCONNECTEMPTY */
      .taken2_o(guesses), .give_i(1'b0), .give2_i(go && is_branch), .give2_taken_i(guess),
      .redirect_i(redirect), .trap_i(steer), .taken_i(back_taken), .done_i(1'b0), .wrong_i(1'b0),
      .mem_go_i(1'b1), .mem_pc_i('0), .jalr_i(leaves_mark || (go && met && !is_branch)), .no_i(mark),
      .no_pc_i(at[6:1]), .wrong_no_i(back_no), .commit_i, .commit_wrong_i(flush_i.valid && !flush_i.steer),
      .oldest_i(5'(oldest_q[BRANCH_W-1:0])));
  slop_jpred #(.IW(JPRED_IW), .ANY_ORDER(1'b1), .BRANCHES(32)) u_jpred (
      .clk_i, .rst_ni, .pc_i(went_q), .jump_i(go && taken),
      .call_i(go && ((meets.kind == CALL) || (meets.kind == INDIRECT_CALL))), .after_i(behind[38:1]),
      .ret_i(go && is_return), .ind_i(go && is_indirect), .ret_o(return_to), .known_o(jump_known),
      .to_o(jump_to), .busy_o(jump_busy), .ex_jump_i(back_taken),
      .ex_to_i(wrong_guess ? resolve_i.pc[38:1] : checked_to_q[38:1]),
      .done_i(1'b0), .ex_call_i(1'b0), .ex_ret_i(1'b0), .ex_ind_i(1'b0), .ex_guessed_i(1'b0),
      .ex_wrong_i(1'b0), .mem_go_i(1'b1), .give_i(leaves_mark || (go && met)), .no_i(mark), .wrong_no_i(back_no),
      .none_i(next_q == oldest_q), .oldest_i(5'(oldest_q[BRANCH_W-1:0])), .commit_i,
      .commit_wrong_i(flush_i.valid && !flush_i.steer), .calls_i, .redirect_i(redirect), .trap_i(steer));

  // ------------------------------------------------------------
  // I$: one request for each step, in the same order
  // ------------------------------------------------------------
  // F1 does not wait for the I$. What it does not take at once waits in pa_ram.
  // Of these steps the bytes are wanted, have been asked for, and have come. If F1
  // makes a step again, the first one is ahead of put_q: once is enough.
  step_no_t    want_q, ask_q, got_q;
  logic        waiting, asks, sent;
  logic        out_q, out_old_q;            // an answer is to come; nobody wants it any more
  logic [55:2] pa;
  step_no_t    kept;                        // behind a redirect in here
  (* ram_style = "distributed" *) logic [55:2] pa_ram [STEPS];
  (* ram_style = "distributed" *) logic [64:0] bytes_ram [STEPS];   // {wide, data}
  (* ram_style = "distributed" *) step_t       step_ram [STEPS];
  assign waiting = (ask_q != want_q) && !clear;
  assign asks = wrong_guess ? page_ok && !page_split : runs && page_ok && (want_q == put_q);
  assign pa = waiting ? pa_ram[ask_q[SW-1:0]] : {page, look_pc[11:2]};
  assign ireq_valid_o = (waiting || asks) && !block_i && !(bad_q && !clear) && !steer;
  assign ireq_addr_o = {8'd0, pa, 2'b00};
  assign sent = ireq_valid_o && ireq_ready_i;
  always_ff @(posedge clk_i) begin
    if (asks) pa_ram[clear ? '0 : want_q[SW-1:0]] <= {page, look_pc[11:2]};
    if (irsp_valid_i) bytes_ram[got_q[SW-1:0]] <= {irsp_wide_i, irsp_rdata_i};
    if (go && !bad_q)
      step_ram[put_q[SW-1:0]] <= '{pc: pc_q, meets: meets, word: word, taken: taken, to: to, fault: page_fault,
                                   fault_page: page_fault_page};
  end
  logic d1_leaves;
  assign kept = take_q + step_no_t'(!bad_target_q);
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      {put_q, take_q, want_q, ask_q, got_q} <= '0;
      out_q <= 1'b0;
      out_old_q <= 1'b0;
    end else begin
      out_q <= sent || (out_q && !irsp_valid_i);
      if (sent) out_old_q <= 1'b0;
      else if ((clear || undo || late_moves) && !irsp_valid_i) out_old_q <= out_q;
      take_q <= take_q + step_no_t'(d1_leaves);
      if (clear) begin
        {put_q, take_q, got_q} <= '0;
        want_q <= step_no_t'(asks);
        ask_q <= step_no_t'(sent);
      end else if (undo || late_moves) begin
        // The bytes of a step that is made again stay: uncached memory is read once.
        put_q <= take_q + step_no_t'(late);
        {want_q, ask_q, got_q} <= {3{kept}};
      end else begin
        if (known_far) put_q <= put_q - step_no_t'(1);
        else if (go && !bad_q) put_q <= put_q + step_no_t'(1);
        want_q <= want_q + step_no_t'(asks);
        ask_q <= ask_q + step_no_t'(sent);
        got_q <= got_q + step_no_t'(irsp_valid_i && !out_old_q);
      end
    end

  // ------------------------------------------------------------
  // D1: was F1 right?
  // ------------------------------------------------------------
  // If F1 knew nothing of a branch or jump here, and has met none since, the
  // predictors have not moved on. Then it is not too late: it is guessed now, and if
  // it is not taken, nothing is lost.
  logic [3:0][15:0] parcel;
  logic             wide_answer, d1_may, d1_there, d1_word, d1_right, wrong_target;
  logic             checked_direct_q;       // the last step had a direct jump, or a branch guessed taken,
  logic [63:1]      checked_said_q;         // and F1 went on here
  meets_t           really, d1_meets;
  logic [3:0]       opens;
  logic [1:0]       d1_last;
  logic             d1_taken;
  logic [63:1]      d1_goes;
  logic             half_q;                 // the last parcel is the first half of an instruction:
  logic [15:0]      low_q;
  logic [63:1]      low_pc_q;
  logic [$clog2(PARCELS):0] used;
  logic             queue_idle;
  assign d1 = step_ram[take_q[SW-1:0]];
  assign {wide_answer, parcel} = bytes_ram[take_q[SW-1:0]];
  assign d1_word = d1.word || !wide_answer;
  assign d1_meets = bad_q ? really_q : d1.meets;
  assign d1_taken = bad_q ? taken : d1.taken;
  assign d1_goes = bad_q ? to : d1.to;
  slop_ooo_fetch_look u_look (
      .parcel_i(parcel), .pc_i(d1.pc[63:3]), .start_i(d1.pc[2:1]), .word_i(d1_word), .half_i(half_q),
      .low_i(low_q), .low_pc_i(low_pc_q), .meets_o(really), .opens_o(opens), .jump_i(d1_meets), .to_o(d1_to));
  assign d1_may = (take_q != put_q) && (d1.fault || (got_q != take_q)) && !bad_q;
  assign d1_there = d1_may && !(known_far && (step_no_t'(take_q + step_no_t'(1)) == put_q));
  assign d1_right = d1.fault || ((d1.meets == really) && (d1.word == d1_word));
  assign wrong_target = checked_direct_q && (checked_said_q != checked_to_q);
  assign d1_leaves = bad_q ? late && go : d1_there && d1_right && !wrong_target;
  // It ends with a branch or jump, or with the word or doubleword.
  assign d1_last = (d1_taken || d1_meets.more || d1_meets.kind[2]) ? d1_meets.last : {!d1_word || d1.pc[2], 1'b1};
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      bad_q <= 1'b0;
      bad_target_q <= 1'b0;
      checked_direct_q <= 1'b0;
      half_q <= 1'b0;
      sure_no_q <= '0;
      sure_mark_q <= '0;
    end else begin
      checked_direct_q <= !clear && !bad_q && d1_leaves && d1.taken && !d1.meets.kind[2];
      if (clear || undo || (late && go)) begin
        bad_q <= 1'b0;
        bad_target_q <= 1'b0;
      end else if (!bad_q) begin
        bad_q <= wrong_target || (d1_there && !d1_right);
        bad_target_q <= wrong_target;
      end
      if (clear) half_q <= 1'b0;
      else if (d1_leaves) half_q <= !d1.fault && opens[d1_last];
      if (steer) sure_no_q <= oldest_q;
      else if (wrong_guess)
        sure_no_q <= {oldest_q[BRANCH_W] ^ (resolve_i.branch < oldest_q[BRANCH_W-1:0]), resolve_i.branch} + number_t'(1);
      else if (d1_leaves) sure_no_q <= sure_no_q + number_t'(has_number(d1_meets.kind));
      if (clear) sure_mark_q <= mark_q;
      else if (leave_mark_q || (d1_leaves && (d1_meets.kind != NOTHING) && !has_number(d1_meets.kind)))
        sure_mark_q <= sure_mark_q + 4'd1;
    end
  always_ff @(posedge clk_i) begin
    if (!bad_q) begin
      really_q <= really;
      really_word_q <= d1_word;
      late_q <= !wrong_target && (d1.meets.kind == NOTHING) && (d1.word == d1_word);
      if (!wrong_target) begin
        checked_pc_q <= d1.pc;
        checked_meets_q <= d1.meets;
        checked_word_q <= d1.word;
        checked_said_q <= d1.to;
        checked_to_q <= d1_to;
      end
    end
    if (d1_leaves) begin
      low_q <= parcel[d1_last];
      low_pc_q <= {d1.pc[63:3], d1_last};
    end
    if (wrong_guess) begin
      sure_at_q <= 5'(resolve_i.branch);
      sure_taken_q <= resolve_i.taken;
      sure_went_q <= resolve_i.pc[18:1];
    end else if (leave_mark_q) begin
      sure_at_q <= mark;
      sure_taken_q <= 1'b0;
      sure_went_q <= went_q;
    end else if (undo && bad_target_q) begin
      sure_went_q <= checked_to_q[18:1];
    end else if (d1_leaves && (d1_meets.kind != NOTHING)) begin
      sure_at_q <= has_number(d1_meets.kind) ? 5'(sure_no_q[BRANCH_W-1:0]) : {1'b1, sure_mark_q};
      sure_taken_q <= d1_taken;
      sure_went_q <= d1_taken ? d1_goes[18:1] : {d1.pc[18:3], 2'b00} + 18'(d1_meets.last) + 18'd1;
    end
  end

  // ------------------------------------------------------------
  // D2: two instructions
  // ------------------------------------------------------------
  // What D1 guesses late comes too late to go to decode at once.
  slop_ooo_fetch_queue #(.PARCELS(PARCELS)) u_queue (
      .clk_i, .rst_ni, .clear_i(clear), .offer_i(d1_may), .put_i(d1_leaves), .parcel_i(parcel), .pc_i(d1.pc[63:3]),
      .first_i(d1.pc[2:1]), .last_i(d1_last), .jumps_i(d1_meets.kind != NOTHING), .jump_i(d1_meets.last),
      .taken_i(d1_taken), .to_i(d1_goes), .no_i(sure_no_q[BRANCH_W-1:0]), .fault_i(d1.fault),
      .fault_page_i(d1.fault_page), .used_o(used), .idle_o(queue_idle), .room_i, .give_o, .take_back_o,
      .instr_o, .branch_o, .fault_o, .fault_page_o, .fault_addr_o);
  // Every step on its way finds room for four parcels.
  assign room = (32'(used) + 4 * 32'(step_no_t'(put_q - take_q)) + 4 <= PARCELS) &&
                (step_no_t'(put_q - take_q) != step_no_t'(STEPS));
  assign ireq_first_o = queue_idle && (ask_q == take_q) && !clear;
endmodule
/* verilator lint_on UNUSEDSIGNAL */
`default_nettype wire
