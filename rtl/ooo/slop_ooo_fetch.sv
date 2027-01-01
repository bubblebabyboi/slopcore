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
//   F2  the I$ answers. So does the second level of the table: if the first one
//       did not know the step, F1 makes it again
//   D1  the bytes say what the step really meets. The parcels (16 bits) go into
//       the queue: there they lie behind each other as the program runs, without
//       gaps. If F1 was wrong, steps are taken back
//   D2  two instructions leave the queue for slop_ooo_decode. If nothing waits
//       there, they come from D1 in the same cycle
//
// So nothing that a table says can do harm: it holds addresses, never code, and
// nobody has to empty it. A wrong entry costs a few cycles. Where returns and
// indirect jumps lead cannot be checked here, and until they are the core runs what is
// there: slop_jpred knows which privilege level said it.
//
// The predictors are asked in F1 and know what every step before it did. To take
// steps back, fetch uses what they have for wrong guesses: a branch or JALR
// leaves a mark there under its number, any other jump under one of the numbers
// from NUM_BRANCHES on. Taking back steps is a wrong guess of the last one with a
// mark before them, whose outcome was right.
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
  // Guessed targets are Sv39 addresses. Another one is a wrong guess.
  typedef logic [38:1] target_t;
  function automatic logic [63:1] address(input target_t to);
    return {{25{to[38]}}, to};
  endfunction
  // What decode gets with it.
  typedef struct packed {
    logic                  taken;
    target_t               to;          // of a JALR
    slop_ooo_pkg::branch_t no;
  } jump_t;
  // a + one. Synthesis makes a carry chain of a +, three levels for one bit.
  function automatic logic [7:0] up(input logic [7:0] a, input logic one);
    up[0] = a[0] ^ one;
    for (int i = 1; i < 8; i++) up[i] = a[i] ^ (one && (&(a | ~8'((1 << i) - 1))));
  endfunction
  function automatic logic has_number(input kind_e kind);
    return (kind == BRANCH) || kind[2];
  endfunction
  function automatic logic links(input logic [4:0] r);
    return (r == 5'd1) || (r == 5'd5);
  endfunction
  // What the first half of a 32-bit instruction says. The second one has the rest of rs1.
  typedef struct packed {
    kind_e kind;
    logic  may_return;                  // INDIRECT: but a RETURN, if the rest is that of x1 or x5
  } first_t;
  function automatic first_t first_half(input logic [15:0] p);
    logic branch, jal, jalr, link;
    branch = (p[6:0] == 7'b1100011) && (p[14:13] != 2'b01);
    jal = p[6:0] == 7'b1101111;
    jalr = (p[6:0] == 7'b1100111) && (p[14:12] == 3'b000);
    link = links(p[11:7]);
    return '{kind: branch ? BRANCH : jal ? (link ? CALL : JUMP) : jalr ? (link ? INDIRECT_CALL : INDIRECT) : NOTHING,
             may_return: jalr && !link && p[15]};
  endfunction
  // How far a branch or JAL goes: these are its bits, 16 of them in the upper half.
  // For anything else the answer means nothing.
  function automatic logic [20:1] hop(input logic wide, input logic [31:0] c);
    if (wide && !c[3]) return {{9{c[31]}}, c[7], c[30:25], c[11:8]};
    if (wide)          return {c[31], c[19:12], c[20], c[30:21]};
    if (c[30])         return {{13{c[28]}}, c[22:21], c[18], c[27:26], c[20:19]};
    return {{10{c[28]}}, c[24], c[26:25], c[22], c[23], c[18], c[27], c[21:19]};
  endfunction
endpackage

// The pages that fetch may read: where they are, and whether the PMP allows
// all of each. A new one is asked for from a register and the answer goes into a
// register, so neither the MMU nor the PMP has to be fast. In a page that the PMP
// splits every word is asked for. Address and verdicts are from one cycle: in the
// next one the MMU may know another page for this address, or none.
//   pc_i     fetch waits here until ok_o or fault_o
//   moves_i  pc_i will be another one,
//   step_i   also if there is an answer for this one: ok_o or fault_o
//   empty_i  with moves_i: translation, PMP or privilege may be others from
//            now on, and fetch goes on at next_i
//   look_i   only a look: is the page of this one here, and not split?
module slop_ooo_fetch_pages #(
    parameter int unsigned PAGES = 16,
    parameter bit HAS_MMU = 1'b1
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire  [63:1] pc_i,
    input  wire         wants_i,
    input  wire         moves_i,
    input  wire         step_i,
    input  wire         empty_i,
    input  wire  [63:1] next_i,
    output wire         ok_o,
    output wire  [43:0] page_o,
    output wire         split_o,        // only the word at pc_i is allowed
    output wire         fault_o,
    output wire         fault_page_o,   // a page fault, not an access fault
    input  wire  [63:1] look_i,
    output wire         look_ok_o,
    output wire  [43:0] look_page_o,
    output wire         asks_o,         // the MMU is asked for va_o
    // MMU and PMP, as in slop_fetch
    output wire  [63:0] va_o,
    input  wire         pa_ok_i,
    input  wire  [63:0] pa_i,
    input  wire         fault_i,
    input  wire         fault_page_i,
    input  wire         allow_i,        // the word at pa_i
    input  wire         page_allow_i    // all of its page
);
  localparam int unsigned AW = $clog2(PAGES);
  typedef struct packed {
    logic [63:12+AW] tag;
    logic [43:0]     page;
  } entry_t;
  (* ram_style = "distributed" *) logic [$bits(entry_t)-1:0] ram [PAGES];
  logic [PAGES-1:0] valid_q;            // not that of a split page: only word_q knows one
  entry_t           e, l;
  logic             ask_q, keep_q;      // the MMU is asked; its answer goes into the table
  logic             word_q, fault_q, fault_page_q;  // answers for pc_i
  logic [63:2]      va_q;
  logic [43:0]      page_q;
  logic             split_q;
  assign e = ram[pc_i[12+:AW]];
  // With word_q the entry has just been written for this pc, and split_q still belongs to it.
  assign ok_o = word_q || (valid_q[pc_i[12+:AW]] && (e.tag == pc_i[63:12+AW]));
  // In Bare the tag and permission checks stay, only the physical pages drop out.
  assign page_o = HAS_MMU ? e.page : pc_i[55:12];
  assign split_o = word_q && split_q;
  assign l = ram[look_i[12+:AW]];
  assign look_ok_o = valid_q[look_i[12+:AW]] && (l.tag == look_i[63:12+AW]);
  assign look_page_o = HAS_MMU ? l.page : look_i[55:12];
  assign fault_o = fault_q;
  assign fault_page_o = fault_page_q;
  assign va_o = {va_q, 2'b00};
  assign asks_o = ask_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      valid_q <= '0;
      {ask_q, keep_q, word_q, fault_q} <= '0;
    end else begin
      keep_q <= 1'b0;
      if (ask_q) begin
        // Physical addresses have 56 bits.
        keep_q <= pa_ok_i && allow_i && !(|pa_i[63:56]) && !fault_i;
        fault_q <= fault_i || (pa_ok_i && (!allow_i || (|pa_i[63:56])));
        ask_q <= !fault_i && !pa_ok_i;
      end else if (keep_q) begin
        valid_q[va_q[12+:AW]] <= !split_q;
        word_q <= 1'b1;
      end else begin
        ask_q <= wants_i && !ok_o && !fault_q;
      end
      // With step_i alone it is enough to look at the answers in registers: while the MMU is
      // asked there is none, and with one from the table nothing is asked.
      if (moves_i || (step_i && (word_q || fault_q))) {word_q, fault_q} <= '0;
      if (moves_i) {ask_q, keep_q} <= {empty_i, 1'b0};
      if (empty_i) valid_q <= '0;
    end
  always_ff @(posedge clk_i) begin
    if (ask_q) begin
      page_q <= pa_i[55:12];
      split_q <= !page_allow_i;
      fault_page_q <= fault_i && fault_page_i;
    end
    if (keep_q) ram[va_q[12+:AW]] <= entry_t'{tag: va_q[63:12+AW], page: page_q};
    if (empty_i) va_q <= next_i[63:2];
    else if (!ask_q && !keep_q) va_q <= pc_i[63:2];
  end
`ifndef SYNTHESIS
  always @(posedge clk_i or negedge rst_ni) if (rst_ni) begin
    if (word_q && ((valid_q[pc_i[12+:AW]] == split_q) || (e.tag != pc_i[63:12+AW])))
      $error("slop_ooo_fetch_pages: the answer for %h is not in the table", {pc_i, 1'b0});
    if (!HAS_MMU && ((ok_o && (pc_i[63:12] != {8'd0, e.page})) ||
                     (look_ok_o && (look_i[63:12] != {8'd0, l.page}))))
      $error("slop_ooo_fetch_pages: a permitted Bare fetch changed its address");
  end
`endif
endmodule

// What a step meets, from its bytes, and whether that is what F1 said.
module slop_ooo_fetch_look import slop_ooo_fetch_pkg::*; (
    input  wire [3:0][15:0] parcel_i,
    input  wire [1:0]       start_i,    // the step begins with this parcel,
    input  wire             word_i,     // and ends with this word
    input  wire             half_i,     // it begins with the second half of an instruction:
    input  wire [15:0]      low_i,      // the first half,
    input  wire first_t     first_i,    // and what it says
    input  wire meets_t     said_i,
    output logic            right_o,
    output meets_t          meets_o,
    output wire  [3:0]      ends_o,     // by parcel: an instruction ends here,
    output wire  [3:0]      wide_o,     // and it has 32 bits
    output logic [3:0][15:0] prior_o,   // the parcel in front
    output wire  [3:0]      opens_o     // a 32-bit instruction begins here
);
  function automatic kind_e short_kind(input logic [15:0] p);
    if ((p[1:0] == 2'b01) && (p[15:13] == 3'b101)) return JUMP;
    if ((p[1:0] == 2'b01) && (p[15:14] == 2'b11)) return BRANCH;
    if ((p[1:0] == 2'b10) && (p[15:13] == 3'b100) && (p[6:2] == 5'd0) && (p[11:7] != 5'd0))
      return p[12] ? INDIRECT_CALL : links(p[11:7]) ? RETURN : INDIRECT;
    return NOTHING;
  endfunction
  function automatic kind_e wide_kind(input first_t first, input logic [3:0] rs1);
    return (first.may_return && (rs1[3:2] == 2'b00) && !rs1[0]) ? RETURN : first.kind;
  endfunction

  logic [3:0]  in, begins, long_p, met, same;
  kind_e [3:0] kind_s, kind_w, kind;
  first_t [3:0] first;                  // of the parcel in front
  logic        others, more;
  assign opens_o = in & begins & long_p;
  assign ends_o = in & ~(begins & long_p);
  assign wide_o = ~begins;
  always_comb begin
    for (int i = 0; i < 4; i++) begin
      in[i] = (2'(i) >= start_i) && !(word_i && (i >= 2) && !start_i[1]);
      long_p[i] = parcel_i[i][1:0] == 2'b11;
      prior_o[i] = ((i == 0) || (2'(i) == start_i)) ? low_i : parcel_i[(i+3)%4];
      kind_s[i] = short_kind(parcel_i[i]);
      first[i] = ((i == 0) || (2'(i) == start_i)) ? first_i : first_half(parcel_i[(i+3)%4]);
      kind_w[i] = wide_kind(first[i], parcel_i[i][3:0]);
    end
    // Does an instruction begin here? Not behind the first half of one.
    begins[0] = !half_i;
    begins[1] = (start_i == 2'd1) ? !half_i : !(long_p[0] && begins[0]);
    begins[2] = (start_i == 2'd2) ? !half_i : !(long_p[1] && begins[1]);
    begins[3] = (start_i == 2'd3) ? !half_i : !(long_p[2] && begins[2]);
    for (int i = 0; i < 4; i++) begin
      kind[i] = begins[i] ? kind_s[i] : kind_w[i];      // a first half is of no kind
      met[i] = in[i] && (begins[i] ? kind_s[i] != NOTHING : kind_w[i] != NOTHING);
      same[i] = (begins[i] ? kind_s[i] == said_i.kind : kind_w[i] == said_i.kind) && (said_i.wide != begins[i]);
    end
    // Parcel by parcel: nothing in front, the right one there, and more behind it?
    others = 1'b0;
    more = 1'b0;
    for (int i = 0; i < 4; i++) begin
      if ((said_i.kind == NOTHING) || (2'(i) < said_i.last)) others |= met[i];
      else if (2'(i) == said_i.last) others |= !(met[i] && same[i]);
      else more |= met[i];
    end
    right_o = !others && ((said_i.kind != BRANCH) || (said_i.more == more));

    meets_o = '0;
    for (int i = 3; i >= 0; i--)
      if (met[i]) meets_o = '{kind: kind[i], last: 2'(i), wide: !begins[i],
                              more: (kind[i] == BRANCH) && (meets_o.kind != NOTHING)};
  end
endmodule

// Where a branch or JAL leads, and whether that is said_i.
module slop_ooo_fetch_target import slop_ooo_fetch_pkg::*; (
    input  wire  [20:1] hop_i,
    input  wire  [63:1] pc_i,
    input  wire  [63:1] said_i,
    output wire  [63:1] to_o,
    output wire         right_o
);
  logic [63:1] offset, carry;
  assign offset = {{43{hop_i[20]}}, hop_i};
  assign to_o = pc_i + offset;
  // Without waiting for the sum: if it is said_i, the carry into each bit follows
  // from the bits below it (Cortadella and Llaberia, 1992).
  assign carry = {(pc_i[62:1] & offset[62:1]) | ((pc_i[62:1] | offset[62:1]) & ~said_i[62:1]), 1'b0};
  assign right_o = (pc_i ^ offset ^ said_i) == carry;
endmodule

// The queue of whole instructions. It takes every step from D1 before D1 knows
// whether F1 was right, and if nothing waits, decode gets the step's first two
// instructions in the same cycle. If F1 was wrong, bad_i says so one cycle later:
// the step leaves the queue again, and take_back_o says the same to decode.
module slop_ooo_fetch_queue import slop_ooo_fetch_pkg::*, slop_ooo_pkg::*; #(
    parameter int unsigned PLACES = 32,
    localparam int unsigned AW = $clog2(PLACES)
) (
    input  wire              clk_i,
    input  wire              rst_ni,
    input  wire              clear_i,
    // The step in D1
    input  wire              here_i,    // there is one, and room for four instructions
    input  wire [3:0][15:0]  parcel_i,
    input  wire [3:0][15:0]  prior_i,   // the parcel in front of each
    input  wire [3:0]        ends_i,    // an instruction ends here,
    input  wire [3:0]        wide_i,    // and it has 32 bits
    input  wire [63:1]       pc_i,
    input  wire [1:0]        last_i,    // its last parcel
    input  wire              half_i,    // it begins with the second half of an instruction, which is here:
    input  wire [15:0]       low_i,
    input  wire [63:1]       low_pc_i,
    input  wire              jumps_i,   // the instruction that ends at jump_i is a branch or jump
    input  wire [1:0]        jump_i,
    input  wire jump_t       to_i,
    input  wire              fault_i,   // instead of all that: pc_i could not be fetched
    input  wire              fault_page_i,
    // One cycle later, and for as long as D1 has no other step
    input  wire              bad_i,
    input  wire              stays_i,   // with bad_i: the step was right, but not where fetch went on behind it
    input  wire              late_i,    // with bad_i: it was right, but for this one, which F1 did not know:
    input  wire [1:0]        late_jump_i,
    input  wire              late_ends_i,       // the step ends behind it
    input  wire jump_t       late_to_i,
    output wire [AW:0]       used_o,
    output wire              idle_o,
    // Decode
    input  wire              room_i,
    output wire  [1:0]       give_o,
    output wire              take_back_o,
    output slop_pkg::fetched_t [1:0] instr_o,
    output branch_t          branch_o,
    output wire              fault_o,
    output wire              fault_page_o,
    output wire  [63:0]      fault_addr_o
);
  typedef logic [AW:0] at_t;            // with a lap bit
  typedef struct packed {
    logic [31:0] code;                  // one of 16 bits is expanded already,
    logic [15:0] parcel;                // and this is how it was
    logic        wide;
    logic        fault;
    logic [AW:0] step;                  // its address is in this doubleword,
    logic [1:0]  offset;                // here
  } entry_t;
  // Neighbours are in different RAMs. The place at is in RAM at[1:0], and the RAMs
  // below that one have the places of the next row.
  function automatic logic [AW-3:0] row(input at_t at, input logic [1:0] ram);
    return (AW-2)'(up(8'(at[AW-1:2]), ram < at[1:0]));
  endfunction
  function automatic logic [2:0] count(input logic [3:0] ends, input logic [1:0] last);
    logic [3:0] e;
    for (int i = 0; i < 4; i++) e[i] = ends[i] && (2'(i) <= last);
    count[0] = ^e;
    count[1] = ((e[0] || e[1]) && (e[2] || e[3])) || (e[0] && e[1]) || (e[2] && e[3]);
    count[2] = &e;
    if (count[2]) count[1] = 1'b0;
  endfunction

  // at + n, up to 4, without a carry chain
  function automatic at_t add(input at_t at, input logic [2:0] n);
    logic [1:0] low, both;
    low = at[1:0] ^ n[1:0];
    both = at[1:0] & n[1:0];
    return {(AW-1)'(up(8'(at[AW:2]), n[2] || both[1] || (low[1] && both[0]))), low ^ {both[0], 1'b0}};
  endfunction

  // Each parcel is expanded before it is known which ones are instructions of 16 bits.
  logic [3:0][31:0] ends_code, begins_code;         // what ends with this parcel, what begins with it
  for (genvar i = 0; i < 4; i++) begin : g_code
    logic [31:0] expanded, short_code;
    logic        illegal;
    slop_rvc u_rvc (.in_i(parcel_i[i]), .out_o(expanded), .illegal_o(illegal));
    assign short_code = illegal ? 32'd0 : expanded;
    assign ends_code[i] = wide_i[i] ? {parcel_i[i], prior_i[i]} : short_code;
    assign begins_code[i] = (parcel_i[i][1:0] == 2'b11) ? {parcel_i[(i+1)%4], parcel_i[i]} : short_code;
  end

  at_t           put_q, take_q, before_q;           // before_q: put_q before the last step
  at_t           end_at;                            // what is sure to be right ends here
  logic [3:0][AW-3:0] take_row_q;                   // row(take_q, ram)
  logic [AW:0]   step_q, step_before_q;
  logic [AW:0]   step_before;
  assign step_before = step_q - (AW + 1)'(1);
  logic [AW-1:0] jump_put_q, jump_before_q, jump_take_q;
  logic [3:0]    ends_q;                            // of the last step
  entry_t [3:0]  read;
  logic   [3:0]  read_jumps;
  logic   [3:0]  ends;
  logic   [1:0]  start;
  // For a late guess, but late_i is late itself. With stays_i nobody keeps four places free.
  logic writes;
  assign writes = here_i || (bad_i && !stays_i);
  assign start = pc_i[2:1];
  assign ends = fault_i ? 4'd1 << start : ends_i;
  for (genvar b = 0; b < 4; b++) begin : g_ram
    (* ram_style = "distributed" *) logic [$bits(entry_t)-1:0] ram [PLACES/4];
    (* ram_style = "distributed" *) logic   jumps_ram [PLACES/4];
    logic [1:0] k, sel, sel_q;          // it gets instruction k of the step, which ends with this parcel
    logic       wide, across;
    entry_t     put;
    assign k = 2'(b) - put_q[1:0];
    always_comb begin
      logic [1:0] n;
      n = '0;
      sel = '0;
      for (int i = 0; i < 4; i++)
        if (ends[i]) begin
          if (n == k) sel = 2'(i);
          n++;
        end
    end
    assign wide = fault_i ? half_i : wide_i[sel];
    assign across = half_i && (sel == start);
    assign put = '{code: ends_code[sel], parcel: parcel_i[sel], wide: wide, fault: fault_i,
                   step: across ? step_before : step_q, offset: across ? low_pc_i[2:1] : sel - 2'(wide)};
    // Always four: what lies behind the last one does not matter. But all four must be free.
    always_ff @(posedge clk_i) begin
      if (here_i) ram[row(put_q, 2'(b))] <= put;
      if (writes)
        jumps_ram[row(end_at, 2'(b))] <= bad_i ? sel_q == late_jump_i : jumps_i && (sel == jump_i);
      if (here_i) sel_q <= sel;
    end
    assign read[b] = ram[take_row_q[b]];
    assign read_jumps[b] = jumps_ram[take_row_q[b]];
    always_ff @(posedge clk_i or negedge rst_ni)
      if (!rst_ni) take_row_q[b] <= '0;
      else if (clear_i) take_row_q[b] <= '0;
      else if (take_back_o) take_row_q[b] <= row(before_q, 2'(b));
      else take_row_q[b] <= (AW-2)'(up(8'(take_row_q[b]), (give_o[0] && (take_q[1:0] == 2'(b))) ||
                                                          (give_o[1] && (take_q[1:0] == 2'(b - 1)))));
  end
  // Two steps in a row have at least one instruction, so there are twice as many.
  (* ram_style = "distributed" *) logic [63:3] pc_ram [2*PLACES];
  // Branches and jumps leave one after the other: they have a ring of their own.
  (* ram_style = "distributed" *) logic [$bits(jump_t)-1:0] jump_ram [PLACES];
  logic        fault_page_q;            // there is one fault at a time: fetch stops behind it
  logic [63:1] fault_pc_q;
  always_ff @(posedge clk_i) begin
    if (here_i) pc_ram[step_q] <= pc_i[63:3];
    if (writes) jump_ram[jump_put_q] <= bad_i ? late_to_i : to_i;
    if (here_i) ends_q <= ends;
    if (here_i && fault_i) begin
      fault_pc_q <= pc_i;
      fault_page_q <= fault_page_i;
    end
  end

  // Two instructions from the queue, or the first two of the step
  logic         empty, direct, gave_q;  // gave_q: the last step has gone to decode directly
  logic         from_step;              // empty, or nothing goes
  logic         gives, one, two;
  entry_t [1:0] w;
  logic   [1:0] w_jumps, d_jumps, d_whole, d_wide, wide, jumps;
  logic   [1:0][31:0] d_code;
  logic   [1:0][15:0] d_parcel;
  logic   [1:0][63:1] pc;
  logic   [2:0][15:0] p;                // the parcels of the step, from its first one
  logic         second;                 // the second one begins at p[2], not at p[1]
  logic   [1:0] length, jump_at;        // its last parcel, and that with the end of the jump, in p
  logic   [1:0][1:0] d_end;
  jump_t        jump;
  assign end_at = bad_i ? before_q : put_q;
  assign empty = end_at == take_q;
  assign from_step = put_q == take_q;   // (with bad_i there is no step)
  assign direct = here_i && !fault_i;
  assign length = last_i - start;
  assign jump_at = jump_i - start;
  for (genvar i = 0; i < 3; i++) begin : g_first
    assign p[i] = parcel_i[2'(start + 2'(i))];
  end
  assign second = !half_i && (p[0][1:0] == 2'b11);
  assign d_wide[0] = half_i || (p[0][1:0] == 2'b11);
  assign d_wide[1] = second ? p[2][1:0] == 2'b11 : p[1][1:0] == 2'b11;
  assign d_end[0] = {1'b0, second};
  assign d_end[1] = {second || d_wide[1], second == d_wide[1]};
  assign d_whole[0] = !second || (length != 2'd0);
  assign d_whole[1] = length >= d_end[1];
  for (genvar l = 0; l < 2; l++) begin : g_lane
    assign w[l] = read[2'(take_q[1:0] + 2'(l))];
    assign w_jumps[l] = read_jumps[2'(take_q[1:0] + 2'(l))];
    assign d_jumps[l] = jumps_i && (jump_at == d_end[l]);
    assign wide[l] = from_step ? d_wide[l] : w[l].wide;
    assign jumps[l] = from_step ? d_jumps[l] : w_jumps[l];
    assign instr_o[l] = '{pc: {pc[l], 1'b0}, instr: from_step ? d_code[l] : w[l].code, rvc: !wide[l],
                          parcel: from_step ? d_parcel[l] : w[l].parcel,    // counts if it has 16 bits
                          pred: jumps[l] && jump.taken, ptgt: {address(jump.to), 1'b0}};
  end
  assign d_code[0] = half_i ? {p[0], low_i} : begins_code[start];
  assign d_code[1] = begins_code[2'(start + {second, !second})];
  assign d_parcel = {second ? p[2] : p[1], p[0]};
  assign pc[0] = !from_step ? {pc_ram[w[0].step], w[0].offset} : half_i ? low_pc_i : pc_i;
  assign pc[1] = !from_step ? {pc_ram[w[1].step], w[1].offset} : {pc_i[63:3], start + {second, !second}};
  assign jump = from_step ? to_i : jump_ram[jump_take_q];
  assign branch_o = jump.no;
  // At most one branch or jump in a cycle, and a fault alone.
  assign one = empty ? direct && d_whole[0] : 1'b1;
  assign two = empty ? direct && d_whole[1]
                     : (at_t'(up(8'(take_q), 1'b1)) != end_at) && !(w_jumps[0] && w_jumps[1]) &&
                       !w[0].fault && !w[1].fault;
  assign gives = room_i && !clear_i && !take_back_o;
  assign give_o = {gives && two, gives && one};
  assign take_back_o = bad_i && gave_q;
  assign fault_o = !from_step && w[0].fault;
  assign fault_page_o = fault_page_q;
  assign fault_addr_o = {fault_pc_q, 1'b0};
  assign used_o = put_q - take_q;
  assign idle_o = put_q == take_q;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      {put_q, take_q, before_q, step_q, step_before_q, jump_put_q, jump_before_q, jump_take_q} <= '0;
      gave_q <= 1'b0;
    end else if (clear_i) begin
      {put_q, take_q, before_q, jump_put_q, jump_before_q, jump_take_q} <= '0;
      gave_q <= 1'b0;
    end else begin
      if (bad_i) begin
        put_q <= !late_i ? before_q : late_ends_i ? add(before_q, count(ends_q, late_jump_i))
                                                  : add(before_q, count(ends_q, 2'd3));
        step_q <= (AW + 1)'(up(8'(step_before_q), late_i));
        jump_put_q <= AW'(up(8'(jump_before_q), late_i));
      end else begin
        before_q <= put_q;
        step_before_q <= step_q;
        jump_before_q <= jump_put_q;
        if (here_i) begin
          put_q <= add(put_q, count(ends, last_i));
          step_q <= (AW + 1)'(up(8'(step_q), 1'b1));
          jump_put_q <= AW'(up(8'(jump_put_q), jumps_i && !fault_i));
        end
      end
      gave_q <= gives && empty && one;
      if (take_back_o) begin
        take_q <= before_q;
        jump_take_q <= jump_before_q;
      end else begin
        if (gives && one) take_q <= two ? {AW'(up(8'(take_q[AW:1]), 1'b1)), take_q[0]} : at_t'(up(8'(take_q), 1'b1));
        if (gives && one) jump_take_q <= AW'(up(8'(jump_take_q), jumps[0] || (two && jumps[1])));
      end
    end
`ifndef SYNTHESIS
  always @(posedge clk_i or negedge rst_ni) if (rst_ni) begin
    if (writes && !take_back_o && (32'(at_t'(end_at - take_q)) + 4 > PLACES))
      $error("slop_ooo_fetch_queue: a step without room");
    if (late_i && !bad_i) $error("slop_ooo_fetch_queue: a late guess for nothing");
    if (32'(AW'(jump_put_q - jump_take_q)) + 1 >= PLACES) $error("slop_ooo_fetch_queue: no place for a jump");
    if (here_i && bad_i) $error("slop_ooo_fetch_queue: a step while another one is taken back");
    if (!bad_i && (32'(used_o) > PLACES)) $error("slop_ooo_fetch_queue: more taken than put");
    for (int b = 0; b < 4; b++)
      if (take_row_q[b] != row(take_q, 2'(b))) $error("slop_ooo_fetch_queue: RAM %0d reads the wrong row", b);
    if (give_o[1] && (jumps == 2'b11)) $error("slop_ooo_fetch_queue: two branches or jumps");
    if ((give_o != 2'b00) && fault_o && (give_o != 2'b01)) $error("slop_ooo_fetch_queue: a fault is not alone");
  end
`endif
endmodule

module slop_ooo_fetch import slop_ooo_fetch_pkg::*, slop_ooo_pkg::*, slop_cache_pkg::*; #(
    parameter int unsigned NEAR    = 256,   // steps that the table of F1 knows,
    parameter int unsigned FAR     = 4096,  // and its second level in block RAM. 0: there is none
    parameter int unsigned TAG     = 13,    // bits of an address that the tables compare
    parameter int unsigned PAGES   = 16,
    parameter int unsigned PLACES  = 32,    // for instructions in the queue. Every step on its way has four
    parameter bit HAS_MMU = 1'b1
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
    input  wire  [1:0]  priv_i,             // the privilege level: another one from the cycle behind a steer on
    input  wire         satp_i,             // satp is written, in the cycle of a steer
    // Translation and PMP of va_o, which stays until there is an answer
    output wire  [63:0] va_o,
    input  wire         pa_ok_i,            // translated, and the PMP's verdict is known
    input  wire  [63:0] pa_i,
    input  wire         fault_i,            // the translation failed:
    input  wire         fault_page_i,       // with a page fault, not an access fault
    input  wire         allow_i,            // the PMP allows the word
    input  wire         page_allow_i,       // and all of its page, both in the cycle of pa_i
    output wire         page_first_o,       // va_o is asked for, and nothing older waits in here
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
    logic        word;                      // it is over at the end of a word
    logic [1:0]  last;                      // its last parcel
    logic        taken;                     // it goes on
    target_t     to;                        // here
    logic        fault, fault_page;         // instead of all that: pc could not be fetched
    branch_t     no;                        // of its branch or jump, if F1 knew it
  } step_t;
  typedef struct packed {                   // the tables
    meets_t      meets;
    target_t     to;
  } entry_t;
  // A row of the first table is for one parcel at which steps start. Its number
  // has that in its two upper bits, too, and they have a register beside pc_q.
  localparam int unsigned NW = $clog2(NEAR/4);
  function automatic logic [1:0] hash(input logic [63:1] pc);
    return pc[4+NW-:2] ^ pc[2:1];
  endfunction
  function automatic logic [64:0] hashed(input logic [63:1] pc);
    return {hash(pc), pc};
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
  logic        late_go;                     // it is guessed in this cycle
  logic        go;                          // F1 makes the step at pc_q
  logic        goes;                        // the same, if its page is known
  assign steer = flush_i.valid && flush_i.steer;
  assign wrong_guess = resolve_i.redirect && !flush_i.valid;       // (redirect only comes with valid)
  assign clear = flush_i.valid ? flush_i.steer : resolve_i.redirect;

  // ------------------------------------------------------------
  // F1: the path
  // ------------------------------------------------------------
  logic        boot_q;                      // the first cycle: pc_q comes from a strap, so its reset is no constant
  logic        leave_mark_q;                // behind a steer: a mark for the predictors, to come back to
  logic        stop_q;                      // behind a fault
  logic [63:1] pc_q;
  logic [1:0]  hash_q;                      // hash(pc_q)
  logic        redo_q;                      // this step was made before. Now it is known
  logic        redo_word_q;
  meets_t      redo_meets_q;
  target_t     redo_to_q;
  number_t     next_q, oldest_q;            // numbers
  logic [3:0]  mark_q;                      // the next mark without a number
  logic [18:1] went_q;                      // where the code went on after the last branch or jump:
                                            // only right in the cycle after that one
  // Pages
  logic        page_ok, page_split, page_fault, page_fault_page, page_asks, look_ok;
  logic [43:0] page, look_page;
  // What D1 found in the last cycle
  logic        bad_q;                       // F1 was wrong
  meets_t      really_q;                    // that is what the step meets,
  logic        really_word_q;
  logic [63:1] really_pc_q;
  logic [63:1] really_to;                   // and where that leads, if it is a branch or JAL
  // Where a branch or jump leads
  typedef struct packed {
    logic taken;
    logic ends;                             // the step ends behind it
    logic waits;                            // it cannot be guessed yet
  } guess_t;
  logic [1:0]  guesses;                     // for a branch at pc_q, at really_pc_q
  logic        branch_busy, jump_known, jump_busy, return_known, no_number;
  target_t     return_to, jump_to;
  function automatic guess_t guess(input meets_t m, input logic branch_taken, input logic back_known, input logic known,
                                   input logic busy, input logic none, input logic wait_branch);
    guess.taken = (m.kind == BRANCH) ? branch_taken : (m.kind == RETURN) ? back_known :
                  ((m.kind == INDIRECT) || (m.kind == INDIRECT_CALL)) ? known : m.kind != NOTHING;
    guess.ends = (m.kind == BRANCH) ? branch_taken || m.more : m.kind != NOTHING;
    guess.waits = (has_number(m.kind) && none) || (((m.kind == INDIRECT) || (m.kind == INDIRECT_CALL)) && busy) ||
                  ((m.kind == BRANCH) && wait_branch);
  endfunction
  // The step at pc_q
  entry_t      near;
  logic        near_hit, stored;            // stored: near or the registers for a step made again know it
  meets_t      info, meets;                 // what is known; and does it count?
  logic        fits, known, word, taken, ends;
  logic        runs;                        // F1 makes steps, if it knows the page
  logic        meets_one;                   // the step is made, and has a branch or jump
  guess_t      f1_guess, late_guess;
  logic [63:3] at, after;                   // the doubleword of the step, and the next one
  logic [1:0]  last;
  logic [63:1] behind, next, late_to;
  target_t     to;
  assign no_number = next_q == {!oldest_q[BRANCH_W], oldest_q[BRANCH_W-1:0]};
  always_comb begin
    word = redo_q ? redo_word_q : page_split;
    info = redo_q ? redo_meets_q : near.meets;
    // Behind the word that this step ends with: no matter
    fits = !page_fault && !(word && info.last[1] && !pc_q[2]);
    known = stored && fits;
    f1_guess = guess(info, guesses[0], return_known, jump_known, jump_busy, 1'b0, branch_busy);
    late_guess = guess(really_q, guesses[1], return_known, jump_known, jump_busy, no_number, branch_busy);
    at = bad_q ? really_pc_q[63:3] : pc_q[63:3];
    after = at + 61'd1;
    last = bad_q ? really_q.last : info.last;
    behind = {(last == 2'd3) ? after : at, 2'(last + 2'd1)};
    next = (word && !pc_q[2]) ? {at, 2'b10} : {after, 2'b00};
    to = (info.kind == RETURN) ? return_to : info.kind[2] ? jump_to : redo_q ? redo_to_q : near.to;
    late_to = !late_guess.taken ? behind : (really_q.kind == RETURN) ? address(return_to) :
              really_q.kind[2] ? address(jump_to) : really_to;
    meets = known ? info : '0;
    taken = known && f1_guess.taken;
    ends = known && f1_guess.ends;                // behind the branch or jump
    // What F1 knows needs nothing from the second level.
    // The page comes last. (With a fault the step meets nothing: fits.)
    meets_one = page_ok && (runs && stored && !known_far && fits && (info.kind != NOTHING) && !f1_guess.waits);
  end

  // Steps on their way: put_q is the place of the next one, take_q that of the one in D1.
  step_no_t    put_q, take_q;
  logic        room, hold;
  logic        commit_waits_q;              // the last wrong guess has not committed
  // The last branch or jump before that step: what F1 goes back to
  number_t     sure_no_q;                   // the next number,
  logic [3:0]  sure_mark_q;                 // the next mark without one,
  logic [4:0]  sure_at_q;                   // its mark,
  logic        sure_taken_q;                // its guess,
  logic [18:1] sure_went_q;                 // where the code went on
  // bad_q: F1 knew nothing of a jump there, and has met none since; F1 went on at the wrong address
  logic        late_q, bad_target_q;
  assign late = bad_q && late_q;
  // (Until the last wrong guess commits, flush_i has nothing else to say.)
  assign undo = bad_q && !late_q && !commit_waits_q && !flush_i.valid && !resolve_i.redirect;
  assign late_go = late && !clear && !late_guess.waits;
  assign late_moves = late_go && late_guess.ends;
  // (Without a number left, F1 does not look whether this step needs one.)
  assign runs = !boot_q && !leave_mark_q && !stop_q && !clear && !bad_q && room && !no_number;
  assign goes = runs && !known_far && !hold && !(known && f1_guess.waits);
  assign go = goes && (page_ok || page_fault);

  logic        f2_new_q;                    // the last step: the table of F1 did not know it
  logic [63:1] f2_pc_q;                     // where it began
  number_t     resolved;                    // the number behind the wrong guess
  assign resolved = {oldest_q[BRANCH_W] ^ (resolve_i.branch < oldest_q[BRANCH_W-1:0]), resolve_i.branch} +
                    number_t'(1);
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
      oldest_q <= number_t'(up(8'(oldest_q), commit_i));
      f2_new_q <= go && !page_fault && !stored;
      if (wrong_guess) commit_waits_q <= 1'b1;
      else if (flush_i.valid) commit_waits_q <= 1'b0;
      if (steer) next_q <= oldest_q;
      else if (wrong_guess) next_q <= resolved;
      else if (undo) next_q <= sure_no_q;
      else next_q <= number_t'(up(8'(next_q), (late_go && has_number(really_q.kind)) ||
                                              (meets_one && has_number(info.kind))));
      if (undo) mark_q <= sure_mark_q;
      else mark_q <= 4'(up(8'(mark_q), (leave_mark_q && !clear) || (late_go && !has_number(really_q.kind)) ||
                                       (meets_one && !has_number(info.kind))));
      if (clear || undo || late_moves || known_far) stop_q <= 1'b0;
      else if (go) stop_q <= page_fault;
      if (clear) redo_q <= 1'b0;
      else if (undo) redo_q <= !bad_target_q;
      else if (late_moves || known_far || go) redo_q <= 1'b0;
    end
  always_ff @(posedge clk_i) begin
    if (boot_q) {hash_q, pc_q} <= hashed(boot_pc_i[63:1]);
    else if (steer) {hash_q, pc_q} <= hashed(flush_i.pc[63:1]);
    else if (wrong_guess) {hash_q, pc_q} <= hashed(resolve_i.pc[63:1]);
    else if (undo) {hash_q, pc_q} <= hashed(bad_target_q ? really_to : really_pc_q);
    else if (late_moves) {hash_q, pc_q} <= hashed(late_to);
    else if (known_far) {hash_q, pc_q} <= hashed(f2_pc_q);
    else if (go) {hash_q, pc_q} <= !ends ? hashed(next) : f1_guess.taken ? hashed(address(to)) : hashed(behind);
    if (undo) begin
      redo_meets_q <= really_q;
      redo_word_q <= really_word_q;
      redo_to_q <= really_to[38:1];
    end
    f2_pc_q <= pc_q;                          // whether a step was made comes late: f2_new_q says it
  end

  slop_ooo_fetch_pages #(.PAGES(PAGES), .HAS_MMU(HAS_MMU)) u_pages (
      .clk_i, .rst_ni, .pc_i(pc_q), .wants_i(!boot_q && !stop_q),
      .moves_i(clear || undo || late_moves || known_far || boot_q), .step_i(goes),
      .empty_i(steer && !flush_i.to_head), .next_i(flush_i.pc[63:1]), .ok_o(page_ok), .page_o(page),
      .split_o(page_split), .fault_o(page_fault), .fault_page_o(page_fault_page),
      .look_i(resolve_i.pc[63:1]), .look_ok_o(look_ok), .look_page_o(look_page), .asks_o(page_asks), .va_o,
      .pa_ok_i, .pa_i,
      .fault_i, .fault_page_i, .allow_i, .page_allow_i);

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
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) learn_q <= 1'b0;
    else learn_q <= (undo || late_go) && !really_word_q;
  always_ff @(posedge clk_i) begin
    learn_pc_q <= really_pc_q;
    learn_entry_q <= '{meets: really_q, to: really_to[38:1]};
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
    (* ram_style = "distributed" *) logic [$bits(entry_t)-1:0] ram [NEAR/4];
    logic learns;
    row_t put;
    assign learns = learn_q && (learn_pc_q[4:3] == 2'(b));
    assign put = learns ? row_of(learn_pc_q) : fill_row_q;
    always_ff @(posedge clk_i)
      if (learns || (fill_q && fill_hit[b])) begin
        ram[near_at(put)] <= learns ? learn_entry_q : fill[b];
        tag_ram[near_at(put)] <= near_tag(put);
      end
    assign near_read[b] = ram[{hash_q, pc_q[5+:NW-2]}];
    assign near_read_tag[b] = tag_ram[{hash_q, pc_q[5+:NW-2]}];
  end
  assign near = near_read[pc_q[4:3]];
  assign near_hit = near_read_tag[pc_q[4:3]] == near_tag(row_of(pc_q));
  assign stored = redo_q || near_hit;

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
        else if (go) fresh_q <= ends;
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
      (* ram_style = "block" *) logic [$bits(far_t)-1:0] ram [FAR/4];
      far_t read_q;
      always_ff @(posedge clk_i) begin
        if (learn_q && (learn_pc_q[4:3] == 2'(b)))
          ram[far_at(row_of(learn_pc_q))] <= far_t'{tag: far_tag(row_of(learn_pc_q)), e: learn_entry_q};
        read_q <= ram[far_at(read_row)];
      end
      assign fill[b] = read_q.e;
      assign fill_hit[b] = (read_q.tag == far_tag(fill_row_q)) && (read_q.e.meets.kind != NOTHING);
    end
    // F1 has made a step, or is about to make one, without the entry that comes now.
    assign known_far = f2_new_q && fill_own_q && fill_hit[f2_pc_q[4:3]] && !clear;
    assign hold = fill_q && !fresh_q && !stored && fill_hit[pc_q[4:3]] &&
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
  // What the predictors hear of the branch or jump of this cycle
  typedef struct packed {
    logic any, branch, call, ret, indirect;
    logic taken;
  } sort_t;
  function automatic sort_t sort(input kind_e kind, input logic is_taken);
    sort.any = 1'b1;
    sort.branch = kind == BRANCH;
    sort.call = (kind == CALL) || (kind == INDIRECT_CALL);
    sort.ret = kind == RETURN;
    // For slop_jpred a direct call is one, too: only then does its mark know of the call.
    sort.indirect = (kind == INDIRECT) || (kind == INDIRECT_CALL) || (kind == CALL);
    sort.taken = is_taken;
  endfunction
  sort_t       gives;
  logic        redirect, back_taken;
  logic [4:0]  back_no;
  assign leaves_mark = leave_mark_q && !clear;
  assign gives = (late_go ? sort(really_q.kind, late_guess.taken) : '0) |
                 (meets_one ? sort(info.kind, f1_guess.taken) : '0);
  assign mark = (has_number(bad_q ? really_q.kind : info.kind) && !leave_mark_q) ? 5'(next_q[BRANCH_W-1:0])
                                                                                 : {1'b1, mark_q};
  assign redirect = clear || undo;
  // (A trap needs neither of them.)
  assign back_no = resolve_i.redirect ? 5'(resolve_i.branch) : sure_at_q;
  assign back_taken = resolve_i.redirect ? resolve_i.taken : sure_taken_q;
  // The predictors look at went_q only in the cycle after one of these or after a branch or
  // jump. So it does not wait for meets_one, which comes last.
  always_ff @(posedge clk_i)
    if (boot_q) went_q <= '0;
    else if (steer) went_q <= flush_i.pc[18:1];
    else if (wrong_guess) went_q <= resolve_i.pc[18:1];
    else if (undo) went_q <= bad_target_q ? really_to[18:1] : sure_went_q;
    else if (late_go) went_q <= late_to[18:1];
    else went_q <= f1_guess.taken ? to[18:1] : behind[18:1];
  slop_bpred #(.IW(BPRED_IW), .TABLES(BPRED_TABLES), .TW(BPRED_TAG), .HISTORY(BPRED_HISTORY),
               .ANY_ORDER(1'b1), .BRANCHES(NUM_BRANCHES), .PLACES(32)) u_bpred (
      .clk_i, .rst_ni, .pc_i(went_q[15:1]), .pc2_i({really_pc_q[6:1], pc_q[6:1]}), .br_i(1'b0),
      /* verilator lint_off PINCONNECTEMPTY */
      .taken_o(),
      /* verilator lint_on PINCONNECTEMPTY */
      .taken2_o(guesses), .busy_o(branch_busy), .give_i(1'b0), .give2_i(gives.branch),
      .give2_taken_i(bad_q ? late_guess.taken : f1_guess.taken),
      .redirect_i(redirect), .trap_i(steer), .taken_i(back_taken), .done_i(1'b0), .wrong_i(1'b0),
      .mem_go_i(1'b1), .mem_pc_i('0), .jalr_i(leaves_mark || (gives.any && !gives.branch)), .no_i(mark),
      .no_pc_i(bad_q ? really_pc_q[6:1] : pc_q[6:1]), .wrong_no_i(back_no), .commit_i,
      .commit_wrong_i(flush_i.valid && !flush_i.steer), .oldest_i(5'(oldest_q[BRANCH_W-1:0])));
  slop_jpred #(.IW(JPRED_IW), .ANY_ORDER(1'b1), .BRANCHES(32)) u_jpred (
      .clk_i, .rst_ni, .pc_i(went_q), .jump_i(gives.taken),
      .call_i(gives.call), .after_i(behind[38:1]), .ret_i(gives.ret), .ind_i(gives.indirect), .ret_known_o(return_known),
      .ret_o(return_to), .priv_i, .satp_i,
      .known_o(jump_known), .to_o(jump_to), .busy_o(jump_busy), .ex_jump_i(back_taken),
      .ex_to_i(resolve_i.pc[38:1]),         // only a wrong guess learns something
      .done_i(1'b0), .ex_call_i(1'b0), .ex_ret_i(1'b0), .ex_ind_i(1'b0), .ex_guessed_i(1'b0),
      .ex_wrong_i(1'b0), .mem_go_i(1'b1), .give_i(leaves_mark || gives.any), .no_i(mark), .wrong_no_i(back_no),
      .none_i(next_q == oldest_q), .oldest_i(5'(oldest_q[BRANCH_W-1:0])), .commit_i,
      .commit_wrong_i(flush_i.valid && !flush_i.steer), .calls_i, .redirect_i(redirect), .trap_i(steer));

  // ------------------------------------------------------------
  // I$: one request for each step, in the same order
  // ------------------------------------------------------------
  // F1 does not wait for the I$. What it does not take at once waits in pa_ram.
  // Of these steps the bytes are wanted, have been asked for, and have come. If F1
  // makes a step again, the first one is ahead of put_q: once is enough. After a
  // wrong guess the I$ is asked at once, one cycle before F1 makes the step.
  step_no_t    want_q, ask_q, got_q;
  logic        waiting, asks, sent;
  logic        full;                        // no place for another step
  logic        out_q, out_old_q;            // an answer is to come; nobody wants it any more
  logic [55:2] pa, pa_new;
  step_no_t    d1_at_q, kept;               // bad_q: the place of the step; the first one without bytes
  logic        d1_may, d1_there;            // D1 has a step, and goes on: unless known_far takes it away
  logic        put_step;                    // F1 writes its step, if it makes one
  step_t       f1_step;
  (* ram_style = "distributed" *) logic [55:2] pa_ram [STEPS];
  (* ram_style = "distributed" *) logic [64:0] bytes_ram [STEPS];   // {wide, data}
  (* ram_style = "distributed" *) logic [$bits(step_t)-1:0] step_ram [STEPS];
  assign full = step_no_t'(put_q - take_q) == step_no_t'(STEPS);
  assign waiting = (ask_q != want_q) && !clear;
  assign asks = wrong_guess ? look_ok : runs && !known_far && page_ok && (want_q == put_q);
  assign pa_new = wrong_guess ? {look_page, resolve_i.pc[11:2]} : {page, pc_q[11:2]};
  // Not from waiting and pa_new, which know of the steer: then there is no request.
  assign pa = wrong_guess ? {look_page, resolve_i.pc[11:2]} : (ask_q != want_q) ? pa_ram[ask_q[SW-1:0]]
                                                                                 : {page, pc_q[11:2]};
  assign ireq_valid_o = (waiting || asks) && !block_i && !(bad_q && !clear) && !steer;
  assign ireq_addr_o = {8'd0, pa, 2'b00};
  assign sent = ireq_valid_o && ireq_ready_i;

  // Capture the answer before driving the distributed RAM. Its slot is
  // the one on arrival, even across a redirect or a rewind. As before,
  // out_old_q stops got_q advancing, but does not cancel the write.
  logic          wr_valid_q;
  logic [SW-1:0] wr_slot_q;
  logic [64:0]   wr_bytes_q;
  always_ff @(posedge clk_i) begin
    if (asks) pa_ram[clear ? '0 : want_q[SW-1:0]] <= pa_new;
    wr_valid_q <= irsp_valid_i;
    wr_slot_q <= got_q[SW-1:0];
    wr_bytes_q <= {irsp_wide_i, irsp_rdata_i};
    if (wr_valid_q) bytes_ram[wr_slot_q] <= wr_bytes_q;
    if (put_step) step_ram[put_q[SW-1:0]] <= f1_step;
  end
  function automatic logic [64:0] bytes_at(input logic [SW-1:0] place);
    return (wr_valid_q && (wr_slot_q == place)) ? wr_bytes_q : bytes_ram[place];
  endfunction

  assign put_step = !bad_q && !full;
  assign f1_step = '{pc: pc_q, meets: meets, word: word, taken: taken, to: to, fault: page_fault,
                     last: page_fault ? pc_q[2:1] : ends ? info.last : {!word || pc_q[2], 1'b1},
                     fault_page: page_fault_page, no: next_q[BRANCH_W-1:0]};
  // D1 has its step and the bytes in registers: they are read one cycle before, for
  // the same step and for the next one. What is written in that cycle goes past the
  // RAMs. When take_q goes somewhere else there is no step in the next cycle, and also
  // when known_far takes the step away: so d1_may is enough here.
  step_t             d1;
  logic [64:0]       d1_bytes, saved_bytes_q;
  logic              bypass_q;
  logic [1:0]        same_slot;
  step_t [1:0]       soon;
  logic [1:0][64:0]  soon_bytes;
  for (genvar n = 0; n < 2; n++) begin : g_soon
    logic [SW-1:0] place;
    assign place = take_q[SW-1:0] + SW'(n);
    assign soon[n] = (put_step && (put_q[SW-1:0] == place)) ? f1_step : step_ram[place];
    assign soon_bytes[n] = bytes_at(place);
    assign same_slot[n] = got_q[SW-1:0] == place;
  end
  always_ff @(posedge clk_i) begin
    d1 <= soon[d1_may];
    saved_bytes_q <= soon_bytes[d1_may];
    bypass_q <= irsp_valid_i && same_slot[d1_may];
  end
  // The newest answer wins even on consecutive writes to the same slot.
  // Select after the registers so neither I$ data nor valid drives the RAM
  // or a wide bypass mux on the cycle of the hit.
  assign d1_bytes = bypass_q ? wr_bytes_q : saved_bytes_q;
  assign kept = step_no_t'(up(8'(d1_at_q), !bad_target_q));
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      {put_q, take_q, want_q, ask_q, got_q, d1_at_q} <= '0;
      out_q <= 1'b0;
      out_old_q <= 1'b0;
    end else begin
      out_q <= sent || (out_q && !irsp_valid_i);
      if (sent) out_old_q <= 1'b0;
      else if ((clear || undo || late_moves) && !irsp_valid_i) out_old_q <= out_q;
      if (!bad_q) d1_at_q <= take_q;
      take_q <= undo ? d1_at_q : step_no_t'(up(8'(take_q), d1_there));
      if (clear) begin
        {put_q, take_q, got_q} <= '0;
        want_q <= step_no_t'(asks);
        ask_q <= step_no_t'(sent);
      end else if (undo || late_moves) begin
        // The bytes of a step that is made again stay, so uncached memory is not read
        // again for it. (Two steps in one word, with a branch between them, read it twice.)
        put_q <= step_no_t'(up(8'(d1_at_q), late));
        {want_q, ask_q, got_q} <= {3{kept}};
      end else begin
        if (known_far) put_q <= put_q - step_no_t'(1);
        else if (go) put_q <= step_no_t'(up(8'(put_q), 1'b1));
        want_q <= step_no_t'(up(8'(want_q), asks));
        ask_q <= step_no_t'(up(8'(ask_q), sent));
        got_q <= step_no_t'(up(8'(got_q), irsp_valid_i && !out_old_q));
      end
    end

  // ------------------------------------------------------------
  // D1: was F1 right?
  // ------------------------------------------------------------
  // The answer is late in the cycle, so it only goes into bad_q. All else goes on
  // as if F1 was right, and the next cycle puts it back if not.
  //
  // If F1 knew nothing of a branch or jump here, and has met none since, the
  // predictors have not moved on. Then it is not too late: it is guessed now, and if
  // it is not taken, nothing is lost.
  logic [3:0][15:0] parcel, prior;
  logic             wide_answer, d1_word, d1_right, right, right_target, wrong_target;
  meets_t           really;
  logic [3:0]       ends_at, wide_at, opens;
  logic             checked_q, taken_q;     // there was a step; with a jump, as F1 said
  logic [2:0]       ahead_q;                // steps with a branch or jump that F1 knew, and D1 has not let pass
  logic             none_ahead;             // there is none in the next cycle
  target_t          said_q;                 // F1 went on here behind it
  logic [3:0][20:1] hops;                   // by parcel: if a branch or JAL ends here, how far it goes
  logic [20:1]      hop_q;                  // that of really_q,
  logic [63:1]      code_pc_q;              // and its address
  logic             drop_q;                 // F1 has made the step of the last cycle again
  // What the step before this one ends with, and as it was one cycle before: undo needs that.
  typedef struct packed {
    logic [15:0] low;                       // its last parcel: the first half of an instruction, if half_q
    logic [63:1] pc;
    first_t      first;                     // what low says
  } low_t;
  low_t             low_q, low_was_q;
  logic             half_q, half_was_q;
  logic [$clog2(PLACES):0] used;
  logic             queue_idle, room_q;
  logic             leaves, passes;         // the step of really_q has a branch or jump, and was right; or it is now
  assign {wide_answer, parcel} = d1_bytes;
  assign d1_word = d1.word || !wide_answer;
  slop_ooo_fetch_look u_look (
      .parcel_i(parcel), .start_i(d1.pc[2:1]), .word_i(d1_word), .half_i(half_q), .low_i(low_q.low),
      .first_i(low_q.first), .said_i(d1.meets), .right_o(right), .meets_o(really), .ends_o(ends_at),
      .wide_o(wide_at), .prior_o(prior), .opens_o(opens));
  slop_ooo_fetch_target u_target (
      .hop_i(hop_q), .pc_i(code_pc_q), .said_i(address(said_q)), .to_o(really_to),
      .right_o(right_target));
  // Where the last parcel of the branch or jump is comes late: so all four are ready.
  for (genvar i = 0; i < 4; i++) begin : g_hop
    assign hops[i] = hop(wide_at[i], {parcel[i], prior[i]});
  end
  assign d1_may = (take_q != put_q) && (d1.fault || (got_q != take_q)) && !bad_q;
  assign d1_there = d1_may && !(known_far && (step_no_t'(take_q + step_no_t'(1)) == put_q));
  assign d1_right = d1.fault || (right && (d1.word || wide_answer));
  assign wrong_target = checked_q && taken_q && !really_q.kind[2] && !right_target;
  assign leaves = checked_q && !bad_q && (really_q.kind != NOTHING);
  assign passes = late_go || leaves;
  assign none_ahead = !meets_one && ((ahead_q == 3'd0) || ((ahead_q == 3'd1) && leaves));
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      bad_q <= 1'b0;
      bad_target_q <= 1'b0;
      checked_q <= 1'b0;
      drop_q <= 1'b0;
      {half_q, half_was_q} <= '0;
      sure_no_q <= '0;
      sure_mark_q <= '0;
      ahead_q <= '0;
    end else begin
      if (clear || undo || late_go) ahead_q <= '0;
      else if (meets_one && !leaves) ahead_q <= ahead_q + 3'd1;
      else if (!meets_one && leaves) ahead_q <= ahead_q - 3'd1;
      if (steer) sure_no_q <= oldest_q;
      else if (wrong_guess) sure_no_q <= resolved;
      else sure_no_q <= number_t'(up(8'(sure_no_q), passes && has_number(really_q.kind)));
      if (clear) sure_mark_q <= mark_q;
      else sure_mark_q <= 4'(up(8'(sure_mark_q), leave_mark_q || (passes && !has_number(really_q.kind))));
      checked_q <= d1_there && !clear;
      drop_q <= d1_may && !d1_there && !clear;
      if (clear || undo || late_go) begin
        bad_q <= 1'b0;
        bad_target_q <= 1'b0;
      end else if (!bad_q) begin
        bad_q <= wrong_target || (d1_there && !d1_right);
        bad_target_q <= wrong_target;
      end
      if (clear || late_moves) half_q <= 1'b0;
      else if (undo) half_q <= half_was_q;
      else if (d1_there) half_q <= !d1.fault && opens[d1.last];
      if (!bad_q) half_was_q <= half_q;
    end
  always_ff @(posedge clk_i) begin
    if (!bad_q && !wrong_target) begin
      really_q <= really;
      really_word_q <= d1_word;
      really_pc_q <= d1.pc;
      late_q <= (d1.meets.kind == NOTHING) && (d1.word || wide_answer) && none_ahead;
      taken_q <= d1.taken;
      said_q <= d1.to;
      hop_q <= hops[really.last];
      code_pc_q <= (really.wide && (really.last == d1.pc[2:1])) ? low_q.pc
                                                                 : {d1.pc[63:3], really.last - 2'(really.wide)};
    end
    if (d1_there) low_q <= '{low: parcel[d1.last], pc: {d1.pc[63:3], d1.last}, first: first_half(parcel[d1.last])};
    else if (undo) low_q <= low_was_q;
    if (!bad_q) low_was_q <= low_q;
    if (wrong_guess) begin
      sure_at_q <= 5'(resolve_i.branch);
      sure_taken_q <= resolve_i.taken;
      sure_went_q <= resolve_i.pc[18:1];
    end else if (leave_mark_q) begin
      sure_at_q <= mark;
      sure_taken_q <= 1'b0;
      sure_went_q <= went_q;
    end else if (undo && bad_target_q) begin
      sure_went_q <= really_to[18:1];
    end else if (passes) begin
      sure_at_q <= has_number(really_q.kind) ? 5'(sure_no_q[BRANCH_W-1:0]) : {1'b1, sure_mark_q};
      sure_taken_q <= bad_q ? late_guess.taken : taken_q;
      sure_went_q <= bad_q ? late_to[18:1] : taken_q ? said_q[18:1]
                                                    : {really_pc_q[18:3], 2'b00} + 18'(really_q.last) + 18'd1;
    end
  end

  // ------------------------------------------------------------
  // D2: two instructions
  // ------------------------------------------------------------
  jump_t d1_jump, late_jump;
  assign d1_jump = '{taken: d1.taken, to: d1.to, no: d1.no};
  assign late_jump = '{taken: late_guess.taken, to: late_to[38:1], no: sure_no_q[BRANCH_W-1:0]};
  slop_ooo_fetch_queue #(.PLACES(PLACES)) u_queue (
      .clk_i, .rst_ni, .clear_i(clear), .here_i(d1_may), .parcel_i(parcel), .prior_i(prior), .ends_i(ends_at),
      .wide_i(wide_at), .pc_i(d1.pc), .last_i(d1.last), .half_i(half_q), .low_i(low_q.low), .low_pc_i(low_q.pc),
      .jumps_i(d1.meets.kind != NOTHING), .jump_i(d1.meets.last), .to_i(d1_jump), .fault_i(d1.fault),
      .fault_page_i(d1.fault_page), .bad_i(bad_q || drop_q), .stays_i(bad_target_q), .late_i(late_go),
      .late_jump_i(really_q.last), .late_ends_i(late_guess.ends), .late_to_i(late_jump), .used_o(used),
      .idle_o(queue_idle), .room_i, .give_o, .take_back_o, .instr_o, .branch_o, .fault_o, .fault_page_o, .fault_addr_o);
  // Every step on its way finds room for four instructions. One more may come in
  // the cycle in which this is counted.
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) room_q <= 1'b1;
    else room_q <= clear || (32'(used) + 4 * 32'(step_no_t'(put_q - take_q)) + 8 <= PLACES);
  assign room = room_q && !full;
  assign ireq_first_o = queue_idle && (ask_q == take_q) && !clear;
  // All steps before pc_q have left D1, and it found nothing wrong with the last one. (A wrong
  // target is found one cycle later. Then the jump itself is still in the queue or in decode.)
  assign page_first_o = page_asks && queue_idle && (put_q == take_q) && !bad_q;

`ifndef SYNTHESIS
  // The steps in D1 lie behind each other, as F1 said.
  logic        begun_q;
  logic [63:1] goes_on_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begun_q <= 1'b0;
    else begun_q <= (begun_q || d1_there) && !clear && !undo && !late_moves;
  always_ff @(posedge clk_i)
    if (d1_there) goes_on_q <= d1.taken ? address(d1.to) : {d1.pc[63:3], d1.last} + 63'd1;
  number_t numbers;
  assign numbers = next_q - oldest_q;
  // went_q, and what it was when it counted
  logic        went_counts_q;
  logic [18:1] went_was_q, went;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) went_counts_q <= 1'b1;
    else went_counts_q <= redirect || late_go || meets_one;
  assign went = went_counts_q ? went_q : went_was_q;
  always_ff @(posedge clk_i) went_was_q <= went;
  // The last redirect of the predictors came from the core, not from D1.
  logic core_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) core_q <= 1'b0;
    else if (redirect) core_q <= clear;
  always @(posedge clk_i or negedge rst_ni) if (rst_ni) begin
    if (boot_q && clear) $error("slop_ooo_fetch: a redirect before anything was fetched");
    if (resolve_i.redirect && !resolve_i.valid) $error("slop_ooo_fetch: a redirect without a branch");
    if (flush_i.valid && !flush_i.steer && !commit_waits_q)
      $error("slop_ooo_fetch: a wrong guess commits that nobody has found");
    if (flush_i.valid && !flush_i.steer && !core_q)
      $error("slop_ooo_fetch: the predictors would learn from a redirect of D1");
    if (32'(numbers) > NUM_BRANCHES) $error("slop_ooo_fetch: too many branches on their way");
    if (d1_there && begun_q && (d1.pc != goes_on_q)) $error("slop_ooo_fetch: the path has a gap at %h", {d1.pc, 1'b0});
    if (late && ((next_q != sure_no_q) || (mark_q != sure_mark_q) || (went != sure_went_q)))
      $error("slop_ooo_fetch: a late guess, but the predictors have moved on");
    if (!went_counts_q && (leave_mark_q || u_bpred.moved_q || u_jpred.jumped_q || u_jpred.start_q))
      $error("slop_ooo_fetch: a predictor looks at went_q too late");
    if (late_go && (really_q.kind == NOTHING)) $error("slop_ooo_fetch: a late guess for nothing");
    if (gives.branch && branch_busy) $error("slop_ooo_fetch: a branch before its lookup finished");
    if (right_target != (address(said_q) == really_to)) $error("slop_ooo_fetch: wrong about a target");
    if (bad_target_q && !(really_q.kind inside {BRANCH, JUMP, CALL}))
      $error("slop_ooo_fetch: a target of something that is no branch or JAL");
    if (irsp_valid_i && !out_q) $error("slop_ooo_fetch: an answer without a request");
    if (d1_may && (d1 != step_ram[take_q[SW-1:0]])) $error("slop_ooo_fetch: D1 has another step");
    if (d1_may && (d1_bytes != bytes_at(take_q[SW-1:0])))
      $error("slop_ooo_fetch: D1 has the bytes of another step");
    if (hash_q != hash(pc_q)) $error("slop_ooo_fetch: hash_q does not belong to pc_q");
    if (asks && (step_no_t'(want_q - take_q) >= step_no_t'(STEPS)) && !clear)
      $error("slop_ooo_fetch: a request without a place for its bytes");
  end
`endif
endmodule
/* verilator lint_on UNUSEDSIGNAL */
`default_nettype wire
