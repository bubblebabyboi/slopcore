// What the blocks of the out-of-order core share (#185): sizes, and
// the structs that go from one block to another. docs/OOO_DESIGN.md explains
// the blocks and the stages (R, Q, S, G, X, M1, M2).
//
// Unless a comment says something else, a struct comes from registers and
// means nothing while its `valid` is 0. A flush empties the whole window, so
// no struct says which branches came before it.
`default_nettype none
package slop_ooo_pkg;
  /* verilator lint_off UNUSEDPARAM */

  // ------------------------------------------------------------
  // Sizes
  // ------------------------------------------------------------
  localparam int unsigned NUM_LANES    = 2;   // renamed and committed per cycle; each lane has an ALU and its queue
  localparam int unsigned WINDOW       = 32;  // instructions between rename and commit: a power of two, and so is NUM_REGS
  localparam int unsigned NUM_REGS     = 64;  // physical registers, x and f each: at least 32 + WINDOW, so they cannot run out
  localparam int unsigned ALUQ         = 6;   // places in the queue of each ALU
  localparam int unsigned MEMQ         = 8;   // places in the memory queue, kept until a load has its data and a store its page
  localparam int unsigned SLOWQ        = 3;   // places in the slow queue: multiply, divide, crypto
  localparam int unsigned HEADQ        = 4;   // places in the head queue
  localparam int unsigned NUM_STORES   = 8;   // places in the store queue, kept until the data cache has the data
  localparam int unsigned NUM_BRANCHES = 16;  // branches and JALR between fetch and commit
  localparam int unsigned NUM_PAGES    = 64;  // entries of the small TLB in the load pipe, direct-mapped
  localparam bit          LINES_EARLY  = 0;   // a load may ask memory for a missing line while something older can still fail

  // Who writes registers: the ALU of each lane, and the load pipe, which also
  // carries the results of the slow units and of the head. Every writer has
  // its own copy of the registers, its bank.
  localparam int unsigned BANKS  = NUM_LANES + 1;
  localparam int unsigned BANK_L = NUM_LANES;  // the bank of the load pipe

  localparam int unsigned REG_W    = $clog2(NUM_REGS);
  localparam int unsigned BANK_W   = $clog2(BANKS);
  localparam int unsigned ROB_W    = $clog2(WINDOW);
  localparam int unsigned FILL_W   = (ROB_W > 5) ? ROB_W : 5;  // cycles after the reset (log2): a name or a free register in each
  localparam int unsigned MEMQ_W   = $clog2(MEMQ);
  localparam int unsigned STORE_W  = $clog2(NUM_STORES);
  localparam int unsigned BRANCH_W = $clog2(NUM_BRANCHES);
  localparam int unsigned OP_W     = 7;

  // ------------------------------------------------------------
  // Numbers
  // ------------------------------------------------------------
  // A place in a ring has a lap bit on top, which changes with every round.
  typedef logic [REG_W-1:0]    tag_t;     // physical register. x: 0 is x0, or none
  typedef logic [BANK_W-1:0]   bank_t;    // the copy that holds its value
  typedef logic [ROB_W:0]      rob_t;     // place in the reorder buffer
  typedef logic [STORE_W:0]    store_t;   // place in the store queue
  typedef logic [BRANCH_W-1:0] branch_t;  // number of a branch, modulo NUM_BRANCHES

  typedef struct packed {
    logic  fp;                    // f register, else x
    bank_t bank;                  // the copy to read
    tag_t  tag;                   // which register
  } reg_t;

  // Place a was filled before place p. p may also be the next free one.
  function automatic logic rob_before(input rob_t a, input rob_t p);
    return (a[ROB_W] == p[ROB_W]) ? a[ROB_W-1:0] < p[ROB_W-1:0] : a[ROB_W-1:0] >= p[ROB_W-1:0];
  endfunction

  // Reorder buffer to everybody. Whoever has to wait for older instructions
  // compares these places with his own. They only move forward, so an old value
  // makes him wait longer, but never go too early. An instruction counts in it
  // two cycles after its rename: nobody may ask before his S.
  typedef struct packed {
    logic any_open;               // some instruction can still fail,
    rob_t open;                   // and this is the oldest one
    logic any_other;              // the same two without the instruction that runs at the head (head_runs_t),
    rob_t other;                  // for the one that waits behind it
    rob_t oldest;                 // the oldest place that is taken, or the next free one. A place is free in the
                                  // cycle after its commit_t, not earlier: rename counts with this, too
  } progress_t;

  typedef struct packed {         // head to reorder buffer: the instruction that runs there
    logic valid;
    rob_t rob;
  } head_runs_t;

  // Head to memory queue: loads younger than this place do not start yet. It is the
  // oldest instruction that `bars` them and that is not over; an AMO or SC only until it
  // reads its address. stores: one of them changes mstatus, and how addresses are
  // translated. So younger stores wait, too.
  typedef struct packed {
    logic valid;
    logic stores;
    rob_t rob;
  } hold_t;

  // Head to store queue: an AMO or SC that has its address and is not over. A younger load
  // of these 8 bytes has to wait.
  localparam int unsigned NUM_LOCKS = 2;  // the one that runs, and the one behind it
  typedef struct packed {
    logic        valid;
    rob_t        rob;
    logic [11:3] offset;
  } lock_t;

  // Head -> store queue: is an older store than this one left that writes in these 8 bytes?
  // The answer comes one cycle later. It counts if nothing older could fail any more when
  // that was asked: then all older stores have their address.
  typedef struct packed {
    store_t      store;
    logic [11:3] offset;
  } before_t;

  // Nothing older than the instruction in place p can fail any more. The other
  // two come from progress_t.
  function automatic logic certain(input logic any_open, input rob_t open, input rob_t p);
    return !any_open || !rob_before(open, p);
  endfunction

  // Where an instruction runs.
  typedef enum logic [2:0] {
    U_ALU,                        // one cycle: the queue of either lane
    U_BRANCH,                     // conditional branch, JALR: the queue of lane 0
    U_SLOW,                       // multiply, divide, crypto: slow queue
    U_LOAD,                       // memory queue
    U_STORE,                      // memory queue and store queue
    U_HEAD,                       // FP arithmetic, vector, atomics, the CSRs of a trap handler, a FENCE that orders,
                                  // a load or store done again: head queue
    U_STOP,                       // other CSRs, xRET, ECALL, SFENCE.VMA, FENCE.I, WFI, illegal, fetch fault, interrupt:
                                  // head queue, and nothing is renamed behind it until it is over
    U_NONE                        // nothing to do: direct jump without a link, a FENCE without effect
  } unit_e;

  typedef enum logic [1:0] {      // what a U_STOP is
    STOP_INSN,                    // see insn
    STOP_PAGE,                    // it could not be fetched: page fault at the address konst,
    STOP_ACCESS,                  // or access fault
    STOP_IRQ                      // no instruction, but an interrupt before the one at pc
  } stop_e;

  // ------------------------------------------------------------
  // Decode to rename, NUM_LANES per cycle
  // ------------------------------------------------------------
  // For what runs at the head, slop_pkg::ctrl_t of slop_decoder travels
  // beside this struct.
  typedef struct packed {
    logic            valid;
    unit_e           unit;        // where it runs
    logic [OP_W-1:0] op;          // ALU: op_e. Branch, load, store: funct3. Slow: {0, word, funct3} or {1, BOP_*}.
                                  // Stop: stop_e
    logic            bars;        // U_HEAD: younger loads wait for it (hold_t). All that go to memory, but not LR and
                                  // vector loads; and a FENCE that orders. Rename sets it for a redo, too.
                                  // And a CSR instruction that may change SUM, MXR, MPRV or MPP: bars_stores
    logic            safe;        // U_HEAD: it cannot fail. vset*: what may stop it is known here
    logic            alu;         // an ALU queue gets it: U_ALU, U_BRANCH, and a vset* with its type in the instruction.
                                  // That is U_HEAD, too: the ALU makes vl, for rd and for the head, which changes the
                                  // CSRs and says done
    logic            uses1;       // reads rs1, and that is not x0
    logic            uses2;       // the same for rs2
    logic            uses3;       // the same for rs3, always an f register
    logic            fp1;         // rs1 is an f register
    logic            fp2;         // rs2 is an f register
    logic            writes;      // writes rd, and that is not x0
    logic            fpd;         // rd is an f register
    logic [4:0]      rs1;         // the numbers in the instruction
    logic [4:0]      rs2;
    logic [4:0]      rs3;
    logic [4:0]      rd;
    logic            use_konst;   // the second operand is konst
    logic [63:0]     konst;       // immediate, pc + immediate, or the address behind a jump: ready to use
    logic [11:0]     offset;      // load, store, JALR: added to rs1 in X
    logic [63:0]     target;      // branch: where to go on if the guess is wrong. JALR: the guess
    logic            taken;       // branch: the guess
    branch_t         branch;      // branch, JALR: its number
    logic [63:0]     pc;          // its address
    logic            half;        // 16 bits long
    logic [31:0]     insn;        // expanded to 32 bits; an illegal one as it is in memory
  } dec_t;

  // Of those that bar loads only a CSR instruction has this bit in its opcode.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic bars_stores(input dec_t d);
    return d.bars && d.insn[6];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // VLMAX, from vsew and vlmul: a power of two, or 0 if there is no such type.
  function automatic logic [9:0] vlmax_of(input logic [5:0] t);
    vlmax_of = '0;
    for (int i = 0; i < 32; i++)
      if ((t == 6'(i)) && (i % 8 != 4))
        vlmax_of |= 10'd1 << (6 + ((i % 8 > 4) ? i % 8 - 8 : i % 8) - i / 8);
  endfunction
  // The smaller one of n and VLMAX.
  function automatic logic [9:0] at_most(input logic [9:0] n, input logic [9:0] vlmax);
    logic from, more;             // VLMAX has its bit here or below; n is not smaller
    from = 1'b0;
    more = vlmax == '0;
    for (int b = 0; b < 10; b++) begin
      from |= vlmax[b];
      more |= from && n[b];
    end
    return more ? vlmax : n;
  endfunction

  // Slow is always right: each of these may be 1 in any cycle, also for single
  // instructions at random. For tests, and to find the class that makes a program
  // fail (#193).
  typedef struct packed {
    logic bet;                    // in the cycle of its X no load wakes its users early (wake_t.bet)
    logic load;                   // to the head: loads of x registers,
    logic store;                  // stores of x registers,
    logic fp;                     // loads and stores of f registers
    logic alu;                    // alone in the window: U_ALU and U_NONE,
    logic branch;                 // U_BRANCH,
    logic slow;                   // U_SLOW,
    logic head;                   // U_HEAD. Behind U_STOP nothing goes in anyway
  } slower_t;

  // ------------------------------------------------------------
  // Rename to queues, reorder buffer and head, NUM_LANES per cycle
  // ------------------------------------------------------------
  typedef struct packed {
    logic used;                   // there is something to read
    logic pair;                   // made by an older instruction of the same group
    reg_t from;                   // the register, and the copy to read
  } source_t;

  typedef struct packed {
    dec_t          d;             // as decoded; valid: d.valid
    bank_t         lane;          // d.alu: the queue that rename chose
    rob_t          rob;           // its place
    store_t        store;         // a store: its place. Others: the next free one, so all older stores are before it
    source_t [2:0] src;           // [2] only for a fused multiply-add
    reg_t          dst;           // if d.writes
  } uop_t;

  // ------------------------------------------------------------
  // Waiting for operands
  // ------------------------------------------------------------
  // What an operand waits for. The ALU queues find it out in Q, for the
  // operands of all queues.
  typedef struct packed {
    logic [NUM_LANES-1:0][ALUQ-1:0] place;  // the instruction in this place of an ALU queue (places_t)
    logic                           load;   // its number to come out of the load pipe (wake_t)
  } wait_t;

  // ALU queues to all queues. Not from registers.
  typedef struct packed {
    logic [NUM_LANES-1:0][ALUQ-1:0] started;  // who needs the result may start in the next cycle, but unless this
                                              // one is gone by then, that is a bet, too
    logic [NUM_LANES-1:0][ALUQ-1:0] gone;     // for good, its place is free: it has started and did not bet, or it
                                              // has won. Who starts later finds the result
  } places_t;
  // The same places, from registers: it started on a bet two cycles ago and has won
  // it. Who starts in this cycle or later finds the result.
  typedef logic [NUM_LANES-1:0][ALUQ-1:0] won_t;

  // The load pipe announces what comes out of M2: loads, slow units, head.
  typedef struct packed {
    logic bet;                    // in X, two cycles before M2: who starts in the next cycle, and only then, meets the
                                  // data in the bypass
    logic bet_won;                // for certain, for it was booked (book_t). 0: a load, which may not find its data.
                                  // Who starts on that has not started if came_t says so
    logic bet_fp;                 // it is an f register
    tag_t bet_tag;                // which one
    logic m2_fp;                  // the one in M2, if there is one, so that the numbers are compared before sure
    tag_t m2_tag;
    logic sure;                   // the cycle after M2: the data came. Who starts in this cycle or later finds it
    logic sure_fp;                // m2_fp and m2_tag of the last cycle
    tag_t sure_tag;
  } wake_t;

  // Registers to queues, in G: what has started has all its operands. 0: a bet was
  // lost, so it has not started, and nothing of it may be seen. It is still in its
  // queue, and waits for what it does not have. Not from registers.
  typedef struct packed {
    logic [NUM_LANES-1:0] alu;    // alu_go_t
    logic                 mem;    // mem_go_t
    logic                 data;   // data_go_t
  } came_t;

  // ------------------------------------------------------------
  // Queues to registers and units, in G. Read from LUT RAM by the place that S picked
  // ------------------------------------------------------------
  typedef struct packed {         // to the ALU of a lane
    logic            valid;
    rob_t            rob;         // its place in the reorder buffer
    logic            is_branch;   // branch or JALR. Lane 0 only
    logic            is_jalr;     // which of them: src[0] + offset must be target. Else op is the condition
    logic [OP_W-1:0] op;
    reg_t [1:0]      src;         // operands; [1] unless use_konst
    logic [1:0]      bet;         // which of them it has only if a bet is won: it must be made in this cycle
    tag_t            dst;         // 0: none. Its bank is the lane
    logic            both;        // a vset*: the head says when it is done
    logic            use_konst;   // from here on as in dec_t
    logic [63:0]     konst;
    logic [11:0]     offset;
    logic [63:0]     target;
    logic            taken;
    branch_t         branch;
  } alu_go_t;

  typedef struct packed {         // to the multiplier, divider and crypto unit
    logic            valid;
    rob_t            rob;         // its place in the reorder buffer
    logic [OP_W-1:0] op;          // as in dec_t
    reg_t [1:0]      src;         // read through the ports of the last lane
    tag_t            dst;         // in BANK_L
  } slow_go_t;

  typedef struct packed {         // to the address adder and the load pipe
    logic              valid;
    rob_t              rob;       // its place in the reorder buffer
    logic [MEMQ_W-1:0] at;        // its place in the memory queue, kept until the answer is not M_LATER
    logic              is_store;  // a store: this is only its address
    store_t            store;     // as in uop_t
    reg_t              base;      // register with the address
    logic              bet;       // as in alu_go_t
    logic [11:0]       offset;    // to be added
    logic [2:0]        funct3;    // size and sign
    reg_t              dst;       // of a load
    logic              known;     // not the first try: the page is known and allowed,
    logic [43:0]       page;      // and this is it (physical)
  } mem_go_t;

  typedef struct packed {         // memory queue: the data of a store, in program order
    logic   valid;
    store_t store;                // where the store queue puts them, one cycle later
    reg_t   src;                  // f: read through the second port of the f registers
    logic   bet;                  // as in alu_go_t
  } data_go_t;

  typedef struct packed {         // head: up to three operands
    logic       valid;
    reg_t [2:0] src;              // x: [0] through the port for addresses, [1] through the one for store data.
                                  // f: each through a port of its own
  } head_go_t;

  // Who borrows a slot says so in S, and its owner picks nothing in that cycle.
  // Not from registers.
  typedef struct packed {
    logic alu;                    // slow units: slow_go_t follows, so the last lane pauses
    logic mem;                    // head: head_go_t follows, so memory queue and store data pause
  } pause_t;

  // A result of a slow unit or of the head takes the slot of a load. It is
  // booked in S, and the memory queue picks nothing in that cycle. The 64 bits
  // follow four cycles later, in M2, and may still be on their way before. Slow
  // units go first; the head asks again until it gets a slot. Not from registers.
  typedef struct packed {
    logic valid;
    rob_t rob;                    // the load pipe reports it as done
    reg_t dst;                    // and announces it (wake_t)
  } book_t;

  // A vset* that has left the queue of the head, but may still wait for the instruction in
  // front of it (slop_ooo_head to slop_ooo_vec). From registers.
  typedef struct packed {
    logic       valid;
    logic       vill;             // its vtype: not supported,
    logic [7:0] vtype;            // or this
    logic [9:0] vl;               // the smaller one of what it asks for and VLMAX
  } vset_t;

  // What a vector load or store asks for (slop_ooo_vec to the head). Not from
  // registers. Nothing in it depends on the answer of memory, and only wide on the
  // translation: on the place of a byte in its doubleword.
  typedef struct packed {
    logic        misalign;        // it traps because of its address
    logic        xlate;           // va needs its translation
    logic        next;            // no access yet, but va is the next one
    logic        wide;            // the PMP has to allow all 8 bytes around va
    logic [7:0]  bytes;           // of the aligned doubleword
    logic [63:0] va;
    logic [2:0]  low;             // if it traps, the lowest bits of the address are these
    logic [63:0] data;
  } vec_access_t;

  // ------------------------------------------------------------
  // Results
  // ------------------------------------------------------------
  typedef struct packed {         // into a bank and to the bypass, one per bank
    logic        valid;
    logic        fp;              // BANK_L only: into the f registers
    tag_t        tag;             // which register
    logic [63:0] data;            // its new value
  } write_t;

  // To the reorder buffer. Reporters: each lane, the load pipe (loads, the page
  // of a store, and done for book_t), the store queue (done: a store has its
  // page and its data) and the head.
  typedef struct packed {
    logic             valid;
    logic [ROB_W-1:0] at;         // place, without the lap
    logic             done;       // the result is there. A lane, 0: this is the vl of a vset*, for the head
    logic             shut;       // cannot fail any more: once for each that could. FP and vector arithmetic at the head:
                                  // as soon as it has started. For U_ALU, U_SLOW and U_NONE it says nothing, 0 or 1
    logic             fail;       // with done: all that is younger is wrong. Without: it has to be done again or it traps.
                                  // The done comes with it or earlier, never later
  } report_t;

  // ------------------------------------------------------------
  // Branches, and going back
  // ------------------------------------------------------------
  typedef struct packed {         // lane 0 to the front end: every branch that ran
    logic        valid;
    branch_t     branch;          // its number
    logic        taken;           // what it really does
    logic [63:0] pc;              // where it really goes, but not for a branch that was guessed right
    logic        redirect;        // wrong guess, and the oldest one known: fetch goes on at pc,
                                  // and rename is closed until the next flush
  } resolve_t;

  // Commit to everybody: from now on the window is empty. In the cycle after a
  // failed instruction was the oldest, together with its commit_t if it commits.
  // Everything else that is said in this cycle comes from the window and does
  // not count.
  typedef struct packed {
    logic        valid;
    logic        steer;           // fetch goes on at pc. 0: a wrong branch steered it long ago
    logic [63:0] pc;              // the next instruction, if steer
    logic        to_head;         // only with steer, too. 1: if the one at pc is a load or store, it goes to the head,
                                  // and no interrupt is put before it. 0: the small TLB forgets the pages that it refuses
  } flush_t;

  // Head to reorder buffer: the last two of flush_t for an instruction that
  // failed there, from its report until the flush.
  typedef struct packed {
    logic        to_head;         // 1: the interrupt was gone, so go on at the own pc of its marker. 0: trap, xRET, ...
    logic [63:0] pc;
  } head_next_t;

  // ------------------------------------------------------------
  // Commit, NUM_LANES per cycle: what the reorder buffer decided one cycle before
  // ------------------------------------------------------------
  typedef struct packed {
    logic       valid;            // counted, and in the trace
    logic       writes;           // rename: rd gets the oldest register that was given out
    logic       fpd;              // in the map of the f registers
    logic [4:0] rd;               // the number in the instruction
    logic       is_store;         // store queue: the oldest store that was not final is final
    logic       is_branch;        // predictors: learn from the oldest branch, its number is free. One per cycle
    logic       is_load;          // event counters
    logic       is_call;          // jump predictor: a direct call, JAL with rd x1 or x5
  } commit_t;

  // ------------------------------------------------------------
  // Load pipe
  // ------------------------------------------------------------
  // The question for a page that the small TLB does not have, or not for
  // writing. There is never more than one. While its instruction can be removed, only
  // the two levels of the TLB are asked, not the page tables.
  typedef struct packed {
    logic        valid;           // until page_end_t
    logic        walk;            // it is certain, and all stores before a store are in the cache
    logic        is_store;        // the walker sets D too
    logic        ahead;           // page_ahead_t was this question one cycle ago
    logic        walk_ahead;      // the same if `walk` is set, but known early
    logic [51:0] vpage;           // address bits 63 to 12 of the program
  } page_ask_t;

  // For an MMU that translates into a register: the question of the next cycle, if there
  // is one, and if it is not another one after all.
  typedef struct packed {
    logic        waits;           // page_ask_t has it already
    logic        is_store;
    logic [51:0] vpage;
  } page_ahead_t;

  typedef struct packed {         // in the same cycle, not from a register
    logic        done;            // page_t comes in the next cycle,
    logic        none;            // or it is not in the TLB, or not allowed. Never with `walk`
    logic        wrote;           // before `done`: the walk writes an A or D bit
  } page_end_t;

  typedef struct packed {         // the MMU's answer, and the entry of the small TLB that it fills
    logic        valid;
    logic [51:0] vpage;           // as asked
    logic [43:0] page;            // physical
    logic        load_ok;         // the whole page is cacheable, readable and allowed by the PMP. 0: the head has to do it
    logic        store_ok;        // the same for writing, and D is set
    logic        store_no;        // the head has to do a store. Neither: no store has asked yet
    logic        any_sum;         // the answer is the same with the other value of SUM,
    logic        any_mxr;         // and of MXR
  } page_t;

  typedef struct packed {         // to the store queue, in M1
    logic        valid;
    logic        is_store;        // a store leaves its offset and bytes. A load asks for older ones
    store_t      store;           // as in uop_t
    rob_t        rob;             // of a store: the store queue reports it as done
    logic [11:0] offset;          // these address bits are the same before and after translation
    logic [7:0]  bytes;           // of the aligned 8 bytes
  } search_t;

  typedef struct packed {         // its answer to a load, in M2
    logic        overlap;         // an older store writes some of these bytes. About the youngest one of them:
    logic        covers;          // it writes them all, and its data and its page are there
    logic [43:0] page;            // must be the page of the load
    logic [63:0] data;            // the aligned 8 bytes
  } found_t;

  typedef enum logic [1:0] {      // what becomes of a load or store in M2
    M_DATA,                       // load: here is the data. Store: the store queue has its address
    M_LATER,                      // stays in the memory queue and tries again
    M_REDO                        // has done nothing: the head has to do it
  } answer_e;

  typedef struct packed {         // load pipe to memory queue and store queue. In M2, one cycle after its search_t
    logic              valid;
    logic [MEMQ_W-1:0] at;        // its place in the memory queue
    answer_e           answer;    // what becomes of it
    logic              known;     // keep the page: for the next try, or as the page of the store
    logic [43:0]       page;      // physical
  } leave_t;

  // The port of the load pipe at the data cache: it takes a load per cycle and never
  // makes it wait. For a slot that carries a book_t, the load pipe asks for 8 bytes at
  // offset 0. Head, page walker and committed stores have ports of their own.
  typedef struct packed {         // in X, straight from the adder: the cache reads its RAMs in M1
    logic        valid;
    logic [11:0] offset;          // address bits 11 to 0
    logic [2:0]  funct3;          // size and sign
    logic        ones;            // FLW: bits 63 to 32 become 1
  } cache_ask_t;

  typedef struct packed {         // in M2
    logic        ok;              // the page may be read
    logic        fetch;           // if the line is not there, ask memory for it. Said again with every try, also while
                                  // the line is on its way
    logic [43:0] page;            // physical
    logic        other;           // this result does not come from the cache but is `data`:
    logic [63:0] data;            // from the store queue, a slow unit or the head
  } cache_page_t;

  typedef struct packed {         // in M2, not from registers
    logic        hit;             // the line is there
    logic [63:0] data;            // shifted and extended, straight to the bypass
    logic        again;           // a line has come, a store was written, ...: a load that starts in the next cycle may
                                  // find what was missing. It counts when it becomes 1. Only a hint: if it comes too
                                  // early, the answer is M_LATER again, and without it a load tries after 16 cycles
    logic        comes;           // in M2: the line of this load is on its way, or it asks for it now. Then
    logic        again_own;       // this hint is for it in place of `again`. It counts in every cycle
    logic        idle;            // no line is on its way: what again_own has said so far is not about the next one
  } cache_tell_t;

  // Store queue to the data cache: the oldest store that is final, until the
  // cache has taken it.
  typedef struct packed {
    logic        valid;
    logic [55:3] addr;            // physical
    logic [7:0]  bytes;
    logic [63:0] data;
  } store_put_t;

  // Memory queue and store queue to the head, which waits for older loads and stores.
  typedef struct packed {
    logic   load;                 // some load has no data yet,
    rob_t   load_rob;             // and this is the oldest one
    store_t store;                // the oldest store that is not in the data cache, or the next free place. All older
                                  // ones are written when this is uop_t.store
  } mem_left_t;

  /* verilator lint_on UNUSEDPARAM */

  // ------------------------------------------------------------
  // The operations that the ALUs finish in one cycle, and their control
  // signals (#187)
  // ------------------------------------------------------------
  // The same set as slop_alu and slop_bext. The W ones work on the
  // low half and extend its sign.
  typedef enum logic [5:0] {
    OP_ADD, OP_SUB, OP_ADDW, OP_SUBW, OP_ADD_UW, OP_SH1ADD, OP_SH2ADD, OP_SH3ADD,
    OP_SH1ADD_UW, OP_SH2ADD_UW, OP_SH3ADD_UW, OP_SLT, OP_SLTU, OP_MIN, OP_MINU, OP_MAX,
    OP_MAXU, OP_AND, OP_OR, OP_XOR, OP_ANDN, OP_ORN, OP_XNOR, OP_COPY_B,
    OP_SLL, OP_SRL, OP_SRA, OP_ROL, OP_ROR, OP_SLL_UW, OP_BEXT, OP_SLLW,
    OP_SRLW, OP_SRAW, OP_ROLW, OP_RORW, OP_BSET, OP_BCLR, OP_BINV, OP_SEXT_B,
    OP_SEXT_H, OP_ORC_B, OP_REV8, OP_BREV8, OP_CZERO_EQZ, OP_CZERO_NEZ, OP_PACK, OP_PACKH,
    OP_PACKW
  } op_e;

  typedef struct packed {
    logic       word;                   // W: low half, sign extended
    logic       uw;                     // the upper half of a counts as zero
    logic       add;                    // the sum is the result
    logic       sub;                    // a - b, also to compare
    logic [1:0] scale;                  // a << scale
    logic       less, minmax;           // the comparison, or the operand it selects
    logic       unsigned_, max;
    logic       band, bor, bxor, copy_b, invert_b;
    logic       shift, left, rotate, arith, bext;
    logic       bset, bclr, binv;
    logic       sext_b, sext_h, orc_b, rev8, brev8, czero, czero_nez, pack, packh, packw;
  } ctrl_t;

  // Decoded one cycle ahead, during the register read.
  function automatic ctrl_t decode(input logic [5:0] op);
    ctrl_t c;
    c = '0;
    c.word = op inside {OP_ADDW, OP_SUBW, OP_SLLW, OP_SRLW, OP_SRAW, OP_ROLW, OP_RORW};
    c.uw = op inside {OP_ADD_UW, OP_SH1ADD_UW, OP_SH2ADD_UW, OP_SH3ADD_UW, OP_SLL_UW};
    c.add = op inside {OP_ADD, OP_SUB, OP_ADDW, OP_SUBW, OP_ADD_UW, OP_SH1ADD, OP_SH2ADD,
                       OP_SH3ADD, OP_SH1ADD_UW, OP_SH2ADD_UW, OP_SH3ADD_UW};
    c.sub = op inside {OP_SUB, OP_SUBW, OP_SLT, OP_SLTU, OP_MIN, OP_MINU, OP_MAX, OP_MAXU};
    c.scale[0] = op inside {OP_SH1ADD, OP_SH3ADD, OP_SH1ADD_UW, OP_SH3ADD_UW};
    c.scale[1] = op inside {OP_SH2ADD, OP_SH3ADD, OP_SH2ADD_UW, OP_SH3ADD_UW};
    c.less = op inside {OP_SLT, OP_SLTU};
    c.minmax = op inside {OP_MIN, OP_MINU, OP_MAX, OP_MAXU};
    c.unsigned_ = op inside {OP_SLTU, OP_MINU, OP_MAXU};
    c.max = op inside {OP_MAX, OP_MAXU};
    c.band = op inside {OP_AND, OP_ANDN};
    c.bor = op inside {OP_OR, OP_ORN};
    c.bxor = op inside {OP_XOR, OP_XNOR};
    c.copy_b = op == OP_COPY_B;
    c.invert_b = op inside {OP_ANDN, OP_ORN, OP_XNOR};
    c.shift = op inside {OP_SLL, OP_SRL, OP_SRA, OP_ROL, OP_ROR, OP_SLL_UW, OP_BEXT,
                         OP_SLLW, OP_SRLW, OP_SRAW, OP_ROLW, OP_RORW};
    c.left = op inside {OP_SLL, OP_SLL_UW, OP_SLLW, OP_ROL, OP_ROLW};
    c.rotate = op inside {OP_ROL, OP_ROR, OP_ROLW, OP_RORW};
    c.arith = op inside {OP_SRA, OP_SRAW};
    c.bext = op == OP_BEXT;
    c.bset = op == OP_BSET;
    c.bclr = op == OP_BCLR;
    c.binv = op == OP_BINV;
    c.sext_b = op == OP_SEXT_B;
    c.sext_h = op == OP_SEXT_H;
    c.orc_b = op == OP_ORC_B;
    c.rev8 = op == OP_REV8;
    c.brev8 = op == OP_BREV8;
    c.czero = op inside {OP_CZERO_EQZ, OP_CZERO_NEZ};
    c.czero_nez = op == OP_CZERO_NEZ;
    c.pack = op == OP_PACK;
    c.packh = op == OP_PACKH;
    c.packw = op == OP_PACKW;
    return c;
  endfunction
endpackage
`default_nettype wire
