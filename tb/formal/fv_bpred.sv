// slop_bpred, the direction predictor: every guess and all training use the
// right branch and the right history. A mistake there shows in no result,
// only in more wrong guesses, so tests hardly find one.
//
// What is followed: how many branches are on their way, all directions
// given so far, and for every row of the small tables by branch which
// branch it was written for. For that branches are counted modulo 64.
//   - a branch has the same number in IF, EX and MEM;
//   - every lookup uses exactly the directions before it, also after a
//     wrong guess and after a trap;
//   - a guess uses, and training changes, only what was read for this
//     branch: nothing of a branch eight numbers away, nothing of a path
//     that was wrong;
//   - of the counters, the one learns that belongs to the directions of the two
//     branches before.
//
// Assumptions, all on inputs. They are what slop_core does with a branch:
//   - at most two wait in ID, one is in EX and one in MEM; they go in order
//     (an interrupt that takes a branch's place in ID is left out here;
//     bpred_tb has it)
//   - a wrong guess restarts fetch in the cycle it is found, and any other
//     instruction in EX may restart it too; EX is empty in the next cycle
//   - nothing comes in during a restart or a trap, and nothing behind a
//     branch that was guessed taken in the same cycle
`default_nettype none
module fv_bpred #(
    parameter int unsigned IW = 13,
    parameter int unsigned TABLES = 4,       // 2 for the smaller predictor
    parameter bit          SHORT = 1'b0     // shorter histories, for less state
) (
    input wire        clk_i,
    input wire        rst_ni,
    input wire [15:1] pc_i,
    input wire [1:0][6:1] pc2_i,
    input wire        br_i,
    input wire        give_i,
    input wire        give2_i,
    input wire        guess2_i,            // the guess given for the second one
    input wire        issue_i,             // a branch goes from ID to EX
    input wire        done_i,
    input wire        taken_i,
    input wire        wrong_i,
    input wire        restart_i,           // an instruction in EX restarts fetch
    input wire        trap_i,
    input wire        mem_go_i,
    input wire [6:1]  mem_pc_i
);
  localparam int unsigned TW = (TABLES == 2) ? 8 : 10;
  localparam logic [3:0][7:0] HISTORY = (TABLES == 2) ? {8'd0, 8'd0, 8'd64, 8'd11} :
                                        SHORT ? {8'd24, 8'd18, 8'd7, 8'd3} : {8'd130, 8'd47, 8'd17, 8'd6};
  localparam int unsigned DIRECT = TABLES / 2;
  localparam int unsigned FOLDED = TABLES - DIRECT;
  localparam int unsigned HD = 32'(HISTORY[DIRECT-1]);    // longest history that is not folded,
  localparam int unsigned LONG = 32'(HISTORY[TABLES-1]);  // longest of all,
  localparam int unsigned HT = (HISTORY[DIRECT] < 8'd32) ? 32'(HISTORY[DIRECT]) : 32;  // in the tags
  localparam int unsigned HL = LONG + 16;  // directions followed
  typedef logic [5:0] wide_t;              // number of a branch, modulo 64
  typedef struct packed {
    logic  valid;                          // read on the path that stays
    wide_t no;
  } who_t;

  logic started = 1'b0;
  always_ff @(posedge clk_i) started <= 1'b1;
  always_comb if (!started) m_reset: assume (!rst_ni);

  // ---- The pipeline around it ----
  // Branches on their way: up to two in ID, one in EX, one in MEM.
  logic [1:0]    id_q, id, front;          // in ID: now, after some went to EX;
  logic          ex_q, mem_q;              // front: in ID and EX
  logic          redirect_q;               // in the last cycle
  logic [HL-1:0] dirs_q;                   // directions given, newest lowest
  wide_t         next_q;                   // number of the next branch
  logic          done, issue, trap, restart, redirect, mem_go, give, give2, taken, taken_o;
  assign front = id_q + 2'(ex_q);
  assign trap = trap_i;
  assign taken = taken_i;
  assign done = done_i && ex_q && !trap;
  assign issue = issue_i && (id_q != 2'd0) && (!ex_q || done);
  assign id = id_q - 2'(issue);
  // Right after a redirect EX is empty: what IF gives then is in ID first.
  assign restart = restart_i && (!ex_q || done) && !redirect_q && !trap;
  // A guess that was wrong always restarts fetch.
  assign redirect = trap || restart || (done && (taken != dirs_q[id_q]));
  // What leaves EX goes to MEM, also the instruction that restarts fetch.
  assign mem_go = mem_go_i || done || restart;
  // Nothing follows a branch that was guessed taken in the same cycle.
  assign give = give_i && (id != 2'd2) && !redirect;
  assign give2 = give2_i && ((id + 2'(give)) < 2'd2) && !(give && taken_o) && !redirect;

  wide_t ex_no, mem_no;                    // number of the one in EX, in MEM
  assign ex_no = next_q - 6'(front);
  assign mem_no = ex_no - 6'(mem_q);

  slop_bpred #(.IW(IW), .TABLES(TABLES), .TW(TW), .HISTORY(HISTORY)) dut (
    .clk_i, .rst_ni, .pc_i, .pc2_i, .br_i, .taken_o, .taken2_o(),
    .give_i(give), .give2_i(give2), .give2_taken_i(guess2_i),
    .done_i(done), .taken_i(taken), .wrong_i,
    .redirect_i(redirect), .trap_i(trap), .mem_go_i(mem_go), .mem_pc_i);

  wire [HL-1:0] dirs_kept = dirs_q >> (trap ? 3'(front) + 3'(mem_q) : 3'(front) - 3'(done));
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      id_q <= 2'd0;
      ex_q <= 1'b0;
      mem_q <= 1'b0;
      dirs_q <= '0;
      next_q <= 6'd0;
      redirect_q <= 1'b0;
    end else begin
      redirect_q <= redirect;
      mem_q <= !trap && (mem_go ? done : mem_q);
      if (redirect) begin
        id_q <= 2'd0;
        ex_q <= 1'b0;
        dirs_q <= dirs_kept;
        if (done) dirs_q[0] <= taken;
        next_q <= trap ? mem_no : ex_no + 6'(done);
      end else begin
        id_q <= id + 2'(give) + 2'(give2);
        ex_q <= issue || (ex_q && !done);
        next_q <= next_q + 6'(give) + 6'(give2);
        if (give && give2) dirs_q <= {dirs_q[HL-3:0], taken_o, guess2_i};
        else if (give || give2) dirs_q <= {dirs_q[HL-2:0], give ? taken_o : guess2_i};
      end
    end

  // ---- Which branch the rows were written for ----
  who_t [7:0] index_q, seen_q, known_q;    // index_ram, seen_ram, known_ram
  who_t       read_q;                      // the entries just read
  wide_t      block;                       // number of the block to look up
  who_t       index_new, now_seen;
  logic       train;
  wide_t      train_no_q;
  assign block = next_q + 6'd1 - 6'(dut.wait_q);
  assign index_new = '{valid: 1'b1, no: block + 6'd2};
  assign now_seen = '{valid: is_for(read_q, block + 6'd1), no: block + 6'd1};
  function automatic logic is_for(input who_t w, input wide_t no);
    return w.valid && (w.no == no);
  endfunction
  // A redirect keeps the blocks up to the last branch that stays.
  function automatic who_t keep(input who_t w, input wide_t last);
    keep = w;
    if ($signed(w.no - last) > 0) keep.valid = 1'b0;
  endfunction
  wide_t last;                             // block that was looked up last and stays
  assign last = trap ? mem_no : ex_no;
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      // Block 0 and the ones before it: the empty tables of the reset.
      for (int i = 0; i < 8; i++) begin
        index_q[i] <= '{valid: i <= 2, no: 6'(i)};
        seen_q[i] <= '{valid: i <= 1, no: 6'(i)};
        known_q[i] <= '{valid: i <= 1, no: 6'(i)};
      end
      read_q <= '{valid: 1'b1, no: 6'd2};
      train_no_q <= 6'd0;
    end else begin
      if (dut.look) begin
        index_q[3'(block + 6'd2)] <= index_new;
        seen_q[3'(block + 6'd1)] <= now_seen;
        known_q[3'(block + 6'd1)] <= now_seen;
        read_q <= index_new;
      end
      if (dut.replay_q) read_q <= index_q[3'(block + 6'd1)];
      if (redirect)
        for (int i = 0; i < 8; i++) begin
          index_q[i] <= keep((dut.look && (3'(i) == 3'(block + 6'd2))) ? index_new : index_q[i], last + 6'd2);
          if (!(dut.look && (3'(i) == 3'(block + 6'd1)))) begin
            seen_q[i] <= keep(seen_q[i], last + 6'd1);
            known_q[i] <= keep(known_q[i], last + 6'd1);
          end else if ($signed(block - last) > 0) begin
            seen_q[i].valid <= 1'b0;
            known_q[i].valid <= 1'b0;
          end
        end
      if (dut.retire) train_no_q <= mem_no;
    end

  logic [HL-1:0] done_dirs;                // of the branches after MEM
  assign done_dirs = dirs_q >> (3'(front) + 3'(mem_q));
  // A counter learns one cycle after dut.train: the row that was read for this branch,
  // and of its four the one for the directions of the two branches before it.
  logic [2:0]    taught_q;                 // of those two and of the branch, oldest first
  logic [IW-1:0] row_q;
  always_ff @(posedge clk_i) begin
    taught_q <= done_dirs[2:0];
    row_q <= dut.index_ram[3'(train_no_q)][TABLES*IW +: IW];
  end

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
  assign past = dirs_q >> (dut.wait_q - 2'd1);
  always_comb if (started && rst_ni) begin
    a_number:  assert ((dut.next_q == 3'(next_q)) && (dut.g_in_order.ex_q == 3'(ex_no)) &&
                       (dut.mem_q == 3'(mem_no)) && (dut.g_in_order.mem_v_q == mem_q));
    if (dut.retire) a_direction: assert (dut.g_in_order.mem_taken_q == dirs_q[front]);
    if (dut.look) begin
      a_history: assert ((dut.h0 == past[HD-1:0]) && (dut.fi == fold_i(past)) &&
                         (dut.ft == fold_t(past)));
      a_read:    assert (is_for(read_q, block + 6'd1));
    end
    if (dut.have1) a_guess: assert (is_for(known_q[3'(next_q)], next_q));
    if (dut.have2) a_guess2: assert (is_for(known_q[3'(next_q + 6'd1)], next_q + 6'd1));
    if (dut.train_q) a_knows: assert ((dut.knows_q == knows) && (dut.useful_q == useful));
    if (dut.train)
      a_train: assert ((dut.train_no_q == 3'(train_no_q)) &&
                       is_for(index_q[dut.train_no_q], train_no_q) &&
                       is_for(seen_q[dut.train_no_q], train_no_q));
    if (dut.learn_q)
      a_learn: assert (({dut.learn_at_q, dut.learn_taken_q} == taught_q) && (dut.learn_row_q == row_q));
  end

  always_comb if (started && rst_ni) begin
    c_wrong: cover (done && redirect && (id_q == 2'd2) && mem_q);  // everything full
    c_trap:  cover (trap && (id_q == 2'd2) && ex_q && mem_q);
    c_pair:  cover (dut.have2 && give && give2);
    c_train: cover (dut.train && redirect);
  end

  // ---- How the predictor keeps it, for the induction ----
  // Not promises to the outside: they are proven like the rest.
  logic [HL-1:0] looked;                   // of the lookups
  wide_t         oldest, no;               // oldest row still needed
  logic          rows, recent;
  assign looked = dirs_q >> dut.wait_q;
  assign oldest = mem_no - 6'(dut.train_q);
  always_comb begin
    rows = 1'b1;
    for (int k = 0; k < 8; k++) begin
      no = oldest + 6'(k);
      if ($signed(no - block) <= 1) rows &= is_for(index_q[3'(no)], no);
      if ($signed(no - block) <= 0) rows &= is_for(seen_q[3'(no)], no) && is_for(known_q[3'(no)], no);
    end
    recent = dut.dirs_q[0] == dirs_q[0];
    for (int i = 1; i < 3; i++)
      if (i < int'(dut.wait_q)) recent &= dut.dirs_q[i] == dirs_q[i];
  end
  always_comb if (started && rst_ni) begin
    h_front:   assert ((id_q != 2'd3) && (dut.replay_q == redirect_q) &&
                       (!redirect_q || ((front == 2'd0) && (dut.wait_q == 2'(mem_q)))));
    h_block:   assert ((dut.block_q == 3'(block)) && (dut.wait_q <= front + 2'(!ex_q)));
    if (!dut.replay_q) h_ahead: assert (dut.ahead_q == 3'(dut.block_q - dut.mem_q));
    h_dirs:    assert (recent && (dut.g_in_order.ex_dir_q == dirs_q[front]) &&
                       (!mem_q || (dut.g_in_order.mem_taken_q == dirs_q[front])));
    h_old:     assert ((dut.old_q == done_dirs[LONG:0]) && (dut.g_in_order.old_fi_q == fold_i(done_dirs)) &&
                       (dut.g_in_order.old_ft_q == fold_t(done_dirs)));
    if (!redirect_q)
      h_looked: assert ((dut.h0_q == looked[HD-2:0]) && (dut.fi_q == fold_i(looked)) &&
                        (dut.ft_q == fold_t(looked)) && is_for(read_q, block + 6'd1));
    h_rows:    assert (rows);
    if (dut.train_q) h_train: assert (train_no_q == mem_no - 6'd1);
    if (dut.train_q) h_train_no: assert (dut.train_no_q == 3'(train_no_q));
    if (dut.train_q)
      h_taught: assert ({dut.train_before_q, dut.train_after_q, dut.train_taken_q} == done_dirs[2:0]);
  end
endmodule
`default_nettype wire
