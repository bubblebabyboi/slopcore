// slop_bpred with ANY_ORDER = 1, as the out-of-order core uses it: the same
// promises as in fv_bpred.sv, with 16 branches and JALR on their way that may
// turn out wrong in any order.
//   - every lookup uses exactly the directions before its branch, also after
//     wrong guesses inside wrong guesses and after a trap;
//   - a guess uses, and training changes, only what was read for this branch;
//   - a branch that commits trains with its real direction and its address, and of
//     the counters the one learns that belongs to the directions of the two before.
//
// Assumptions, all on inputs. Each is looser than what the core does
// (docs/OOO_DESIGN.md: resolve_t, commit_t, flush_t):
//   - IF hands over at most one branch or JALR per cycle, none while 16 are on
//     their way, and none during a redirect
//   - one of the 16 turns out wrong, or the oldest one commits, at the earliest
//     two cycles after IF has handed it over. (In the core there are the fetch
//     queue, decode, rename, the queue and the ALU in between.)
//   - each turns out wrong at most once, a branch then goes the other way, and
//     it does not commit in the same cycle
//   - no branch commits together with a trap
// Not assumed, though the core promises it: that what is behind a wrong guess
// waits until that has committed, and that only an older one turns out wrong
// meanwhile.
`default_nettype none
module fv_bpred_16 #(
    parameter int unsigned IW = 13,
    parameter int unsigned TABLES = 4,       // 2 for the smaller predictor
    parameter bit          SHORT = 1'b0,     // shorter histories, for less state
    parameter int unsigned BRANCHES = 16,
    localparam int unsigned BW = $clog2(BRANCHES)
) (
    input wire          clk_i,
    input wire          rst_ni,
    input wire [15:1]   pc_i,
    input wire [1:0][6:1] pc2_i,
    input wire          br_i,
    input wire          give_i,            // IF hands over a branch, first in its cycle
    input wire          give2_i,           // or second
    input wire          guess2_i,
    input wire          jalr_i,            // or a JALR
    input wire [6:1]    no_pc_i,
    input wire          wrong_i,           // a guess turns out wrong:
    input wire [BW-1:0] at_i,              // of this one, 0 is the oldest
    input wire          jumps_i,           // (a JALR says anything here)
    input wire          commit_i,
    input wire          trap_i
);
  localparam int unsigned NUMS = 2 ** $clog2(BRANCHES + 4);
  localparam int unsigned TW = (TABLES == 2) ? 8 : 10;
  localparam logic [3:0][7:0] HISTORY = (TABLES == 2) ? {8'd0, 8'd0, 8'd64, 8'd11} :
                                        SHORT ? {8'd24, 8'd18, 8'd7, 8'd3} : {8'd130, 8'd47, 8'd17, 8'd6};
  localparam int unsigned DIRECT = TABLES / 2;
  localparam int unsigned FOLDED = TABLES - DIRECT;
  localparam int unsigned HD = 32'(HISTORY[DIRECT-1]);    // longest history that is not folded,
  localparam int unsigned LONG = 32'(HISTORY[TABLES-1]);  // longest of all,
  localparam int unsigned HT = (HISTORY[DIRECT] < 8'd32) ? 32'(HISTORY[DIRECT]) : 32;  // in the tags
  localparam int unsigned HL = LONG + 1;   // directions followed
  typedef logic [$clog2(NUMS)-1:0] row_t;  // number of a branch, as in the predictor,
  typedef logic [6:0] wide_t;              // and modulo 128
  typedef logic [BW:0] few_t;              // 0 to BRANCHES, and one more
  typedef struct packed {
    logic  valid;                          // read on the path that stays
    wide_t no;
  } who_t;

  logic started = 1'b0;
  always_ff @(posedge clk_i) started <= 1'b1;
  always_comb if (!started) m_reset: assume (!rst_ni);

  // ---- The core around it: a queue of branches and JALR, oldest first ----
  few_t                     count_q;       // on their way
  logic [BW-1:0]            first_q;       // number of the oldest one
  logic [BRANCHES-1:0]      branch_q;      // a branch,
  logic [BRANCHES-1:0]      again_q;       // it turned out wrong,
  logic [BRANCHES-1:0][6:1] pc_q;          // address,
  few_t [BRANCHES-1:0]      before_q;      // branches in the queue before it,
  logic [BRANCHES-1:0]      came_q;        // and the direction of the last branch before it
  logic                     given_q;       // the last one came in the last cycle
  few_t                     open_q;        // how many are branches,
  logic [BRANCHES-1:0]      way_q;         // their directions, oldest first
  logic [HL-1:0]            done_q;        // of those that committed, newest first
  wide_t                    old_no_q;      // and how many that were
  logic                     redirect_q;    // in the last cycle

  few_t  settled;                          // long enough on their way to run
  logic  trap, wrong, redirect, commit, give, give2, jalr, gives, taken, taken_o, found;
  assign settled = count_q - few_t'(given_q);
  assign trap = trap_i;
  assign wrong = wrong_i && !trap && ({1'b0, at_i} < settled) && !again_q[at_i];
  assign redirect = trap || wrong;
  assign commit = commit_i && !trap && (settled != '0) && !(wrong && (at_i == '0));
  assign give = give_i && !redirect && !count_q[BW];
  assign give2 = give2_i && !give && !redirect && !count_q[BW];
  assign jalr = jalr_i && !give && !give2 && !redirect && !count_q[BW];
  assign gives = give || give2 || jalr;
  assign found = wrong && branch_q[at_i];
  assign taken = found ? !way_q[BW'(before_q[at_i])] : jumps_i;

  slop_bpred #(.IW(IW), .TABLES(TABLES), .TW(TW), .HISTORY(HISTORY), .ANY_ORDER(1'b1),
               .BRANCHES(BRANCHES)) dut (
    .clk_i, .rst_ni, .pc_i, .pc2_i, .br_i, .taken_o, .taken2_o(),
    .give_i(give), .give2_i(give2), .give2_taken_i(guess2_i),
    .redirect_i(redirect), .trap_i(trap), .taken_i(taken),
    .done_i(1'b0), .wrong_i(1'b0), .mem_go_i(1'b0), .mem_pc_i('0),
    .jalr_i(jalr), .no_i(first_q + BW'(count_q)), .no_pc_i, .wrong_no_i(first_q + at_i),
    .commit_i(commit), .commit_wrong_i(again_q[0]), .oldest_i(first_q));

  // The directions before branch d of the queue, the newest lowest: d that are
  // on their way, then those that committed.
  logic [BRANCHES:0][HL-1:0] ways;
  assign ways[0] = done_q;
  for (genvar d = 1; d <= BRANCHES; d++) begin : g_ways
    assign ways[d] = {ways[d-1][HL-2:0], way_q[d-1]};
  end

  // First what comes in or goes at the end, then what commits.
  few_t                     count, open;
  logic [BRANCHES-1:0]      branch, again, came, way;
  logic [BRANCHES-1:0][6:1] pc;
  few_t [BRANCHES-1:0]      in_front;
  logic                     retires;
  assign retires = commit && branch_q[0];
  always_comb begin
    {count, open, branch, again, came, way, pc, in_front} =
        {count_q, open_q, branch_q, again_q, came_q, way_q, pc_q, before_q};
    if (trap) begin
      count = '0;
      open = '0;
    end else if (wrong) begin
      count = few_t'(at_i) + few_t'(1);
      open = before_q[at_i] + few_t'(found);
      again[at_i] = 1'b1;
      if (found) way[BW'(before_q[at_i])] = taken;
    end else if (gives) begin
      count = count_q + few_t'(1);
      open = open_q + few_t'(!jalr);
      branch[BW'(count_q)] = !jalr;
      again[BW'(count_q)] = 1'b0;
      pc[BW'(count_q)] = no_pc_i;
      in_front[BW'(count_q)] = open_q;
      came[BW'(count_q)] = ways[open_q][0];
      if (!jalr) way[BW'(open_q)] = give ? taken_o : guess2_i;
    end
  end
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      count_q <= '0;
      open_q <= '0;
      first_q <= '0;
      given_q <= 1'b0;
      done_q <= '0;
      old_no_q <= '0;
      redirect_q <= 1'b0;
    end else begin
      redirect_q <= redirect;
      given_q <= gives;
      count_q <= count - few_t'(commit);
      open_q <= open - few_t'(retires);
      first_q <= first_q + BW'(commit);
      branch_q <= branch >> commit;
      again_q <= again >> commit;
      came_q <= came >> commit;
      way_q <= way >> retires;
      for (int i = 0; i < BRANCHES; i++) begin
        pc_q[i] <= (commit && (i != BRANCHES - 1)) ? pc[i+1] : pc[i];
        before_q[i] <= ((commit && (i != BRANCHES - 1)) ? in_front[i+1] : in_front[i]) - few_t'(retires);
      end
      if (retires) begin
        old_no_q <= old_no_q + 7'd1;
        done_q <= {done_q[HL-2:0], way_q[0]};
      end
    end

  // ---- Which branch the rows were written for ----
  who_t [NUMS-1:0] index_q, seen_q, known_q;  // index_ram, seen_ram, known_ram
  who_t            read_q;                 // the entries just read
  few_t            ahead;                  // the block to look up: this branch of the queue,
  wide_t           block, next_no;         // its number; the number of the next branch
  who_t            index_new, now_seen;
  wide_t           train_no_q, last;       // last: branches from here on go
  assign ahead = open_q + few_t'(1) - few_t'(dut.wait_q);
  assign block = old_no_q + 7'(ahead);
  assign next_no = old_no_q + 7'(open_q);
  assign last = old_no_q + (trap ? 7'd0 : 7'(before_q[at_i]));
  assign index_new = '{valid: 1'b1, no: block + 7'd2};
  assign now_seen = '{valid: is_for(read_q, block + 7'd1), no: block + 7'd1};
  function automatic logic is_for(input who_t w, input wide_t no);
    return w.valid && (w.no == no);
  endfunction
  // A redirect keeps the blocks up to the last branch that stays.
  function automatic who_t keep(input who_t w, input wide_t last);
    keep = w;
    if ($signed(w.no - last) > 0) keep.valid = 1'b0;
  endfunction
  for (genvar k = 0; k < NUMS; k++) begin : g_who
    who_t index, seen, known;
    assign index = (dut.look && (row_t'(k) == row_t'(block + 7'd2))) ? index_new : index_q[k];
    assign seen = (dut.look && (row_t'(k) == row_t'(block + 7'd1))) ? now_seen : seen_q[k];
    assign known = (dut.look && (row_t'(k) == row_t'(block + 7'd1))) ? now_seen : known_q[k];
    always_ff @(posedge clk_i)
      if (!rst_ni) begin
        // The empty tables of the reset.
        index_q[k] <= '{valid: k <= 1, no: 7'(k)};
        seen_q[k] <= '{valid: k == 0, no: 7'(k)};
        known_q[k] <= '{valid: k == 0, no: 7'(k)};
      end else begin
        index_q[k] <= redirect ? keep(index, last + 7'd2) : index;
        seen_q[k] <= redirect ? keep(seen, last + 7'd1) : seen;
        known_q[k] <= redirect ? keep(known, last + 7'd1) : known;
      end
  end
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      read_q <= '{valid: 1'b1, no: 7'd1};
      train_no_q <= '0;
    end else begin
      if (dut.look) read_q <= index_new;
      if (dut.replay_q) read_q <= index_q[row_t'(block + 7'd1)];
      if (retires) train_no_q <= old_no_q;
    end

  // A counter learns one cycle after dut.train: the row that was read for this branch,
  // and of its four the one for the directions of the two branches before it.
  logic [2:0]    taught_q;                 // of those two and of the branch, oldest first
  logic [IW-1:0] row_q;
  always_ff @(posedge clk_i) begin
    taught_q <= done_q[2:0];
    row_q <= dut.index_ram[row_t'(train_no_q)][TABLES*IW +: IW];
  end

  // When two blocks are waiting, the older one began one cycle ago.
  logic [15:1] previous_pc_q;
  always_ff @(posedge clk_i) previous_pc_q <= pc_i;

  // ---- What must hold ----
  function automatic logic [FOLDED-1:0][IW-1:0] fold_i(input logic [HL-1:0] dirs);
    fold_i = '0;
    for (int f = 0; f < int'(FOLDED); f++)
      for (int i = 0; i < int'(HISTORY[int'(DIRECT)+f]); i++) fold_i[f][i%IW] ^= dirs[i];
  endfunction
  function automatic logic [TW-1:0] fold_t(input logic [HL-1:0] dirs);
    fold_t = '0;
    for (int i = 0; i < int'(HT); i++) fold_t[i%TW] ^= dirs[i];
  endfunction
  // What the tables know about the branch that trains.
  logic [TABLES-1:0] knows, useful;
  for (genvar t = 0; t < TABLES; t++) begin : g_knows
    assign knows[t] = dut.was[t].match && (dut.was[t].e.after == dut.train_after_q);
    assign useful[t] = dut.was[t].e.useful;
  end
  logic [HL-1:0] past;                     // directions before the looked-up block
  assign past = ways[ahead];
  always_comb if (started && rst_ni) begin
    a_number:  assert ((dut.next_q == row_t'(next_no)) && (dut.mem_q == row_t'(old_no_q)));
    a_retire:  assert (dut.retire == retires);
    if (retires) a_direction: assert (dut.old_taken == way_q[0]);
    if (retires) a_address:   assert (dut.old_pc == pc_q[0]);
    if (dut.look) begin
      a_history: assert ((dut.h0 == past[HD-1:0]) && (dut.fi == fold_i(past)) && (dut.ft == fold_t(past)));
      if (block != next_no) a_start: assert (dut.start == previous_pc_q);
      a_read:    assert (is_for(read_q, block + 7'd1));
    end
    if (dut.have1) a_guess: assert (is_for(known_q[row_t'(next_no)], next_no));
    a_last: assert (dut.dirs_q[0] == ways[open_q][0]);   // picks one half of the guess
    if (dut.have2) a_guess2: assert (is_for(known_q[row_t'(next_no + 7'd1)], next_no + 7'd1));
    if (dut.train_q) a_knows: assert ((dut.knows_q == knows) && (dut.useful_q == useful));
    if (dut.train)
      a_train: assert ((dut.train_no_q == row_t'(train_no_q)) &&
                       is_for(index_q[dut.train_no_q], train_no_q) &&
                       is_for(seen_q[dut.train_no_q], train_no_q));
    if (dut.learn_q)
      a_learn: assert (({dut.learn_at_q, dut.learn_taken_q} == taught_q) && (dut.learn_row_q == row_q));
  end

  always_comb if (started && rst_ni) begin
    c_nested: cover (found && redirect_q && commit && (count_q >= 5'd3));
    c_trap:   cover (trap && (count_q == 5'd4) && again_q[0]);
    c_train:  cover (dut.train && redirect);
  end

  // ---- How the predictor keeps it, for the induction ----
  // Not promises to the outside: they are proven like the rest.
  // The history before every block and before the last lookup, not yet folded.
  logic [NUMS-1:0][HL-1:0] past_q;
  logic [NUMS-1:0]         written_q;
  logic [HL-1:0]           looked_q;
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      written_q <= '0;
      looked_q <= '0;
    end else begin
      if (dut.look) begin
        past_q[row_t'(block)] <= past;
        written_q[row_t'(block)] <= 1'b1;
        looked_q <= past;
      end
      if (dut.replay_q) looked_q <= past_q[row_t'(block - 7'd1)];
    end

  // Of the numbers `from` and up, the one that has this row.
  function automatic wide_t of_row(input wide_t from, input row_t k);
    return {from[6:$bits(row_t)] + (7 - $bits(row_t))'(k < row_t'(from)), k};
  endfunction
  logic [NUMS-1:0] rows, folded;
  for (genvar k = 0; k < NUMS; k++) begin : g_row
    wide_t no;                             // the oldest one still trains
    assign no = of_row(old_no_q - 7'(dut.train_q), row_t'(k));
    assign rows[k] = (($signed(no - block) > 1) || is_for(index_q[k], no)) &&
                     (($signed(no - block) > 0) || (is_for(seen_q[k], no) && is_for(known_q[k], no)));
    assign folded[k] = !written_q[k] || (dut.g_any_order.hist_ram[k] ==
                                         {past_q[k][HD-2:0], fold_i(past_q[k]), fold_t(past_q[k])});
  end
  for (genvar d = 0; d <= BRANCHES; d++) begin : g_history
    row_t row;
    assign row = row_t'(old_no_q) + row_t'(d);
    always_comb if (started && rst_ni)
      h_history: assert ((few_t'(d) >= ahead) || (written_q[row] && (past_q[row] == ways[d])));
  end
  logic [BRANCHES-1:0] order, apart, marks;
  for (genvar i = 0; i < BRANCHES; i++) begin : g_number
    logic          last, on_way;
    logic [BW-1:0] number;
    logic          branch, taken;            // what oldest_ram says about it
    logic [5:0]    pc;
    assign {branch, taken, pc} = dut.g_any_order.oldest_ram[number];
    assign on_way = few_t'(i) < count_q;
    assign last = few_t'(i + 1) == count_q;
    assign number = first_q + BW'(i);
    // One after the other; looked up, or that is next if IF has just handed it over.
    assign order[i] = !on_way ||
        (((last ? open_q : before_q[(i + 1) % BRANCHES]) == before_q[i] + few_t'(branch_q[i])) &&
         ((i != 0) || (before_q[i] == '0)) &&
         ((before_q[i] < ahead) || (given_q && last && (before_q[i] == ahead))));
    // Between two of them are not more branches than places.
    always_comb begin
      apart[i] = (before_q[i] <= open_q) && ((open_q - before_q[i]) <= (count_q - few_t'(i)));
      for (int j = i + 1; j < BRANCHES; j++)
        if (few_t'(j) < count_q)
          apart[i] &= (before_q[i] <= before_q[j]) && ((before_q[j] - before_q[i]) <= few_t'(j - i));
      if (!on_way) apart[i] = 1'b1;
    end
    assign marks[i] = !on_way ||
        ((dut.g_any_order.wrong_ram[number] == {branch_q[i], row_t'(old_no_q) + row_t'(before_q[i]), came_q[i]}) &&
         (came_q[i] == ways[before_q[i]][0]) &&
         (branch == branch_q[i]) &&
         (pc == pc_q[i]) &&
         (!branch_q[i] || ((taken ^ again_q[i]) == way_q[BW'(before_q[i])])));
  end
  always_comb if (started && rst_ni) begin
    h_count:   assert ((count_q <= few_t'(BRANCHES)) && (settled <= count_q) && (open_q <= count_q));
    h_order:   assert (&order);
    h_apart:   assert (&apart);
    h_block:   assert ((dut.block_q == row_t'(block)) && (dut.replay_q == redirect_q) && (dut.wait_q != 2'd3) &&
                       !(redirect_q && (dut.wait_q[1] || given_q || (ahead == '0))) &&
                       (few_t'(dut.wait_q) <= open_q + few_t'(1)));
    if (!dut.replay_q) h_ahead: assert (dut.ahead_q == row_t'(dut.block_q - dut.mem_q));
    if (dut.replay_q || dut.wait_q[1]) h_moved: assert (dut.moved_q);
    if (dut.wait_q[1]) h_dirs: assert (dut.dirs_q[1] == ways[open_q][1]);
    h_old:     assert (dut.old_q == done_q);
    h_folded:  assert (&folded);
    h_rows:    assert (&rows);
    h_marks:   assert (&marks);
    if (!redirect_q)
      h_looked: assert ((dut.h0_q == looked_q[HD-2:0]) && (dut.fi_q == fold_i(looked_q)) &&
                        (dut.ft_q == fold_t(looked_q)) &&
                        ((dut.wait_q == 2'd0) ? (looked_q == ways[open_q])
                                              : ({looked_q[HL-2:0], dut.dir} == past)) &&
                        is_for(read_q, block + 7'd1));
    if (dut.train_q) h_train: assert ((train_no_q == old_no_q - 7'd1) && (dut.train_no_q == row_t'(train_no_q)));
    if (dut.train_q)
      h_taught: assert ({dut.train_before_q, dut.train_after_q, dut.train_taken_q} == done_q[2:0]);
  end
endmodule
`default_nettype wire
