// Direction predictor (#180): guesses conditional branches from the
// directions of the branches before them. docs/CORE.md, "Direction
// predictor", explains it with an example.
//
// Four tables in block RAM are picked by the last 6, 17, 47 and 130 directions
// (tagged tables with several history lengths: TAGE, Seznec and
// Michaud 2006). A block RAM answers a cycle later, and the tag compare
// takes another one, so the lookup starts early (ahead pipelining, Seznec
// and Fraboulet 2003). Branches are numbered as IF hands them to ID; block
// n is the code from branch n-1 to branch n. In the cycle after branch
// n-1, when the start of block n and all directions before it are known,
//   - the entries for branch n+2 are read, and
//   - those for branch n+1, read by block n-1, are compared with a tag.
// So the guess for a branch waits in known_ram, for both directions of the
// branch before it, long before IF gets there.
//
// Large programs have more branches than the tables know. For those there are 2**IW
// rows of two-bit counters in block RAM, looked up together with the tables: the
// address where block n starts picks the row for branch n+2, and the directions of
// the two branches before it pick one of four counters. If that one knows nothing
// either, or the lookup is not done, one of 64 counters guesses, picked by the
// address of the branch.
//
// Guesses are hints: EX checks each one. A redirect (a wrong guess, a
// trap, xRET, FENCE.I, ...) takes the branch numbers and the history back
// to the instructions that stay, and one cycle later (replay_q) reads
// again the entries that the wrong path has pushed out.
//
// With ANY_ORDER = 1 it fits the out-of-order core (docs/OOO_DESIGN.md).
// There a wrong guess may come to light while older branches are still open,
// which may turn out wrong later. So what is needed to go back is kept by
// number: g_any_order.
`default_nettype none
module slop_bpred #(
    parameter int unsigned IW = 13,     // 2**IW entries in each table
    parameter int unsigned TABLES = 4,
    parameter int unsigned TW = 10,     // tag bits
    // How many directions pick the entry of each table, table 0 in the lowest bits: each
    // table more than the one before, and the second half of them at least BRANCHES
    parameter logic [3:0][7:0] HISTORY = {8'd130, 8'd47, 8'd17, 8'd6},
    parameter bit          ANY_ORDER = 1'b0,
    // Branches on their way at a time, with ANY_ORDER = 1 branches and JALR
    parameter int unsigned BRANCHES = ANY_ORDER ? 16 : 4,
    // Numbers to go back to. The ones above BRANCHES never commit: slop_ooo_fetch
    // uses them for places where there is no branch
    parameter int unsigned PLACES = BRANCHES,
    localparam int unsigned BW = $clog2(PLACES)
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    // IF: the first instruction of this cycle, and the second one if that
    // is 2 or 4 bytes behind it. The guesses count if it is a branch.
    input  wire [15:1] pc_i,
    input  wire [1:0][6:1] pc2_i,
    input  wire        br_i,            // the first one is a branch
    output wire        taken_o,
    output wire [1:0]  taken2_o,
    output wire        busy_o,          // tables for the next branch ready next cycle
    input  wire        give_i,          // a branch goes to ID: the first one,
    input  wire        give2_i,         // the second one,
    input  wire        give2_taken_i,   // with this guess
    // Fetch starts again somewhere else, because of EX or of a trap.
    input  wire        redirect_i,
    input  wire        trap_i,
    input  wire        taken_i,         // the branch in EX, or number wrong_no_i
    /* verilator lint_off UNUSEDSIGNAL */ // each core uses one half
    // The in-order core. EX: a branch leaves it.
    input  wire        done_i,
    input  wire        wrong_i,         // the guess was wrong
    // MEM: its instruction moves on, so nothing before it can trap.
    input  wire        mem_go_i,
    input  wire [6:1]  mem_pc_i,
    // ANY_ORDER = 1: branches and JALR have numbers. At most one per cycle
    // goes to ID,
    input  wire          jalr_i,        // and this one is a JALR,
    input  wire [BW-1:0] no_i,          // with this number
    input  wire [6:1]    no_pc_i,       // and address.
    input  wire [BW-1:0] wrong_no_i,    // redirect_i without trap_i: behind this one
    input  wire          commit_i,      // The oldest one commits, at least two
    input  wire          commit_wrong_i,  // cycles after its redirect if it was wrong
    input  wire [BW-1:0] oldest_i       // its number
    /* verilator lint_on UNUSEDSIGNAL */
);
  // The first half of the tables takes its history as it is, the other half folded.
  localparam int unsigned DIRECT = TABLES / 2;
  localparam int unsigned FOLDED = TABLES - DIRECT;
  localparam int unsigned HD = 32'(HISTORY[DIRECT-1]);  // longest history taken as it is
  localparam int unsigned HL = 32'(HISTORY[TABLES-1]);  // longest of all
  // As far as the tags of the folded ones cover it
  localparam int unsigned HT = (HISTORY[DIRECT] < 8'd32) ? 32'(HISTORY[DIRECT]) : 32;

  // Numbers of branches. The lookups run two branches ahead, and one that has
  // retired is still needed to train.
  localparam int unsigned NUMS = 2 ** $clog2(BRANCHES + 4);
  typedef logic [$clog2(NUMS)-1:0] num_t;
  typedef struct packed {
    logic       after;                  // direction of the branch before
    logic [2:0] ctr;                    // signed: taken if >= 0
    logic       useful;                 // its last guess was right
  } entry_t;
  typedef struct packed {
    logic [TW-1:0] tag;                 // what the tag should be
    logic          match;               // and whether it was
    entry_t        e;
  } seen_t;
  // Two-bit counters, by the directions of the two branches before, the older one
  // first: 0 is not taken, 3 is taken, and 1 and 2 do not know yet.
  typedef logic [3:0][1:0] counts_t;
  typedef struct packed {               // history
    logic [HD-2:0] h0;                  // the newest directions
    logic [FOLDED-1:0][IW-1:0] fi;      // the history of each folded table
    logic [TW-1:0] ft;                  // the last HT, folded for their tags
  } hist_t;

  // ------------------------------------------------------------
  // Branch numbers and directions
  // ------------------------------------------------------------
  // One more, without a carry chain
  function automatic num_t more(num_t no, logic one);
    for (int i = 0; i < $bits(num_t); i++) more[i] = no[i] ^ (one && (&(no | ~num_t'((1 << i) - 1))));
  endfunction
  // At most BRANCHES are on their way. In the in-order core that is four (two in
  // ID, EX, MEM). In the cycle in which an interrupt is taken it can be five:
  // the branch whose place it took in ID still counts. The trap throws all of
  // them away, so nothing uses a lookup for the fifth.
  num_t       next_q, mem_q;            // next branch to leave IF, MEM
  num_t       block_q;                  // next block to look up
  logic [1:0] wait_q;                   // blocks that wait for that
  logic [2:0] dirs_q;                   // last directions given, newest lowest
  logic       moved_q, replay_q;        // last cycle: branch or redirect / redirect
  logic       look;
  logic [1:0] waits;                    // wait_q without this one
  assign look = (wait_q != 2'd0) && !replay_q;
  assign waits = wait_q - 2'(look);

  // What comes back from EX and MEM.
  // A redirect: the branches before `keep` stay, and if one was just found
  // wrong, that is `keep`, and it stays, too. The first one that goes is `behind`,
  // and the last one that stays went `keep_dir`.
  num_t            keep, behind;
  logic            found, keep_dir;
  logic            late;                // redirects so close that block `keep` was not looked up yet
  assign late = ANY_ORDER && !found && (more(block_q, look) == keep);
  // The oldest one retires: nothing can throw it away any more.
  logic            retire, old_taken, old_wrong;
  logic [6:1]      old_pc;
  logic [HL:0]     old_q;               // the directions of all that did, newest lowest
  hist_t           back;                // history before branch block_q - 1, for replay_q
  logic [HD-1:0]   h0;                  // history before branch block_q: the newest,
  logic [FOLDED-1:0][IW-1:0] fi;        // and folded
  logic [TW-1:0]   ft;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      next_q <= '0;
      mem_q <= '0;
      // Snapshots begin with a lookup of block 0.
      block_q <= num_t'(!ANY_ORDER);
      wait_q <= 2'(ANY_ORDER);
      moved_q <= ANY_ORDER;
      dirs_q <= 3'd0;
      replay_q <= 1'b0;
      old_q <= '0;
    end else begin
      moved_q <= redirect_i || give_i || give2_i;
      replay_q <= redirect_i;
      if (redirect_i) begin
        // After a wrong guess the block behind that branch starts now.
        next_q <= behind;
        block_q <= late ? keep : more(keep, 1'b1);
        wait_q <= {1'b0, found || late};
        dirs_q[0] <= keep_dir;
      end else begin
        next_q <= (give_i && give2_i) ? next_q + num_t'(2) : more(next_q, give_i || give2_i);
        block_q <= more(block_q, look);
        wait_q <= (give_i && give2_i) ? waits + 2'd2 : (give_i || give2_i) ? waits + 2'd1 : waits;
        if (give_i && give2_i) dirs_q <= {dirs_q[0], 1'b0, give2_taken_i};
        else if (give_i)       dirs_q <= {dirs_q[1:0], taken_o};
        else if (give2_i)      dirs_q <= {dirs_q[1:0], give2_taken_i};
      end
      if (retire) begin
        mem_q <= mem_q + num_t'(1);
        old_q <= {old_q[HL-1:0], old_taken};
      end
    end
  end

  if (!ANY_ORDER) begin : g_in_order
    // EX finds out about one after the other, and then only the one in MEM is
    // left before it. So the history to come back to is that of the retired ones.
    num_t          ex_q;                // next branch to leave EX
    logic          ex_dir_q;            // direction of the last one that did
    logic          mem_v_q, mem_taken_q, mem_wrong_q;
    logic [FOLDED-1:0][IW-1:0] old_fi_q;  // folded like fi
    logic [TW-1:0] old_ft_q;            // and ft
    assign found = done_i && !trap_i;
    assign keep = trap_i ? mem_q : ex_q;
    assign behind = trap_i ? mem_q : more(ex_q, done_i);
    assign keep_dir = trap_i ? old_q[0] : done_i ? taken_i : ex_dir_q;
    assign retire = mem_v_q && mem_go_i && !trap_i;
    assign old_taken = mem_taken_q;
    assign old_wrong = mem_wrong_q;
    assign old_pc = mem_pc_i;
    assign back = '{h0: old_q[HD-2:0], fi: old_fi_q, ft: old_ft_q};
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ex_q <= '0;
        ex_dir_q <= 1'b0;
        mem_v_q <= 1'b0;
        mem_taken_q <= 1'b0;
        mem_wrong_q <= 1'b0;
        old_ft_q <= '0;
      end else begin
        ex_q <= keep + num_t'(found);
        ex_dir_q <= keep_dir;
        if (trap_i) begin
          mem_v_q <= 1'b0;
        end else if (mem_go_i) begin
          mem_v_q <= done_i;
          mem_taken_q <= taken_i;
          mem_wrong_q <= wrong_i;
        end
        if (retire) old_ft_q <= step_t(old_ft_q, old_taken, old_q[HT-1]);
      end
    end
    for (genvar f = 0; f < FOLDED; f++) begin : g_old_fold
      localparam int unsigned H = 32'(HISTORY[DIRECT+f]);
      always_ff @(posedge clk_i or negedge rst_ni)
        if (!rst_ni) old_fi_q[f] <= '0;
        else if (retire) old_fi_q[f] <= step_i(old_fi_q[f], old_taken, old_q[H-1], H);
    end
  end else begin : g_any_order
    // By number of a branch or JALR: to go back behind it, and to learn it.
    typedef struct packed {
      logic       branch;               // it is a branch
      num_t       no;                   // its number in here. JALR: that of the next branch
      logic       dir;                  // direction of the branch before it
    } wrong_t;
    typedef struct packed {
      logic       branch;
      logic       taken;                // the guess
      logic [6:1] pc;
    } oldest_t;
    (* ram_style = "distributed" *) logic [$bits(wrong_t)-1:0] wrong_ram [PLACES];
    (* ram_style = "distributed" *) logic [$bits(oldest_t)-1:0] oldest_ram [PLACES];
    wrong_t  wrong;
    oldest_t oldest;
    assign wrong = wrong_ram[wrong_no_i];
    assign oldest = oldest_ram[oldest_i];
    assign found = !trap_i && wrong.branch;
    assign keep = trap_i ? mem_q : wrong.no;
    assign behind = trap_i ? mem_q : more(wrong.no, wrong.branch);
    assign keep_dir = trap_i ? old_q[0] : wrong.branch ? taken_i : wrong.dir;
    assign retire = commit_i && oldest.branch;
    assign old_taken = oldest.taken ^ commit_wrong_i;
    assign old_wrong = commit_wrong_i;
    assign old_pc = oldest.pc;
    always_ff @(posedge clk_i)
      if (give_i || give2_i || jalr_i) begin
        wrong_ram[no_i] <= wrong_t'{branch: !jalr_i, no: next_q, dir: dirs_q[0]};
        oldest_ram[no_i] <= oldest_t'{branch: !jalr_i, taken: give_i ? taken_o : give2_taken_i, pc: no_pc_i};
      end
    // By branch: the history before it.
    (* ram_style = "distributed" *) logic [$bits(hist_t)-1:0] hist_ram [NUMS];
    assign back = hist_ram[block_q - num_t'(1)];
    always_ff @(posedge clk_i)
      if (look) hist_ram[block_q] <= hist_t'{h0: h0[HD-2:0], fi: fi, ft: ft};
`ifndef SYNTHESIS
    always @(posedge clk_i or negedge rst_ni) if (rst_ni) begin
      if (give_i && give2_i) $error("slop_bpred: two branches in one cycle");
      if (redirect_i && (give_i || give2_i || jalr_i))
        $error("slop_bpred: IF hands over an instruction during a redirect");
      if (trap_i && commit_i) $error("slop_bpred: a branch commits together with a trap");
    end
`endif
  end

  // ------------------------------------------------------------
  // The guess
  // ------------------------------------------------------------
  // By branch: {known, taken} if the branch before it was taken, and if not.
  (* ram_style = "distributed" *) logic [3:0] known_ram [NUMS];
  // By address: two-bit counters.
  (* ram_style = "distributed" *) logic [1:0] fast_ram [64];
  logic [3:0] known1, known_d;
  logic [1:0] guess1, guess2;           // {known, taken}: next branch, the one after
  logic [1:0] fast_old;
  assign known1 = known_ram[next_q];
  assign guess1 = dirs_q[0] ? known1[3:2] : known1[1:0];
  assign guess2 = 2'(known_ram[next_q + num_t'(1)]);   // IF got there: the first was not taken
  // Looked up already? (Only the block before the branch matters.)
  logic have1, have2;
  assign have1 = !wait_q[1] && guess1[1];
  assign have2 = (wait_q == 2'd0) && guess2[1];
  assign busy_o = ANY_ORDER && wait_q[1];
  logic       fast1;
  logic [1:0] fast2;
  assign fast1 = fast_ram[pc_i[6:1]][1];
  assign taken_o = have1 ? guess1[0] : fast1;
  for (genvar c = 0; c < 2; c++) begin : g_second
    assign fast2[c] = fast_ram[pc2_i[c]][1];
    assign taken2_o[c] = (br_i ? have2 : have1) ? (br_i ? guess2[0] : guess1[0]) : fast2[c];
  end
  assign fast_old = fast_ram[old_pc];
  always_ff @(posedge clk_i) begin
    if (retire && old_taken && (fast_old != 2'b11)) fast_ram[old_pc] <= fast_old + 2'd1;
    if (retire && !old_taken && (fast_old != 2'b00)) fast_ram[old_pc] <= fast_old - 2'd1;
  end

  // ------------------------------------------------------------
  // Lookup, when block block_q starts
  // ------------------------------------------------------------
  // Its address: where IF went on after the last branch.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:1] start_q, start;          // a small table leaves out some bits
  /* verilator lint_on UNUSEDSIGNAL */
  // A branch may leave fetch during replay. The two blocks then waiting
  // have different starts: pc_i belongs to the newer one. Look up the
  // older one with its saved address, and save pc_i for the next lookup.
  assign start = (moved_q && !busy_o) ? pc_i : start_q;
  // History up to the block before it, and with the branch in between. The short
  // ones as they are; of the long ones folds (exclusive-or of groups), where a new
  // direction comes in at bit 0 and the oldest one goes out.
  logic            dir;
  logic [HD-2:0]   h0_q;
  logic [FOLDED-1:0][IW-1:0] fi_q;
  logic [TW-1:0]   ft_q;
  assign dir = dirs_q[wait_q - 2'd1];
  assign h0 = {h0_q, dir};
  // The oldest ones have retired; how long ago depends on how many
  // branches are on their way.
  num_t            ahead_q;             // block_q - mem_q, whenever a block is looked up:
                                        // 0 to BRANCHES; in order 5 as a trap is taken
  logic [NUMS-1:0] out_t;
  // A redirect changes both numbers late. But the cycle after it looks up nothing.
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) ahead_q <= num_t'(!ANY_ORDER);
    else ahead_q <= (replay_q ? block_q - mem_q : more(ahead_q, look)) - num_t'(retire);
  for (genvar k = 0; k < NUMS; k++) begin : g_out
    assign out_t[k] = (k <= BRANCHES) && old_q[HT - (k % (BRANCHES + 1))];
  end
  function automatic logic [IW-1:0] step_i(logic [IW-1:0] f, logic in, logic out,
                                           int unsigned length);
    step_i = {f[IW-2:0], f[IW-1] ^ in} ^ (IW'(out) << (length % IW));
  endfunction
  function automatic logic [TW-1:0] step_t(logic [TW-1:0] f, logic in, logic out);
    step_t = {f[TW-2:0], f[TW-1] ^ in} ^ (TW'(out) << (HT % TW));
  endfunction
  for (genvar f = 0; f < FOLDED; f++) begin : g_fold
    localparam int unsigned H = 32'(HISTORY[DIRECT+f]);
    logic [NUMS-1:0] out_i;
    for (genvar k = 0; k < NUMS; k++) begin : g_out_i
      assign out_i[k] = (k <= BRANCHES) && old_q[H - (k % (BRANCHES + 1))];
    end
    assign fi[f] = step_i(fi_q[f], dir, out_i[ahead_q], H);
  end
  assign ft = step_t(ft_q, dir, out_t[ahead_q]);
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      start_q <= 15'd0;
      h0_q <= '0;
      fi_q <= '0;
      ft_q <= '0;
    end else begin
      if (moved_q) start_q <= pc_i;
      if (replay_q) begin
        h0_q <= back.h0;
        fi_q <= back.fi;
        ft_q <= back.ft;
      end else if (look) begin
        h0_q <= h0[HD-2:0];
        fi_q <= fi;
        ft_q <= ft;
      end
    end
  end

  logic [TABLES:0][IW-1:0]   index;     // the last one: the row of counters
  logic [TABLES-1:0][TW-1:0] tag;
  assign index[TABLES] = start[IW:1];
  for (genvar t = 0; t < TABLES; t++) begin : g_pick
    logic [IW-1:0] pick;
    logic [TW-1:0] mark;
    if (t < DIRECT) begin : g_direct
      always_comb begin
        pick = '0;
        mark = '0;
        for (int i = 0; i < int'(HISTORY[t]); i++) begin
          pick[i % IW] ^= h0[i];
          mark[i % TW] ^= h0[i];
        end
      end
    end else begin : g_folded
      assign pick = fi[t-DIRECT];
      assign mark = ft;
    end
    assign index[t] = pick ^ start[IW:1];
    assign tag[t] = mark ^ start[TW:1] ^ TW'({start[15:12], 4'd0});
  end

  // By branch: the entries read for it, and what they said.
  (* ram_style = "distributed" *) logic [(TABLES+1)*IW-1:0] index_ram [NUMS];
  (* ram_style = "distributed" *) logic [TABLES*$bits(seen_t)-1:0] seen_ram [NUMS];
  num_t               index_no;
  logic [TABLES:0][IW-1:0] index_rd, raddr;
  seen_t [TABLES-1:0] seen;
  // {known, taken} for either direction of the branch before: 0 from the counters, 1 from
  // the first half of the tables, 2 from the second half, which wins. In halves, because
  // the tag compares come late.
  logic [1:0][2:0][1:0] says;
  counts_t            counts_q;         // the row just read
  assign index_rd = index_ram[index_no];
  assign raddr = replay_q ? index_rd : index;
  always_comb begin
    says = '0;
    for (int a = 0; a < 2; a++) begin
      // A counter in the middle does not know yet.
      says[a][0] = {counts_q[{dir, 1'(a)}] inside {2'd0, 2'd3}, counts_q[{dir, 1'(a)}][1]};
      for (int t = 0; t < int'(TABLES); t++)
        if (seen[t].match && (seen[t].e.after == 1'(a)) && !(seen[t].e.ctr inside {3'b000, 3'b111}))
          says[a][(t < int'(DIRECT)) ? 1 : 2] = {1'b1, !seen[t].e.ctr[2]};
      known_d[2 * a +: 2] = says[a][2][1] ? says[a][2] : says[a][1][1] ? says[a][1] : says[a][0];
    end
  end
  always_ff @(posedge clk_i) begin
    if (look) begin
      index_ram[block_q + num_t'(2)] <= raddr;
      seen_ram[block_q + num_t'(1)] <= seen;
      known_ram[block_q + num_t'(1)] <= known_d;
    end
  end

  // ------------------------------------------------------------
  // Training, in the cycle after the branch retired
  // ------------------------------------------------------------
  // The entry with the longest history that knows the branch learns. After a
  // wrong guess, a table with a longer one gets a new entry, in place of one
  // that was not useful the last time. If there is none, all of them lose
  // their protection. A counter learns if no entry knows the branch. A replay
  // needs index_ram first; if the next branch retires in that cycle, this one is not
  // learned (it hardly matters).
  logic        train_q, train_taken_q, train_wrong_q, train_after_q, train;
  logic        train_before_q;          // direction of the branch two before
  num_t        train_no_q;
  // By table. These two are read as the branch retires, for less logic in one cycle:
  logic [TABLES-1:0]  knows_q, useful_q;  // the entry was for this branch; it was useful
  // the entry that learns; tables with more history than that; the first of them that
  // has a place for a new entry
  logic [TABLES-1:0]  hit, longer, first, we, we_tag;
  /* verilator lint_off UNUSEDSIGNAL */ // each uses a part
  seen_t [TABLES-1:0] was, old_seen;
  /* verilator lint_on UNUSEDSIGNAL */
  assign train = train_q && !replay_q;
  assign index_no = replay_q ? block_q + num_t'(1) : train_no_q;
  assign was = seen_ram[train_no_q];
  assign old_seen = seen_ram[mem_q];
  for (genvar t = 0; t < TABLES; t++) begin : g_learns
    assign longer[t] = ((knows_q >> t) == '0);
    assign hit[t] = ((knows_q >> t) == TABLES'(1));
    assign first[t] = longer[t] && !useful_q[t] && ((longer & ~useful_q & TABLES'((1 << t) - 1)) == '0);
  end
  assign we = {TABLES{train}} & (hit | ({TABLES{train_wrong_q}} & (first | (longer & {TABLES{first == '0}}))));
  assign we_tag = {TABLES{train && train_wrong_q}} & first;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      train_q <= 1'b0;
      train_no_q <= '0;
      train_taken_q <= 1'b0;
      train_wrong_q <= 1'b0;
      train_after_q <= 1'b0;
      train_before_q <= 1'b0;
      knows_q <= '0;
      useful_q <= '0;
    end else begin
      train_q <= retire || (train_q && replay_q);
      if (retire) begin
        train_no_q <= mem_q;
        train_taken_q <= old_taken;
        train_wrong_q <= old_wrong;
        train_after_q <= old_q[0];
        train_before_q <= old_q[1];
        for (int t = 0; t < int'(TABLES); t++) begin
          knows_q[t] <= old_seen[t].match && (old_seen[t].e.after == old_q[0]);
          useful_q[t] <= old_seen[t].e.useful;
        end
      end
    end
  end

  for (genvar t = 0; t < TABLES; t++) begin : g_table
    // A block RAM has no reset, and a reset may even damage it (#233). That
    // does no harm: whatever an entry holds, it is only a hint.
    (* ram_style = "block" *) logic [TW-1:0] tag_ram [2**IW];
    (* ram_style = "block" *) logic [$bits(entry_t)-1:0] entry_ram [2**IW];
`ifndef SLOP_RANDOM_TABLES
    initial begin
      for (int i = 0; i < 2**IW; i++) begin
        tag_ram[i] = '0;
        entry_ram[i] = '0;
      end
    end
`endif
    logic [TW-1:0] tag_q;
    entry_t        entry_q, entry_d;
    assign seen[t] = '{tag: tag[t], match: tag_q == tag[t], e: entry_q};
    always_comb begin
      entry_d = was[t].e;
      if (hit[t]) begin
        if (train_taken_q && (was[t].e.ctr != 3'b011)) entry_d.ctr = was[t].e.ctr + 3'd1;
        if (!train_taken_q && (was[t].e.ctr != 3'b100)) entry_d.ctr = was[t].e.ctr - 3'd1;
        entry_d.useful = (was[t].e.ctr[2] != train_taken_q);
      end else if (useful_q[t]) begin
        entry_d.useful = 1'b0;
      end else begin
        entry_d = '{after: train_after_q, ctr: {3{!train_taken_q}}, useful: 1'b0};
      end
    end
    always_ff @(posedge clk_i) begin
      if (we_tag[t]) tag_ram[index_rd[t]] <= was[t].tag;
      if (we[t]) entry_ram[index_rd[t]] <= entry_d;
      if (look || replay_q) begin
        tag_q <= tag_ram[raddr[t]];
        entry_q <= entry_ram[raddr[t]];
      end
    end
  end

  // The counters. Many branches may have changed a row since it was read for the
  // guess. So it is read again to learn, and written one cycle later. Each read has a copy
  // of its own: a block RAM has one port to write and one to read. (And its output register
  // has no start value: with one, Vivado takes LUTs.)
  (* ram_style = "block" *) logic [$bits(counts_t)-1:0] counts_ram [2**IW];
  (* ram_style = "block" *) logic [$bits(counts_t)-1:0] learn_ram [2**IW];
`ifndef SLOP_RANDOM_TABLES
  initial begin
    for (int i = 0; i < 2**IW; i++) begin
      counts_ram[i] = {4{2'd1}};
      learn_ram[i] = {4{2'd1}};
    end
  end
`endif
  logic          learn_q, learn_taken_q;
  logic [1:0]    learn_at_q;
  logic [IW-1:0] learn_row_q;
  counts_t       learn_counts_q, learn_counts;
  always_comb begin
    learn_counts = learn_counts_q;
    if (learn_taken_q && (learn_counts_q[learn_at_q] != 2'd3))
      learn_counts[learn_at_q] = learn_counts_q[learn_at_q] + 2'd1;
    if (!learn_taken_q && (learn_counts_q[learn_at_q] != 2'd0))
      learn_counts[learn_at_q] = learn_counts_q[learn_at_q] - 2'd1;
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) learn_q <= 1'b0;
    else learn_q <= train && (knows_q == '0);
  always_ff @(posedge clk_i) begin
    learn_taken_q <= train_taken_q;
    learn_at_q <= {train_before_q, train_after_q};
    learn_row_q <= index_rd[TABLES];
    if (learn_q) begin
      counts_ram[learn_row_q] <= learn_counts;
      learn_ram[learn_row_q] <= learn_counts;
    end
    learn_counts_q <= learn_ram[index_rd[TABLES]];
    if (look || replay_q) counts_q <= counts_ram[raddr[TABLES]];
  end
`ifndef SLOP_RANDOM_TABLES   // core-xinit
  initial begin
    for (int i = 0; i < int'(NUMS); i++) begin
      known_ram[i] = '0;
      seen_ram[i] = '0;
      index_ram[i] = '0;
    end
    for (int i = 0; i < 64; i++) fast_ram[i] = 2'b01;
  end
`endif

`ifndef SYNTHESIS
  // A wrong history shows in no result, only in more wrong guesses. So
  // every simulation checks it against the directions themselves.
  logic         chk_live_q;
  localparam int unsigned CHK = HL + 2 * NUMS;  // a redirect takes some away again
  logic [CHK-1:0] chk_q, chk_hist;      // directions given, newest lowest
  num_t         chk_open, chk_done;
  logic [FOLDED-1:0][IW-1:0] chk_fi;
  logic [TW-1:0] chk_ft;
  localparam num_t chk_most = num_t'(BRANCHES);
  assign chk_open = next_q - block_q;
  assign chk_done = block_q + num_t'(look) - keep - num_t'(1);
  assign chk_hist = chk_q >> chk_open;
  always_comb begin
    chk_fi = '0;
    chk_ft = '0;
    for (int f = 0; f < int'(FOLDED); f++)
      for (int i = 0; i < int'(HISTORY[int'(DIRECT)+f]); i++) chk_fi[f][i % IW] ^= chk_hist[i];
    for (int i = 0; i < int'(HT); i++) chk_ft[i % TW] ^= chk_hist[i];
  end
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      chk_live_q <= 1'b1;
      chk_q <= '0;
    end else if (chk_live_q) begin
      if (redirect_i) begin
        chk_q <= chk_q >> num_t'(next_q - keep - num_t'(found));
        if (found) chk_q[0] <= taken_i;
      end else if (give_i && give2_i) begin
        chk_q <= {chk_q[CHK-3:0], taken_o, give2_taken_i};
      end else if (give_i || give2_i) begin
        chk_q <= {chk_q[CHK-2:0], give_i ? taken_o : give2_taken_i};
      end
      if (look && (ahead_q != num_t'(block_q - mem_q)))
        $error("slop_bpred: wrong number of branches on their way");
      if (look && (ahead_q != chk_most + num_t'(1)) && ({h0, fi, ft} != {chk_hist[HD-1:0], chk_fi, chk_ft}))
        $error("slop_bpred: wrong history");
      if (retire && (old_taken != chk_q[$clog2(CHK)'(num_t'(next_q - mem_q - num_t'(1)))]))
        $error("slop_bpred: a branch retired with another direction");
      if (((ANY_ORDER || mem_go_i) && (num_t'(next_q - mem_q) > chk_most + num_t'(trap_i && !ANY_ORDER))) ||
          (3'(wait_q) + 3'(give_i) + 3'(give2_i) - 3'(look) > 3'd3))
        $error("slop_bpred: too many branches on their way");
      if (redirect_i && !late && (chk_done > chk_most + num_t'(trap_i && !ANY_ORDER)))
        $error("slop_bpred: a block was not looked up");
      if (trap_i && !redirect_i)
        $error("slop_bpred: a trap without a redirect");
      if (give_i && give2_i && taken_o)
        $error("slop_bpred: a branch behind a taken one");
    end
  end
`endif
endmodule
`default_nettype wire
