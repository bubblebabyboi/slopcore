// Jump predictor (#182): guesses where indirect jumps and returns go.
// docs/CORE.md, "Jump predictor", explains it with an example.
//
// Returns: a stack of 8 return addresses. IF pushes and pops it before EX
// has seen the calls and returns, so a redirect takes the pointer back, and
// the entry that the wrong path popped and may have overwritten (Skadron et
// al., 1998).
//
// Indirect jumps, that is JALR other than returns: three tables of targets
// in block RAM. Table 0 is picked by the start of the block, the address
// where the code went on after the last taken jump or branch. Up to the next
// jump the code is a straight line, so this names the jump before IF gets
// there. A jump whose target in table 0 was wrong gets an entry in table 1
// or 2 as well (a cascade: Driesen and Hoelzle, 1998). These are picked by
// the block and the path, 16 bits made of the last 16 starts (Nair, 1995;
// Chang, Hao and Patt, 1997). A block RAM answers a cycle later and the tag
// compare takes another one: from the third cycle of a block the guess
// waits in a register.
//
// Guesses are hints: EX checks each one. But until then the core runs what is there,
// so nobody may choose for another one where that is (#400): an entry counts only
// for the privilege level that made it, and a write to satp empties everything.
// So each level has a return stack of its own, and the path begins again when the
// level changes. Block RAM cannot be emptied at once: g_tables.
//
// With ANY_ORDER = 1 it fits the out-of-order core, as slop_bpred does: what is
// needed to go back is kept by number, a jump is learned when it commits, and
// calls keep their return addresses until then in a ring, where no wrong path
// can write over one that is still needed (g_any_order).
`default_nettype none
module slop_jpred #(
    parameter int unsigned IW = 9,      // 2**IW entries in each table; 0: no tables
    parameter bit          ANY_ORDER = 1'b0,
    // Branches on their way at a time, with ANY_ORDER = 1 branches and JALR
    parameter int unsigned BRANCHES = ANY_ORDER ? 16 : 4,
    localparam int unsigned BW = $clog2(BRANCHES)
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    // IF: its pc, and what it hands to ID in this cycle.
    /* verilator lint_off UNUSEDSIGNAL */ // without tables
    input  wire [18:1] pc_i,
    input  wire        jump_i,          // it goes on somewhere else: a jump or
                                        // a branch guessed taken
    input  wire        call_i,          // a call that returns to after_i
    input  wire [38:1] after_i,
    input  wire        ret_i,           // a return: no call at the same time
    input  wire        ind_i,           // an indirect jump, with or without a guess
    output wire        ret_known_o,     // the stack knows where the next return goes:
    output wire [38:1] ret_o,           // here
    output logic       known_o,         // where the next indirect jump goes,
    output logic [38:1] to_o,           // if known
    output wire        busy_o,          // the tables have not answered for this block yet
    // The instruction in EX, or number wrong_no_i:
    input  wire        ex_jump_i,       // it goes on somewhere else: to
    input  wire [38:1] ex_to_i,
    // The in-order core. EX: an instruction leaves it.
    input  wire        done_i,
    input  wire        ex_call_i,
    input  wire        ex_ret_i,
    input  wire        ex_ind_i,
    input  wire        ex_guessed_i,    // IF followed a guess
    input  wire        ex_wrong_i,      // that was wrong, or there was none
    // MEM: its instruction moves on, so nothing before it can trap.
    input  wire        mem_go_i,
    // ANY_ORDER = 1: branches and JALR have numbers. At most one per cycle
    // goes to ID,
    input  wire          give_i,
    input  wire [BW-1:0] no_i,          // with this number.
    input  wire [BW-1:0] wrong_no_i,    // redirect_i without trap_i: behind this one
    input  wire          none_i,        // none is on its way,
    input  wire [BW-1:0] oldest_i,      // else this is the oldest one
    input  wire          commit_i,      // It commits,
    input  wire          commit_wrong_i,  // and its guess was wrong
    input  wire [1:0]    calls_i,       // Direct calls that commit. They have no number
    /* verilator lint_on UNUSEDSIGNAL */
    // Fetch starts again somewhere else, because of EX or of a trap.
    input  wire        redirect_i,
    input  wire        trap_i,
    // The privilege level of fetch. Another one, or a write to satp, comes with a
    // redirect, and in the cycle behind that nothing is handed over or committed.
    input  wire [1:0]  priv_i,          // from that cycle on
    input  wire        satp_i           // satp is written, together with the redirect
);
  localparam int unsigned PW = 16;      // path bits
  localparam int unsigned TW = 8;       // tag bits
  // Indirect jumps are counted modulo NUMS, so that the next one and those on
  // their way have different numbers. (In the in-order core the one in MEM
  // is not needed any more.) That core counts returns in the same way.
  localparam int unsigned NUMS = 2 ** $clog2(ANY_ORDER ? BRANCHES + 1 : BRANCHES);
  typedef logic [$clog2(NUMS)-1:0] num_t;

  // ------------------------------------------------------------
  // The first cycle of another level, or with another satp
  // ------------------------------------------------------------
  logic [1:0] level_q;                  // priv_i, one cycle later
  logic       satp_q;
  logic       other;                    // the level is another one,
  logic       fresh;                    // or satp
  assign other = level_q != priv_i;
  assign fresh = other || satp_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      level_q <= 2'b11;
      satp_q <= 1'b0;
    end else begin
      level_q <= priv_i;
      satp_q <= satp_i;
    end

  // ------------------------------------------------------------
  // What IF has handed over, what of it has left EX, and MEM
  // ------------------------------------------------------------
  typedef struct packed {
    logic [PW-1:0] path;
    num_t          no;                  // indirect jumps
  } state_t;
  // One more, without a carry chain: fetch says late whether to count. (Up to 8 bits.)
  function automatic logic [7:0] up(logic [7:0] no, logic one);
    for (int i = 0; i < 8; i++) up[i] = no[i] ^ (one && (&(no | ~8'((1 << i) - 1))));
  endfunction
`ifndef SYNTHESIS
  initial if ($bits(num_t) > 8) $error("slop_jpred: up() has 8 bits");
`endif
  function automatic logic [PW-1:0] add(logic [PW-1:0] path, logic [16:1] start);
    add = path << 1;
    add[7:0] ^= start[8:1] ^ start[16:9];
  endfunction

  state_t        if_q;
  state_t        back;                  // a redirect goes back to this,
  logic          back_jumped;           // and pc_i is not in its path yet
  logic          jumped_q;              // IF has jumped: pc_i is not in path yet
  /* verilator lint_off UNUSEDSIGNAL */ // without tables
  logic          start_q;               // the first cycle of a block
  // An indirect jump to learn: load what is known about it, then do it.
  logic          found, found_guessed, learn;
  num_t          found_no;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [PW-1:0] path;
  assign path = other ? '0 : jumped_q ? add(if_q.path, pc_i[16:1]) : if_q.path;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      if_q <= '0;
      jumped_q <= 1'b0;
      start_q <= 1'b0;
    end else begin
      jumped_q <= jump_i || (redirect_i && back_jumped);
      start_q <= jump_i || redirect_i;
      if (redirect_i) begin
        if_q <= back;
      end else begin
        if_q.path <= path;
        if_q.no <= num_t'(up(8'(if_q.no), ind_i));
      end
    end
  end

  // ------------------------------------------------------------
  // The return stack: 8 entries for each level
  // ------------------------------------------------------------
  // Above it the two cores differ: when a call is written, and what a wrong path
  // has to give back.
  (* ram_style = "distributed" *) logic [38:1] stack_ram [32];  // by level and place
  logic [31:0]     there_q;             // written since satp was
  logic [3:0][2:0] top_q;               // the newest entry when the level was left
  logic            put, put_there, get_there;
  logic [2:0]      put_at, get_at;
  logic [38:1]     put_to, get_to;
  logic [2:0]      left_top;            // the newest entry now, without what is on its way
  assign get_to = stack_ram[{level_q, get_at}];
  // there_q learns of a write one cycle later.
  logic [4:0]      place_q;
  logic            put_q, put_there_q;
  assign get_there = (put_q && (place_q == {level_q, get_at})) ? put_there_q : there_q[{level_q, get_at}];
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      there_q <= '0;
      top_q <= '0;
      {put_q, put_there_q, place_q} <= '0;
    end else begin
      {put_q, put_there_q, place_q} <= {put && !satp_q, put_there, level_q, put_at};
      for (int i = 0; i < 32; i++)
        if (satp_q || ((i / 8) == 2)) there_q[i] <= 1'b0;        // there is no level 2
        else if (put_q && (place_q == 5'(i))) there_q[i] <= put_there_q;
      top_q[level_q] <= left_top;
      top_q[2] <= '0;
    end
  always_ff @(posedge clk_i) if (put) stack_ram[{level_q, put_at}] <= put_to;
`ifndef SLOP_RANDOM_TABLES   // core-xinit
  initial for (int i = 0; i < 32; i++) stack_ram[i] = '0;
`endif

  if (!ANY_ORDER) begin : g_in_order
    state_t ex_q, mem_q, ex_d;
    always_comb begin
      ex_d = trap_i ? mem_q : ex_q;
      if (done_i) begin
        ex_d.no = ex_q.no + num_t'(ex_ind_i);
        if (ex_jump_i) ex_d.path = add(ex_q.path, ex_to_i[16:1]);
      end
    end
    assign back = ex_d;
    assign back_jumped = 1'b0;
    // (A trap may still throw the jump away; then it is learned twice.)
    assign found = 1'b1;
    assign found_no = ex_q.no;
    assign found_guessed = ex_guessed_i;
    assign learn = done_i && ex_ind_i && ex_wrong_i;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ex_q <= '0;
        mem_q <= '0;
      end else begin
        ex_q <= ex_d;
        if (mem_go_i && !trap_i) mem_q <= ex_q;
        if (other) {ex_q.path, mem_q.path} <= '0;
      end
    end

    // What the last return took from the stack comes back with a redirect: a call on
    // the wrong path may have written over that entry.
    typedef struct packed {
      logic [2:0] top;                  // the newest entry
      num_t       pops;                 // returns
    } stack_t;
    function automatic stack_t move(stack_t s, logic call, logic ret);
      move.top = s.top + 3'(call) - 3'(ret);
      move.pops = s.pops + num_t'(ret);
    endfunction
    stack_t      if_stack_q, ex_stack_q, mem_stack_q, ex_stack_d;
    logic [2:0]  popped_at_q;
    logic [38:1] popped_q;
    logic        popped_there_q, back_again;
    assign get_at = if_stack_q.top;
    assign ret_o = get_to;
    assign ret_known_o = get_there;
    assign left_top = ex_stack_q.top;
    assign back_again = redirect_i && (if_stack_q.pops != ex_stack_d.pops);
    assign put = back_again || call_i;
    assign put_at = back_again ? popped_at_q : if_stack_q.top + 3'd1;
    assign put_to = back_again ? popped_q : after_i;
    assign put_there = !back_again || popped_there_q;
    assign ex_stack_d = done_i ? move(ex_stack_q, ex_call_i, ex_ret_i) : trap_i ? mem_stack_q : ex_stack_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        if_stack_q <= '0;
        ex_stack_q <= '0;
        mem_stack_q <= '0;
      end else begin
        if_stack_q <= redirect_i ? ex_stack_d : move(if_stack_q, call_i, ret_i);
        ex_stack_q <= ex_stack_d;
        if (mem_go_i && !trap_i) mem_stack_q <= ex_stack_q;
        if (other) {if_stack_q.top, ex_stack_q.top, mem_stack_q.top} <= {3{top_q[priv_i]}};
      end
    end
    always_ff @(posedge clk_i) if (ret_i) {popped_at_q, popped_there_q, popped_q} <= {get_at, get_there, get_to};
`ifndef SLOP_RANDOM_TABLES   // core-xinit
    initial {popped_at_q, popped_there_q, popped_q} = '0;
`endif
`ifndef SYNTHESIS
    always @(posedge clk_i or negedge rst_ni) if (rst_ni)
      if (trap_i && (done_i || !redirect_i))
        $error("slop_jpred: a trap without a redirect, or EX goes on");
`endif
  end else begin : g_any_order
    // By number of a branch or JALR: the state before it, and what it is.
    typedef struct packed {
      state_t from;
      logic   ind;
      logic   guessed;
    } mark_t;
    (* ram_style = "distributed" *) logic [$bits(mark_t)-1:0] mark_ram [BRANCHES];
    mark_t mark;
    logic  wrong_ind_q;                 // the last one that was wrong is an indirect jump
    // A trap goes back to the oldest one that has not committed. If none is on
    // its way, that is the next one.
    assign mark = mark_ram[trap_i ? oldest_i : wrong_no_i];
    always_comb begin
      if (trap_i && none_i) begin
        back.path = path;
        back.no = if_q.no;
      end else begin
        back.path = mark.from.path;
        back.no = mark.from.no + num_t'(mark.ind && !trap_i);
      end
    end
    assign back_jumped = !trap_i && ex_jump_i;
    assign found = redirect_i && !trap_i;
    assign found_no = mark.from.no;
    assign found_guessed = mark.guessed;
    assign learn = commit_wrong_i && wrong_ind_q;
    always_ff @(posedge clk_i) begin
      if (give_i) mark_ram[no_i] <= mark_t'{from: '{path: path, no: if_q.no}, ind: ind_i, guessed: jump_i};
      if (found) wrong_ind_q <= mark.ind;
    end

    // The return stack in two parts. A call puts its return address into the next
    // place of a ring, with the number of the entry below it (Jourdan et al.,
    // 1996). So a call behind a return writes over nothing, and to go back it is
    // enough to know which entry was the newest. When the call has committed, its
    // entry moves to a stack of 8: that is where the callers from long ago are.
    // One entry moves per cycle. More than 32 calls that have not moved write over
    // each other; that costs wrong guesses, until they have.
    typedef logic [5:0] call_no_t;      // calls, counted modulo twice the ring
    typedef struct packed {
      logic       in_ring;              // else it has moved, and all below it too
      call_no_t   no;                   // of the call
    } entry_t;
    typedef struct packed {
      logic [2:0]  place;               // where it goes in the stack of 8
      logic [38:1] to;
    } call_t;
    typedef struct packed {
      entry_t     newest;
      logic [2:0] top;                  // its place in the stack of 8
      call_no_t   next;                 // number of the next call
    } returns_t;
    (* ram_style = "distributed" *) logic [$bits(call_t)-1:0] ring_ram [32];
    (* ram_style = "distributed" *) logic [$bits(entry_t)-1:0] below_ram [32];
    (* ram_style = "distributed" *) logic [$bits(returns_t)-1:0] behind_ram [BRANCHES];  // by number: behind it
    returns_t   ret_q;                  // before what IF hands over
    returns_t   from;                   // the same, or what a redirect goes back to
    returns_t   behind;                 // and after a return or a call
    returns_t   old_q, old_d;           // behind the last instruction that has committed
    entry_t     below;
    logic [1:0] more;
    call_no_t   moved_q;                // calls before this one have moved
    logic       moves;
    call_t      moving;
    // An entry as it is now. It is at most 32 calls away.
    function automatic entry_t now(entry_t entry, call_no_t moved);
      now.in_ring = entry.in_ring && (call_no_t'(entry.no - moved) < 6'd32);
      now.no = entry.no;
    endfunction
    assign get_at = ret_q.top;
    // The low bits of a call are .to, and those of returns_t .next. A RAM of structs would
    // become registers in Vivado, so the RAMs hold vectors.
    assign ret_o = ret_q.newest.in_ring ? 38'(ring_ram[ret_q.newest.no[4:0]]) : get_to;
    assign ret_known_o = ret_q.newest.in_ring || get_there;
    assign left_top = old_q.top;
    always_comb begin
      // In the cycle of a redirect there is no return and no call.
      from = !redirect_i ? ret_q : trap_i ? old_q : behind_ram[wrong_no_i];
      from.newest = now(from.newest, moved_q);
      if (fresh) {from.newest.in_ring, from.top} = {1'b0, top_q[priv_i]};
      below = now(below_ram[ret_q.newest.no[4:0]], moved_q);
      if (!ret_q.newest.in_ring) below.in_ring = 1'b0;
      behind = from;
      if (ret_i) behind = '{newest: below, top: ~3'(up({5'd0, ~ret_q.top}, 1'b1)), next: ret_q.next};
      if (call_i)
        behind = '{newest: '{in_ring: 1'b1, no: ret_q.next}, top: 3'(up(8'(ret_q.top), 1'b1)),
                   next: call_no_t'(up(8'(ret_q.next), 1'b1))};
      // What commits: a branch or JALR, and direct calls. One in lane 0 is older
      // than a branch in lane 1, which knows about it.
      more = 2'(calls_i[1]) + 2'(calls_i[0] && !commit_i);
      old_d = commit_i ? behind_ram[oldest_i] : old_q;
      if (more != 2'd0) begin
        old_d.top = old_d.top + 3'(more);
        old_d.next = old_d.next + 6'(more);
        old_d.newest = '{in_ring: 1'b1, no: old_d.next - 6'd1};
      end
      if (fresh) {old_d.newest.in_ring, old_d.top} = {1'b0, top_q[priv_i]};
    end
    assign moves = moved_q != old_q.next;
    assign moving = ring_ram[moved_q[4:0]];
    assign put = moves;
    assign {put_there, put_at, put_to} = {1'b1, moving};
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ret_q <= '0;
        old_q <= '0;
        moved_q <= '0;
      end else begin
        ret_q <= behind;
        old_q <= old_d;
        // The calls of another level that still wait in the ring stay there.
        moved_q <= fresh ? old_q.next : moved_q + 6'(moves);
      end
    end
    always_ff @(posedge clk_i) begin
      if (call_i) begin
        ring_ram[ret_q.next[4:0]] <= call_t'{place: ret_q.top + 3'd1, to: after_i};
        below_ram[ret_q.next[4:0]] <= from.newest;
      end
      // A direct call beside a branch comes after it.
      if (give_i) behind_ram[no_i] <= (call_i && !ind_i) ? from : behind;
    end
`ifndef SYNTHESIS
    always @(posedge clk_i or negedge rst_ni) if (rst_ni)
      if ((trap_i || fresh) && (commit_i || (calls_i != 2'b00)))
        $error("slop_jpred: a jump commits together with a trap, or in the cycle behind it");
    // The core has to report every direct call, once.
    logic is_call [BRANCHES];
    call_no_t calls;
    assign calls = call_no_t'(behind_ram[oldest_i]) - old_q.next;
    always @(posedge clk_i) if (give_i) is_call[no_i] <= call_i && ind_i;
    always @(posedge clk_i or negedge rst_ni) if (rst_ni)
      if (commit_i && (calls != 6'(calls_i[0]) + 6'(is_call[oldest_i])))
        $error("slop_jpred: fetch has seen %0d calls up to this branch that did not commit", calls);
`endif
  end

  if (IW != 0) begin : g_tables
    // ----------------------------------------------------------
    // Whose entries count: those of this level since satp was written
    // ----------------------------------------------------------
    // An entry says which level made it, and how often satp had been written then, modulo
    // 16. Before a number comes back, and after a reset, all rows are cleared, one in each
    // cycle. Until that is over the tables know nothing and learn nothing.
    typedef struct packed {
      logic [1:0] level;                // 2, which is no level: cleared
      logic [3:0] writes;
    } owner_t;
    logic [3:0]  writes_q;
    logic [IW:0] row_q;                 // the next one to clear
    logic        clears, wraps;
    assign clears = !row_q[IW];
    assign wraps = satp_q && (writes_q == 4'd15);
    always_ff @(posedge clk_i or negedge rst_ni)
      if (!rst_ni) begin
        writes_q <= '0;
        row_q <= '0;
      end else begin
        writes_q <= writes_q + 4'(satp_q);
        row_q <= wraps ? '0 : row_q + (IW + 1)'(clears);
      end

    // ----------------------------------------------------------
    // Lookup: read in the first cycle of a block, compare in the second
    // ----------------------------------------------------------
    typedef struct packed {
      logic [1:0][IW-1:0] index;        // table 0; tables 1 and 2
      logic [1:0][TW-1:0] tag;
    } where_t;
    typedef struct packed {
      where_t     at;
      logic [2:0] hit;                  // by table
    } look_t;
    where_t at, at_q;
    logic   comp_q;                     // the second cycle
    logic   blind_q;                    // in the first one there may have been old entries
    num_t   no_q;                       // the jump it is for
    always_comb begin
      at.index = {2{pc_i[IW:1] ^ pc_i[2*IW:IW+1]}};
      at.tag = {2{pc_i[15:8]}};
      for (int i = 0; i < int'(PW); i++) begin
        at.index[1][i % IW] ^= path[i];
        at.tag[1][i % TW] ^= path[i];
        at.tag[1][i % (TW - 1) + 1] ^= path[i];
      end
    end

    look_t       look, was;
    logic [38:1] to [3];
    assign look.at = at_q;
    // By number: what the tables said about the jumps on their way to EX.
    (* ram_style = "distributed" *) logic [$bits(look_t)-1:0] look_ram [NUMS];
`ifndef SLOP_RANDOM_TABLES
    initial for (int i = 0; i < int'(NUMS); i++) look_ram[i] = '0;
`endif
    always_ff @(posedge clk_i) begin
      if (start_q) begin
        at_q <= at;
        blind_q <= clears || wraps;
        no_q <= if_q.no;
      end
      if (comp_q) begin
        look_ram[no_q] <= look;
        to_o <= look.hit[1] ? to[1] : look.hit[2] ? to[2] : to[0];
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        comp_q <= 1'b0;
        known_o <= 1'b0;
      end else begin
        comp_q <= start_q;
        known_o <= !jump_i && !redirect_i && !start_q && (comp_q ? (|look.hit) : known_o);
      end
    end

    assign busy_o = start_q || comp_q;

    // ----------------------------------------------------------
    // Learning, in the cycle after a jump without a right guess left EX, or
    // with ANY_ORDER = 1 committed
    // ----------------------------------------------------------
    // The table that knew it gets the new target. If that was table 0, table
    // 1 or 2 gets an entry too, in turns.
    logic        learn_q, guessed_q, turn_q, spread;
    num_t        learn_no_q;
    logic [38:1] learn_to_q;
    logic [2:0]  we;
    assign was = look_ram[learn_no_q];
    assign spread = learn_q && guessed_q && (was.hit == 3'b001);
    assign we[0] = learn_q && (was.hit[2:1] == 2'b00);
    assign we[1] = (learn_q && was.hit[1]) || (spread && !turn_q);
    assign we[2] = (learn_q && (was.hit[2:1] == 2'b10)) || (spread && turn_q);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        learn_q <= 1'b0;
        turn_q <= 1'b0;
      end else begin
        learn_q <= learn;
        turn_q <= turn_q ^ spread;
      end
    end
    always_ff @(posedge clk_i) if (found) begin
      learn_no_q <= found_no;
      learn_to_q <= ex_to_i;
      guessed_q <= found_guessed;
    end

    for (genvar t = 0; t < 3; t++) begin : g_table
      localparam int unsigned K = (t == 0) ? 0 : 1;
      typedef struct packed {
        owner_t        owner;
        logic [TW-1:0] tag;
        logic [38:1]   to;
      } entry_t;
      // A block RAM has no reset, and a reset may even damage it (#233).
      (* ram_style = "block" *) logic [$bits(entry_t)-1:0] entry_ram [2**IW];
`ifndef SLOP_RANDOM_TABLES
      initial for (int i = 0; i < 2**IW; i++) entry_ram[i] = '0;
`endif
      entry_t entry_q;
      assign to[t] = entry_q.to;
      assign look.hit[t] = !blind_q && ({entry_q.owner, entry_q.tag} == {level_q, writes_q, at_q.tag[K]});
      always_ff @(posedge clk_i) begin
        if (clears || we[t])
          entry_ram[clears ? row_q[IW-1:0] : was.at.index[K]] <=
            entry_t'{owner: '{level: clears ? 2'd2 : level_q, writes: writes_q}, tag: was.at.tag[K], to: learn_to_q};
        if (start_q) entry_q <= entry_ram[at.index[K]];
      end
    end
  end else begin : g_no_tables
    assign known_o = 1'b0;
    assign to_o = '0;
    assign busy_o = 1'b0;
  end

`ifndef SYNTHESIS
  always @(posedge clk_i or negedge rst_ni) if (rst_ni) begin
    if (redirect_i && (jump_i || call_i || ret_i || ind_i))
      $error("slop_jpred: IF hands over an instruction during a redirect");
    if (call_i && ret_i) $error("slop_jpred: a call is a return, too");
    if (fresh && !start_q) $error("slop_jpred: another level or satp without a redirect");
    if (fresh && (jump_i || call_i || ret_i || ind_i))
      $error("slop_jpred: IF hands over an instruction in the first cycle of another level or satp");
  end
`endif
endmodule
`default_nettype wire
