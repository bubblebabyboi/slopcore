// L1 data cache of the out-of-order core (#191, #178; docs/OOO_DESIGN.md,
// "Memory"): write-back, write-allocate. While it fetches a line and while it
// writes an old one back, loads that hit get their data and stores that hit are
// taken.
//
// Loads. One can come in every cycle, and none ever waits:
//   X    ask_i    the data RAMs get its address, straight from the adder
//   M1   keys_i   read into output registers. EARLY_PICK compares both possible pages
//   M2   page_i   tags are compared, the word is picked, shifted and extended
//        tell_o   the data, or no hit. The load then tries again
//
// Above one page per way, X also supplies a bank hint. All tag lookups,
// forwarding and read/write conflicts use that same bank until M2 verifies
// the translated address. A disagreement is neither a hit nor a miss. The
// load retries with its saved physical page. Stores and the walker always
// index by the physical address.
//
// Ways. PART bits of the tag pick the way, and the whole tag says whether it is
// a hit. So no two lines of a set may have the same PART bits: a new line takes
// the place of the one that has. Else it takes one that was not used since its bit
// was cleared (an empty way never was), else way 0. A miss that finds all used bits of
// its set at 1 clears them.
//
// RAMs. There are as many ways as words (8 bytes) in a line, and word w of way k is
// in RAM k ^ w. A load reads the same place of all RAMs and finds word w of every
// way there; and the words of one line are in different RAMs. So a whole line goes
// in or out in one cycle. A line is there or it is not, never a part of it. If the old
// line was written, it is read into old_q while the last words of the new one come
// (near), and stores wait from then on. A load that is in X in this cycle loses the
// RAMs. The new line goes in from fill_q (SWAP).
//
// Stores of the store queue come one per cycle: tags for next_i, compare, taken.
// If one is not taken, its tags stay in their register: that is known too late to read them again.
// The write follows one cycle later (w_q). A load in X then reads the old word and
// does not find the store in the queue any more. It gets the data of the store, as if
// there were one more way (m2_new_q), or tries again if it needs other bytes, too.
//
// Loads for the line that comes do not wait until it is in: each word can be read as soon
// as it is in fill_q (m1_comes), again as if there were one more way. The load pipe hears of
// the line early enough for that: a hint takes three cycles until the load is in X again, and
// one more until M1. So it comes with the first word, or for the last words of a line
// as many words later as the load that asked for the line has to wait (hint_q). Neither
// the words nor this hint come early if a line with the same PART bits is still in the set.
// Loads for other lines do not hear of that: they would find nothing, and be on their way
// when the cache is free for them. So a load is told whether its line is on its way (comes),
// and then only `again_own` is for it, else only `again`.
//
// Head and walker: one access at a time, in the state side_q. LOOK compares the
// tags, DATA picks the word and answers the head, DONE answers in all other cases. They
// read the RAMs when no load is in X, or after three cycles in its place. No store of
// the queue is taken meanwhile: none may come between the walker's look at a page table
// entry and its write, or between the two halves of an AMO. An atomic may come while the
// queue still has stores of other bytes (head_early_i). Then it gets no device. Nor does
// a walk for fetch that may be for a wrong guess (walk_guess_i): a table in uncached memory is
// not read for it. walk_later_o says so, and the walker gives this walk up.
//
// The head says one cycle ahead where it goes (head_pre_i). Tags and RAMs are read
// then, if they are free. So with its request comes LOOK at once (quick): a store that
// hits is taken and answered in this cycle, a load answered in the next one. If that
// fails, the request goes the long way. A vector load says two cycles ahead where it goes
// (head_then_i), and the cache reads that word when it can: then its answer comes at once.
//
// Misses. One line at a time (line_q), for whoever finds the cache free. Nobody
// is remembered: loads, stores, head and walker ask again. Nothing is fetched for a load
// that does not ask for it (page_i.fetch): it may not read there, or it is not certain
// and LINES_EARLY is 0.
//
// Stores for the line that is missing. Until memory is asked for it, those of whole words
// are taken all the same (joins): they go into fill_q, and what memory has of these words
// does not count (have_q). If they write all of the line, memory is never asked (enters).
// If the bus is free, wait for stores only when the preceding stores wrote every word
// and no load misses. SLOP_DCACHE_COPY instead remembers the word offsets across loads
// and limits the wait to the time of the last refill.
//
// Bus: one transaction at a time, as in slop_dcache. An old line that was written
// goes to memory in the cycle behind the new one, before anything else. Accesses to
// devices wait until memory has taken its last word, and so does the end of CLEAN. So
// memory is up to date for them, and old_q never has to be searched.
`default_nettype none

// 1 read port, 1 write port, and a register behind them, as in a block RAM. A
// read of the word that is just written gives the old one.
module slop_ooo_dcache_ram #(
    parameter int unsigned DEPTH = 512
) (
    input  wire                      clk_i,
    input  wire                [7:0] we_i,
    input  wire  [$clog2(DEPTH)-1:0] waddr_i,
    input  wire               [63:0] wdata_i,
    input  wire  [$clog2(DEPTH)-1:0] raddr_i,
    output logic              [63:0] rdata_o
);
  (* ram_style = "block" *) logic [63:0] mem_q [0:DEPTH-1];
  logic [63:0] read_q;
  always_ff @(posedge clk_i) begin
    for (int b = 0; b < 8; b++) if (we_i[b]) mem_q[waddr_i][8*b+:8] <= wdata_i[8*b+:8];
    read_q  <= mem_q[raddr_i];
    rdata_o <= read_q;
  end
endmodule

module slop_ooo_dcache
  import slop_ooo_pkg::*;
#(
    parameter int unsigned SETS = 64,
    parameter int unsigned WAYS = 8,              // and words in a line
    parameter int unsigned PART = 8,              // tag bits that pick the way
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0,
    parameter bit WALK_PMP_STABLE = 1'b0,
    parameter bit EARLY_PICK = 1'b0             // keys_i supplies both page candidates in M1
) (
    input  wire                clk_i,
    input  wire                rst_ni,
    input  wire                cache_en_i,        // 0: head and walker go to memory
    // Load pipe
    input  wire cache_ask_t    ask_i,             // X
    /* verilator lint_off UNUSEDSIGNAL */        // only with EARLY_PICK
    input  wire cache_keys_t   keys_i,            // M1
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire cache_page_t   page_i,            // M2
    output cache_tell_t        tell_o,
    // Store queue
    input  wire store_put_t    put_i,
    /* verilator lint_off UNUSEDSIGNAL */         // only the set
    input  wire [(SETS*WAYS > 512 ? 13 : 11):3] next_i, // physical word of the next store
    /* verilator lint_on UNUSEDSIGNAL */
    output wire                put_ready_o,
    // Head: the request stays until its answer
    input  wire                head_req_i,
    input  wire                head_early_i,      // older stores may be left, of other bytes: no device yet
    input  wire         [63:0] head_addr_i,
    input  wire          [1:0] head_op_i,         // of slop_cache_pkg
    input  wire          [7:0] head_bytes_i,
    input  wire         [63:0] head_data_i,
    output wire                head_rsp_o,
    input  wire                head_pre_i,        // it may ask in the next cycle,
    /* verilator lint_off UNUSEDSIGNAL */         // only the set and the word
    input  wire         [11:3] head_pre_addr_i,   // for this word,
    input  wire                head_then_i,       // or in the one after that, for this one
    input  wire         [11:3] head_then_addr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    // Page walker
    input  wire                walk_req_i,
    input  wire                walk_ok_i,         // the PMP has its verdict,
    input  wire                walk_allow_i,      // and this is it
    input  wire                walk_lock_i,       // it writes what it has just read
    input  wire                walk_drop_i,       // nobody wants the answer any more
    input  wire                walk_guess_i,      // it may be for a wrong guess: no device
    input  wire         [63:0] walk_addr_i,
    input  wire                walk_we_i,
    input  wire         [63:0] walk_data_i,
    output wire                walk_grant_o,      // the answer, or the PMP says no
    output wire                walk_allowed_o,    // grant with a successful PMP verdict
    output wire                walk_later_o,      // no answer: walk_guess_i, and it is not cached
    output wire         [63:0] walk_rdata_o,      // the walker's word, with an allowed read grant
    output wire         [63:0] side_data_o,       // the head's word, with its answer
    // Events
    output wire                load_o,            // a load, the head or the walker has read,
    output wire                store_o,           // a store was taken:
    output wire         [63:0] store_addr_o,
    output wire          [7:0] store_bytes_o,
    output wire         [63:0] store_data_o,
    output logic               miss_o,            // a line was missing: it is fetched, or stores write it
    // Memory bus, as slop_dcache
    output logic               bus_req_valid_o,
    input  wire                bus_req_ready_i,
    output logic        [63:0] bus_req_addr_o,
    output logic               bus_req_write_o,
    output logic         [7:0] bus_req_len_o,
    output logic        [63:0] bus_req_wdata_o,
    output logic         [7:0] bus_req_be_o,
    output logic               bus_req_last_o,
    input  wire                bus_rsp_valid_i,
    input  wire         [63:0] bus_rsp_rdata_i,
    /* verilator lint_off UNUSEDSIGNAL */         // only checked
    input  wire                bus_rsp_last_i
    /* verilator lint_on UNUSEDSIGNAL */
);
  import slop_cache_pkg::DOP_LOAD, slop_cache_pkg::DOP_STORE, slop_cache_pkg::DOP_CLEAN,
         slop_cache_pkg::pma_cacheable;
  localparam int unsigned WORD_W = $clog2(WAYS);  // of a word in its line, and of a way
  localparam int unsigned SET_W  = $clog2(SETS);
  localparam int unsigned AT_W   = SET_W + WORD_W;
  localparam int unsigned TAG_W  = 53 - AT_W;
  // Only the resident tag RAMs may omit high zero bits. Both physical
  // cache windows must end at or below 2^37, including carry out of bit 63.
  // The core grants page_i.fetch and queued stores for cacheable memory
  // only. The head and walker check the same windows here before allocation.
  localparam logic [64:0] TAG_LIMIT = 65'd1 << 37;
  localparam bit LOW_WINDOWS =
      ({1'b0, C0_BASE} + {1'b0, C0_SIZE} <= TAG_LIMIT) &&
      ({1'b0, C1_BASE} + {1'b0, C1_SIZE} <= TAG_LIMIT);
  localparam int unsigned RESIDENT_W =
      (SETS == 256 && WAYS == 8 && LOW_WINDOWS) ? 37 - 3 - AT_W : TAG_W;
  localparam int unsigned OFFSET_W = AT_W > 9 ? 14 : 12;
  localparam int unsigned PRE_W = AT_W > 9 ? 9 : AT_W;
  if ((WAYS < 2) || ((1 << WORD_W) != WAYS) || (SETS < 2) || ((1 << SET_W) != SETS) || (AT_W > 11)) begin : g_sizes
    $error("slop_ooo_dcache: sizes must be powers of 2, and a way at most four pages");
  end

  typedef logic [WAYS-1:0]   ways_t;              // one bit for each way, or for each RAM
  typedef logic [WORD_W-1:0] word_t;              // number of a word, a way or a RAM
  typedef logic [SET_W-1:0]  set_t;
  typedef struct packed {
    logic [TAG_W-1:0] tag;
    set_t             set;
    word_t            word;
  } addr_t;                                       // physical address bits 55 to 3
  typedef struct packed {
    logic             valid;
    logic [TAG_W-1:0] tag;
  } entry_t;

  // Restore the complete 56-bit address for comparisons and write-back.
  // The valid bit is separate from the zero-extended tag.
  function automatic entry_t expand_tag(input logic [RESIDENT_W:0] stored);
    expand_tag = '{valid: stored[RESIDENT_W], tag: TAG_W'(stored[RESIDENT_W-1:0])};
  endfunction

  // From ways to RAMs and back, for word w. (With a loop around each multiplexer:
  // Yosys makes a shifter of an index.)
  function automatic ways_t turn(input ways_t a, input word_t w);
    turn = '0;
    for (int i = 0; i < int'(WAYS); i++)
      for (int r = 0; r < int'(WAYS); r++) if (w == word_t'(i)) turn[r] |= a[r^i];
  endfunction
  function automatic word_t first(input ways_t a);
    first = '0;
    for (int k = int'(WAYS) - 1; k >= 0; k--) if (a[k]) first = word_t'(k);
  endfunction

  // ---- States ----
  typedef enum logic [2:0] {
    INIT,                                         // empties all sets, one per cycle
    IDLE,
    PICK,                                         // the way is chosen, and memory is asked
    ASK,                                          // it has not taken the request
    FILL,                                         // the new line comes
    SWAP,                                         // it goes in. For CLEAN: a line is read
    POST,                                         // tags that were read before are not right any more
    SCAN                                          // CLEAN looks for lines that were written
  } line_e;
  typedef enum logic [2:0] {
    FREE, LOOK, DATA, DEVICE, ANSWER, DONE, CLEAN
  } side_e;
  typedef enum logic [1:0] {
    NONE, READ1, READ2, SEND                      // the RAMs are read, the bus is asked if it is free
  } old_e;
  line_e line_q;
  side_e side_q;
  old_e  old_state_q;

  // ---- The line that is fetched, or that CLEAN is at ----
  logic [TAG_W-1:0] tag_q;
  set_t             set_q;                        // also counts for INIT and CLEAN
  word_t            way_q;
  word_t            count_q;                      // words, of the new line or of the old one
  ways_t            same_q;                       // the way with the same PART bits
  ways_t            have_q;                       // words that stores have written, of the new line
  logic             whole_q;                      // they have written all of the new line: it is not fetched
  logic             hold_q;                       // they probably will soon: memory is not asked yet
  logic             collects;                     // stores for the new line are taken
  logic             enters;                       // all of it is written: it goes in with the next cycle
  logic             joins, joined_q;              // one is; one was in the last cycle: it is in w_at_q, w_data_q
  logic             all_used_q;
  word_t            hint_q;                       // when this word comes, the load that has asked may try again
  logic             cleans_q;                     // it is for CLEAN: no line comes
  logic             last_set, last_word, near, swaps;
  logic             tags_old;                     // the tags that are compared do not count
  logic             tags_move;                    // no store now: that, or the old line has been read
  logic             line_reads;                   // the old line is read
  assign last_set = &set_q;
  assign last_word = &count_q;
  assign near = ((line_q == FILL) && (32'(count_q) + 3 >= WAYS)) || (whole_q && (old_state_q == NONE));
  assign collects = (line_q inside {PICK, ASK}) && !whole_q && (hold_q || (old_state_q != NONE));
  assign swaps = (line_q == SWAP) && !cleans_q;
  assign tags_old = (line_q inside {INIT, SWAP, POST, SCAN});
  assign tags_move = tags_old || near;

  // ---- A store that was taken in the last cycle ----
  logic             w_q;
  ways_t            w_way_q;
  logic [AT_W-1:0]  w_at_q;
  logic [PART-1:0]  w_part_q;
  logic [7:0]       w_bytes_q;
  logic [63:0]      w_data_q;
  assign enters = (line_q == ASK) && whole_q && (old_state_q == NONE) && !w_q;

  // ---- Data RAMs ----
  logic [WAYS-1:0][63:0] fill_q, old_q, ram;      // one word for each RAM
  logic [AT_W-1:0]       head_at, walk_at, pre_at, guess_at;
  logic                  load_reads;              // else head or walker, or the next access of the head
  logic                  head_wants, walk_reads;
  ways_t                 w_ram;
  assign w_ram = turn(w_way_q, w_at_q[WORD_W-1:0]);
  for (genvar r = 0; r < int'(WAYS); r++) begin : g_ram
    logic [AT_W-1:0] line_at;
    assign line_at = {set_q, word_t'(r) ^ way_q};
    slop_ooo_dcache_ram #(.DEPTH(SETS * WAYS)) u_ram (
        .clk_i,
        .we_i    (swaps ? 8'hFF : (w_q && w_ram[r]) ? w_bytes_q : 8'h00),
        .waddr_i (swaps ? line_at : w_at_q),
        .wdata_i (swaps ? fill_q[r] : w_data_q),
        // That the head asks is known last.
        .raddr_i ((head_wants && !load_reads && !line_reads) ? head_at
                  : line_reads ? line_at : load_reads ? AT_W'({ask_i.bank, ask_i.offset[11:3]})
                  : walk_reads ? walk_at : head_pre_i ? pre_at : guess_at),
        .rdata_o (ram[r]));
  end

  // ---- Tags: one copy for loads in M1, two for everybody else ----
  // That the head goes is known late. So its tags are read in any case, and the others beside them.
  entry_t [WAYS-1:0] m1_tags, head_tags, side_tags, m2_tags_q, look_tags_q;
  ways_t             tag_we;
  logic [RESIDENT_W:0] tag_new;
  set_t              m1_set, head_set, side_set;
  assign tag_new = {line_q != INIT, tag_q[RESIDENT_W-1:0]};
  for (genvar k = 0; k < int'(WAYS); k++) begin : g_tag
    (* ram_style = "distributed" *) logic [RESIDENT_W:0] load_m [0:SETS-1];
    (* ram_style = "distributed" *) logic [RESIDENT_W:0] head_m [0:SETS-1];
    (* ram_style = "distributed" *) logic [RESIDENT_W:0] side_m [0:SETS-1];
    assign tag_we[k] = (line_q == INIT) || (swaps && (way_q == word_t'(k)));
    always_ff @(posedge clk_i)
      if (tag_we[k]) begin
        load_m[set_q] <= tag_new;
        head_m[set_q] <= tag_new;
        side_m[set_q] <= tag_new;
      end
    assign m1_tags[k] = expand_tag(load_m[m1_set]);
    assign head_tags[k] = expand_tag(head_m[head_set]);
    assign side_tags[k] = expand_tag(side_m[side_set]);
  end

  // ------------------------------------------------------------
  // Loads
  // ------------------------------------------------------------
  logic        m1_load_q, m2_load_q;
  logic        m1_lost_q, m2_lost_q;              // it has not read what it should
  logic [OFFSET_W-1:0] m1_offset_q, m2_offset_q;
  logic [2:0]  m1_funct3_q, m2_funct3_q;
  logic        m1_ones_q, m2_ones_q;
  logic             wrote_q;                      // w_q and the rest, one cycle ago
  ways_t            wrote_ram_q;
  logic [AT_W-1:0]  wrote_at_q;
  logic [PART-1:0]  wrote_part_q, m2_new_part_q;
  logic [7:0]       wrote_bytes_q, m1_bytes;
  logic [63:0]      wrote_data_q, m2_new_data_q;
  logic             m1_clash, m1_covers, m2_new_q;
  logic             m1_comes, m2_comes_q;         // its word has come, if it wants the line that comes
  word_t            come_at;                      // the RAM where it will be
  logic [63:0]      come_word;
  logic [WAYS-1:0][PART-1:0] m2_part_q;           // by RAM, not by way
  ways_t       m2_there_q;
  ways_t       m1_there;
  logic [WAYS-1:0][PART-1:0] m1_part;
  assign m1_set = m1_offset_q[3+WORD_W+:SET_W];
  assign m1_clash = wrote_q && (wrote_at_q == m1_offset_q[3+:AT_W]);
  assign m1_covers = (m1_bytes & ~wrote_bytes_q) == '0;
  // Its bits that pick the way must not be those of a line that is still in the set.
  assign m1_comes = ((line_q == FILL) ? count_q > m1_offset_q[3+:WORD_W] : swaps) && (same_q == '0) &&
                    (m1_set == set_q);
  assign come_at = m1_offset_q[3+:WORD_W] ^ way_q;
  assign come_word = fill_q[come_at];
  always_comb begin
    unique case (m1_funct3_q[1:0])
      2'd0: m1_bytes = 8'h01;
      2'd1: m1_bytes = 8'h03;
      2'd2: m1_bytes = 8'h0f;
      2'd3: m1_bytes = 8'hff;
    endcase
    m1_bytes <<= m1_offset_q[2:0];
    m1_there = '0;
    m1_part = '0;
    for (int i = 0; i < int'(WAYS); i++)
      for (int r = 0; r < int'(WAYS); r++)
        if (m1_offset_q[3+:WORD_W] == word_t'(i)) begin
          m1_there[r] |= m1_tags[r^i].valid;
          m1_part[r]  |= m1_tags[r^i].tag[PART-1:0];
        end
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      m1_load_q <= 1'b0;
      m2_load_q <= 1'b0;
      wrote_q   <= 1'b0;
    end else begin
      m1_load_q <= ask_i.valid;
      m2_load_q <= m1_load_q;
      wrote_q   <= w_q;
    end
  always_ff @(posedge clk_i) begin
    m1_lost_q   <= line_reads || !load_reads;
    m1_offset_q <= OFFSET_W'({ask_i.bank, ask_i.offset});
    m1_funct3_q <= ask_i.funct3;
    m1_ones_q   <= ask_i.ones;
    wrote_ram_q   <= w_ram;
    wrote_at_q    <= w_at_q;
    wrote_part_q  <= w_part_q;
    wrote_bytes_q <= w_bytes_q;
    wrote_data_q  <= w_data_q;
    m2_new_q      <= m1_clash || m1_comes;
    m2_comes_q    <= !m1_clash && m1_comes;
    m2_new_part_q <= m1_clash ? wrote_part_q : tag_q[PART-1:0];
    m2_new_data_q <= m1_clash ? wrote_data_q : come_word;
    // In POST the tags are those of the new line, and it has read the old one.
    m2_lost_q   <= m1_lost_q || (line_q == INIT) || ((line_q == POST) && (m1_set == set_q)) ||
                   (m1_clash && !m1_covers);
    m2_offset_q <= m1_offset_q;
    m2_funct3_q <= m1_funct3_q;
    m2_ones_q   <= m1_ones_q;
    m2_tags_q   <= m1_tags;
    m2_there_q  <= m1_there & ~({WAYS{m1_clash}} & wrote_ram_q);
    m2_part_q   <= m1_part;
  end

  addr_t       m2_addr;
  ways_t       m2_match, m2_same, pick, side_pick_q;
  logic        m2_hit, m2_line, pick_new, again_q, own_q;
  logic        can_miss;                          // a line can be asked for in this cycle
  logic [63:0] picked, word;
  assign m2_addr = {page_i.page, m2_offset_q[11:3]};
  // The low nine bits are identical by construction. Only PA[13:12]
  // can differ, and only when the sets extend beyond the page offset.
  wire wrong_bank = (m2_offset_q[3+:AT_W] != {m2_addr.set, m2_addr.word});
  // A tag may start in the page offset. The low ten page bits suffice
  // for PART <= 8 at any supported geometry. A wider key or a standalone
  // cache without M1 keys retains the M2 comparison.
  localparam bit PREPICK = EARLY_PICK && (PART <= 8);
  logic [WAYS:0] match_early;
  if (PREPICK) begin : g_pick
    logic [PART-1:0] direct, tlb, forwarding;
    ways_t hit_direct, hit_tlb;
    logic [WAYS:0] direct_q, tlb_q;
    logic use_direct_q;
    assign direct = PART'({keys_i.direct, m1_offset_q[11:3]} >> AT_W);
    assign tlb = PART'({keys_i.tlb, m1_offset_q[11:3]} >> AT_W);
    assign forwarding = m1_clash ? wrote_part_q : tag_q[PART-1:0];
    for (genvar k = 0; k < int'(WAYS); k++) begin : g_way
      assign hit_direct[k] = m1_part[k] == direct;
      assign hit_tlb[k] = m1_part[k] == tlb;
    end
    // Compare the tags in RAM order, in parallel. Keep the choice
    // of page off both paths until M2. The extra bit is the forwarded word.
    always_ff @(posedge clk_i) begin
      direct_q <= {forwarding == direct, hit_direct};
      tlb_q <= {forwarding == tlb, hit_tlb};
      use_direct_q <= keys_i.use_direct;
    end
    assign match_early = use_direct_q ? direct_q : tlb_q;
  end else begin : g_late
    assign match_early = '0;
  end
  assign pick_new = PREPICK ? m2_new_q && match_early[WAYS]
                            : m2_new_q && !(|(m2_new_part_q ^ m2_addr.tag[PART-1:0]));
  always_comb begin
    picked = {64{pick_new}} & m2_new_data_q;
    for (int k = 0; k < int'(WAYS); k++) begin
      m2_match[k] = m2_tags_q[k].valid && !(|(m2_tags_q[k].tag ^ m2_addr.tag));
      m2_same[k] = m2_tags_q[k].valid && !(|(m2_tags_q[k].tag[PART-1:0] ^ m2_addr.tag[PART-1:0]));
      pick[k] = m2_there_q[k] && (PREPICK ? match_early[k] : !(|(m2_part_q[k] ^ m2_addr.tag[PART-1:0])));
      picked |= {64{pick[k]}} & ram[k];
    end
    m2_line = !(|(tag_q ^ m2_addr.tag));
    m2_hit = (|m2_match) || (m2_comes_q && m2_line);
    word = (page_i.other ? page_i.data : picked) >> {m2_offset_q[2:0], 3'b000};
    unique case (m2_funct3_q)
      3'b000:  tell_o.data = {{56{word[7]}}, word[7:0]};
      3'b001:  tell_o.data = {{48{word[15]}}, word[15:0]};
      3'b010:  tell_o.data = {{32{word[31]}}, word[31:0]};
      3'b100:  tell_o.data = {56'd0, word[7:0]};
      3'b101:  tell_o.data = {48'd0, word[15:0]};
      3'b110:  tell_o.data = {32'd0, word[31:0]};
      default: tell_o.data = word;
    endcase
    if (m2_ones_q) tell_o.data[63:32] = '1;
    tell_o.hit = m2_hit && !m2_lost_q && !wrong_bank;
    tell_o.again = again_q;
    // It asks for its line now, or that is the one on its way. If its word is there and only the
    // RAM was not read, it need not wait for the next word: then the other hint is for it.
    tell_o.comes = !wrong_bank && !m2_hit && (can_miss ? page_i.fetch
                               : (line_q inside {PICK, ASK, FILL}) && m2_line && (m2_addr.set == set_q));
    tell_o.again_own = own_q;
    tell_o.idle = line_q == IDLE;
  end

  // ------------------------------------------------------------
  // Head and walker, and the stores of the queue
  // ------------------------------------------------------------
  logic        walker_q, dropped_q;               // whose access it is; the walker does not want it any more
  logic [63:0] side_addr_q, side_wdata_q, side_rdata_q;
  logic [1:0]  side_op_q;
  logic [7:0]  side_bytes_q;
  logic        cached_q;
  logic        missed_q;                          // its line was not there: wait until the cache can fetch it, or has
  logic [1:0]  waits_q;                           // so many cycles for a cycle without a load in X
  logic        side_idle, side_free, side_wants, side_goes, head_goes;
  logic        apart_q;                           // a store was taken in the last cycle, not for the word that the head named then
  logic        walk_goes, walked_q;               // walk_reads, one cycle ago
  logic        put_may, put_looks;                // a store of the queue may be taken; it is compared with the tags
  // The head has said where it goes, and that was read in the last cycle:
  logic            ahead_q;                       // it said so, and no store of the queue looks at the tags now
  logic            ready_q;                       // the tags are for its word,
  logic            read_q;                        // and so is what the RAMs give in the next cycle
  logic            tried_q;                       // but that was not enough: now the long way
  logic [AT_W-1:0] ahead_at_q;
  logic            guess1_q;                      // the word of head_then_addr_i was read in the last cycle,
  logic            guess2_q;                      // or one before, and the head has said that it comes for it
  logic [AT_W-1:0] guess_at_q;
  logic            head_asks, tries, quick, at_once, stale;
  logic            asked_q;                       // the head has asked in the last cycle,
  logic            then_q;                        // or said where it may go
  logic            early_q;                       // head_early_i or walk_guess_i of the access in side_q
  assign head_asks = head_req_i && !walk_lock_i;
  // A load whose word was not read ahead goes the long way at once.
  assign tries = ready_q && !tried_q && ((head_op_i != DOP_LOAD) || read_q || guess2_q);
  logic [63:0] side_addr;
  logic [1:0]  side_op;
  assign walk_goes = walk_req_i && walk_ok_i && walk_allow_i && (walk_lock_i || (!head_req_i && !put_i.valid));
  assign side_addr = walk_goes ? walk_addr_i : head_addr_i;
  assign side_op = !walk_goes ? head_op_i : walk_we_i ? DOP_STORE : DOP_LOAD;
  assign head_at = head_addr_i[3+:AT_W];
  assign walk_at = walk_addr_i[3+:AT_W];
  // The head supplies only an offset ahead of translation. Speculate on
  // bank zero. quick_slot requires an exact match with the physical word.
  assign pre_at = AT_W'(head_pre_addr_i);
  assign guess_at = AT_W'(head_then_addr_i);
  // Not in the cycle of a write: the RAMs would give the old word. The head has said one cycle
  // ago where it goes, so it may be known that the write is for another one.
  assign side_idle = (side_q == FREE) && !(missed_q && (line_q != IDLE));
  assign side_free = side_idle && !w_q;
  // An SC's request waits for the reservation check. Decide whether the port
  // and the load RAMs are free in parallel with that check.
  wire head_slot = side_idle && !(w_q && !apart_q) && !walk_lock_i && !tries;
  assign head_wants = head_req_i && head_slot;
  assign side_wants = head_wants || (side_free && walk_goes);
  assign load_reads = ask_i.valid && (waits_q != '1);
  assign side_goes = side_wants && ((side_op != DOP_LOAD) || !load_reads);
  // Tags and RAMs are read for the walker as soon as it might go: the PMP and the request of the
  // head are late. If it does not go, nothing was read ahead for the head or the next store.
  assign walk_reads = side_free && walk_req_i && (walk_lock_i || !put_i.valid);
  (* keep = "true" *) wire head_can_go = head_slot && ((head_op_i != DOP_LOAD) || !load_reads);
  assign head_goes = head_req_i && head_can_go;

  // The tags that are compared in the next cycle, or that of the line that goes.
  assign head_set = (near || cleans_q) ? set_q : head_at[WORD_W+:SET_W];
  assign side_set = walk_reads ? walk_at[WORD_W+:SET_W]
                  : head_pre_i ? pre_at[WORD_W+:SET_W]
                  : head_then_i ? guess_at[WORD_W+:SET_W]
                  : (put_i.valid && (!put_may || tags_old)) ? put_i.addr[3+WORD_W+:SET_W] : next_i[3+WORD_W+:SET_W];
  // Keep the late request at the last gate of the enable for all ways.
  (* keep = "true" *) wire advance_tags = !put_looks || put_ready_o || head_pre_i || head_then_i;
  (* max_fanout = 48 *) wire read_tags = advance_tags || (head_req_i && head_can_go);
  always_ff @(posedge clk_i)
    if (read_tags)
      look_tags_q <= (near || cleans_q || head_goes) ? head_tags : side_tags;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      ahead_q <= 1'b0;
      apart_q <= 1'b0;
      asked_q <= 1'b0;
      then_q  <= 1'b0;
      walked_q <= 1'b0;
      ready_q <= 1'b0;
      tried_q <= 1'b0;
      guess1_q <= 1'b0;
      guess2_q <= 1'b0;
    end else begin
      guess1_q <= head_then_i && !head_pre_i && !head_wants && !walk_reads && !load_reads && !tags_move && !w_q;
      guess2_q <= guess1_q && !w_q && head_pre_i && (pre_at == guess_at_q);
      ahead_q <= head_pre_i;
      apart_q <= head_pre_i && put_may && (head_pre_addr_i[3+:PRE_W] != put_i.addr[3+:PRE_W]);
      asked_q <= head_req_i;
      then_q  <= head_then_i;
      walked_q <= walk_reads;
      ready_q <= head_pre_i && !head_goes && !walk_reads;
      tried_q <= (side_q == FREE) && head_asks && !side_goes && !quick;
    end
  always_ff @(posedge clk_i) begin
    ahead_at_q <= pre_at;
    guess_at_q <= guess_at;
    read_q <= !line_reads && !load_reads && !head_wants && !walk_reads;
  end

  addr_t look;
  ways_t look_match, look_same;
  ways_t put_match, side_match;
  ways_t head_match;                              // for the quick answers: where the head goes, without a choice
  logic  look_hit, put_hits, side_looks, side_hits;
  // The tags of the next word are compared with those of the last one: only the same page.
  assign look = ((side_q == LOOK) || guess1_q) ? side_addr_q[55:3] : ahead_q ? head_addr_i[55:3] : put_i.addr;
  // Compare in parallel. Choosing the address before the full tag compare
  // put the side state in front of all ways on the store queue's enable.
  always_comb
    for (int k = 0; k < int'(WAYS); k++) begin
      head_match[k] = look_tags_q[k].valid && !(|(look_tags_q[k].tag ^ head_addr_i[55-:TAG_W]));
      put_match[k] = look_tags_q[k].valid && !(|(look_tags_q[k].tag ^ put_i.addr[55-:TAG_W]));
      side_match[k] = look_tags_q[k].valid && !(|(look_tags_q[k].tag ^ side_addr_q[55-:TAG_W]));
      look_same[k] = look_tags_q[k].valid && !(|(look_tags_q[k].tag[PART-1:0] ^ look.tag[PART-1:0]));
    end
  assign look_match = ((side_q == LOOK) || guess1_q) ? side_match : ahead_q ? head_match : put_match;
  assign look_hit = ((side_q == LOOK) || guess1_q) ? (|side_match) : ahead_q ? (|head_match) : (|put_match);
  // A store of the queue waits while the head is at work, so also between the two halves of an
  // AMO. In the first cycle of a request it may still go, if the tags are its own.
  assign put_may = put_i.valid && !walked_q && (side_q == FREE) && !walk_lock_i && !ahead_q && !then_q && !asked_q;
  assign put_looks = put_may && !tags_move;
  assign side_looks = (side_q == LOOK) && cached_q && !tags_move;
  // put_looks implies FREE and !ahead_q. Only guess1_q can still select
  // the side address in the expression for look.
  assign put_hits = put_looks && (guess1_q ? (|side_match) : (|put_match));
  // Whole words only: they need no word of memory.
  assign joins = collects && put_may && (&put_i.bytes) &&
                 !(|(put_i.addr[55:3+WORD_W] ^ {tag_q, set_q}));
  assign put_ready_o = put_hits || joins;
  assign side_hits = side_looks && (|side_match);
  // Only lines have tags, so what hits is no device. A load must not have read the RAMs
  // before the last store was in them.
  assign stale = (w_q && (w_at_q == ahead_at_q)) || (wrote_q && (wrote_at_q == ahead_at_q));
  wire quick_slot = (side_q == FREE) && !walk_lock_i && tries && !tags_move &&
                    (head_addr_i[3+:AT_W] == ahead_at_q);
  wire answer_now = (head_op_i == DOP_STORE) || at_once;
  assign quick = head_req_i && quick_slot && (|head_match) &&
                 (answer_now || ((head_op_i == DOP_LOAD) && read_q && !stale));
  // The way that was found one cycle ago has to be the right one now. No line has gone in
  // since the word was read, and no store.
  assign at_once = (head_op_i == DOP_LOAD) && guess2_q && ((head_match & w_way_q) != '0);

  logic device_goes, clean_done;                  // the bus takes the access to a device; nothing is left to clean
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      side_q    <= FREE;
      missed_q  <= 1'b0;
      waits_q   <= '0;
      dropped_q <= 1'b0;
      w_q       <= 1'b0;
    end else begin
      waits_q <= (side_wants && !side_goes) ? waits_q + 2'd1 : '0;
      w_q     <= put_hits || (side_hits && (side_op_q == DOP_STORE)) || (quick && (head_op_i == DOP_STORE));
      dropped_q <= walk_drop_i || ((side_q != FREE) && dropped_q);
      unique case (side_q)
        FREE: if (quick) begin
          if ((head_op_i == DOP_LOAD) && !at_once) side_q <= DATA;
          missed_q <= 1'b0;
        end else if (side_goes) begin
          side_q   <= (side_op == DOP_CLEAN) ? CLEAN : LOOK;
          missed_q <= 1'b0;
        end
        LOOK: begin
          side_q   <= !cached_q ? (early_q ? FREE : DEVICE)
                    : !side_hits ? FREE : (side_op_q == DOP_STORE) ? DONE : DATA;
          missed_q <= side_looks && !(|side_match);
        end
        DATA:    side_q <= walker_q ? DONE : FREE;
        DEVICE:  if (device_goes) side_q <= ANSWER;
        ANSWER:  if (bus_rsp_valid_i) side_q <= DONE;
        CLEAN:   if (clean_done) side_q <= DONE;
        default: side_q <= FREE;                  // DONE
      endcase
    end
  logic [63:0] side_word;
  always_comb begin
    side_word = '0;
    for (int r = 0; r < int'(WAYS); r++) side_word |= {64{side_pick_q[r]}} & ram[r];
  end
  always_ff @(posedge clk_i) begin
    // It stays when nobody asks: a vector load goes on in the page of its last request.
    if ((side_q == FREE) && (head_req_i || walk_goes)) side_addr_q <= side_addr;
    if (side_q == FREE) begin
      walker_q     <= walk_goes;
      early_q      <= walk_goes ? walk_guess_i : head_early_i;
      side_op_q    <= side_op;
      side_bytes_q <= walk_goes ? 8'hFF : head_bytes_i;
      side_wdata_q <= walk_goes ? walk_data_i : head_data_i;
      // That the head asks is known late: both answers are there by then. If it does not, or may
      // not now, only the walker can go.
      cached_q     <= (head_req_i && !walk_lock_i)
                    ? pma_cacheable(head_addr_i, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE)
                    : pma_cacheable(walk_addr_i, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE);
    end
    side_pick_q <= turn(look_match, guess1_q ? guess_at_q[WORD_W-1:0] : look.word);
    if (side_q == DATA) side_rdata_q <= side_word;
    else if (side_q == ANSWER) side_rdata_q <= bus_rsp_rdata_i;
    w_way_q   <= look_match;
    w_at_q    <= {look.set, look.word};
    w_part_q  <= look.tag[PART-1:0];
    w_bytes_q <= (side_q == LOOK) ? side_bytes_q : ahead_q ? head_bytes_i : put_i.bytes;
    w_data_q  <= (side_q == LOOK) ? side_wdata_q : ahead_q ? head_data_i : put_i.data;
  end
  // A load that needs the DATA cycle cannot contribute to this reply.
  // The reservation check is late. Stores can hit any way. A load
  // can answer at once only on the way that was read ahead.
  (* keep = "true" *) wire [WAYS-1:0] reply_ways = {WAYS{quick_slot && (head_op_i == DOP_STORE)}} |
      (w_way_q & {WAYS{quick_slot && (head_op_i == DOP_LOAD) && guess2_q}});
  (* keep = "true" *) wire now_ready = |(reply_ways & head_match);
  (* keep = "true" *) wire later_reply = (side_q inside {DATA, DONE}) && !walker_q;
  assign head_rsp_o = later_reply || (head_req_i && now_ready);
  // A walk that the PMP forbids is answered at once, but not in a cycle in which the
  // head asks: with FPGA_TIMING every answer to the walker takes the data translation
  // away for a cycle, and the head would give up a request that is already taken.
  // Capture the walker's reply on the same edge that enters DONE. This
  // takes the side-state decode off the TLB enables. Only the head can
  // CLEAN. A walk ends on a cached store hit, in DATA, or on a bus reply.
  // Sample a drop through that edge, never from the reply cycle itself.
  wire walk_live = walker_q && !dropped_q && !walk_drop_i;
  // Compute eligibility in parallel with the tag comparison.
  (* keep = "true" *) wire walk_store = walk_live && (side_op_q == DOP_STORE);
  wire walk_answer = walk_live && ((side_q == DATA) || ((side_q == ANSWER) && bus_rsp_valid_i));
  (* keep = "true" *) logic walk_reply;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) walk_reply <= 1'b0;
    else walk_reply <= walk_answer || (walk_store && side_hits);
  // A grant in FREE always has walk_ok_i && !walk_allow_i. Exclude it
  // from TLB fills here so the late head request cannot gate the TLB.
  // In the FPGA core the walker holds its request until reply or drop.
  // walk_goes checked the PMP at launch. Its matching entry cannot be
  // replaced while in use, and a PMP write drops the walk. Keep this
  // second lookup off the TLB enables (tb/formal/fv_ooo_walk.sv).
  assign walk_allowed_o = walk_reply && (WALK_PMP_STABLE || !walk_ok_i || walk_allow_i);
  assign walk_grant_o = walk_reply ||
                        ((side_q == FREE) && walk_req_i && walk_ok_i && !walk_allow_i &&
                         (walk_lock_i || !head_req_i));
  assign walk_later_o = (side_q == LOOK) && walker_q && !dropped_q && early_q && !cached_q;
  assign side_data_o = (side_q == DONE) ? side_rdata_q : side_word;
  // Only the head needs the live word in DATA. The walker always reads in
  // DONE (the grant in FREE is a PMP denial). Keep the RAM way selection
  // off the path through PTE checks to the TLB write enables.
  assign walk_rdata_o = side_rdata_q;

  // For the counters. Two loads in one cycle, one of them of head or walker, are one.
  assign load_o = (tell_o.hit && page_i.ok && !page_i.other) || (side_q == DATA) || (quick && at_once) ||
                  ((side_q == ANSWER) && bus_rsp_valid_i && (side_op_q == DOP_LOAD));
  assign store_o = put_ready_o || ((side_op_q == DOP_STORE) && (side_hits || device_goes)) ||
                   (quick && (head_op_i == DOP_STORE));
  assign store_addr_o = (side_q != FREE) ? side_addr_q : ahead_q ? head_addr_i : {8'd0, put_i.addr, 3'b000};
  assign store_bytes_o = (side_q != FREE) ? side_bytes_q : ahead_q ? head_bytes_i : put_i.bytes;
  assign store_data_o = (side_q != FREE) ? side_wdata_q : ahead_q ? head_data_i : put_i.data;

  // ------------------------------------------------------------
  // Lines
  // ------------------------------------------------------------
  // Written and used bits: one per line, in LUT RAM. A write of a store and a line
  // that goes in are never in the same cycle. A used bit is only a hint: if a load and
  // a store hit in the same cycle, the store does not set it.
  ways_t written, used;                           // of set_q
  logic  seen_q, touch_q;                         // a load has hit; a store, the head or the walker has
  ways_t seen_way_q, used_we;
  set_t  seen_set_q, used_set;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      seen_q  <= 1'b0;
      touch_q <= 1'b0;
    end else begin
      seen_q  <= tell_o.hit && page_i.ok && !page_i.other;
      touch_q <= put_ready_o || side_hits || quick;
    end
  always_ff @(posedge clk_i) begin
    seen_way_q <= m2_match;
    seen_set_q <= m2_addr.set;
  end
  assign line_reads = (near && !w_q && (old_state_q == NONE) && written[way_q]) || ((line_q == SWAP) && cleans_q);
  assign used_set = ((line_q == INIT) || swaps) ? set_q : seen_q ? seen_set_q : w_at_q[WORD_W+:SET_W];
  for (genvar k = 0; k < int'(WAYS); k++) begin : g_bits
    (* ram_style = "distributed" *) logic written_m [0:SETS-1];
    (* ram_style = "distributed" *) logic used_m [0:SETS-1];
    assign used_we[k] = (line_q == INIT) ? 1'b1
                      : swaps ? all_used_q || (way_q == word_t'(k))
                      : seen_q ? seen_way_q[k] : touch_q && w_way_q[k];
    always_ff @(posedge clk_i) begin
      if (w_q ? w_way_q[k] : (line_q == INIT) || ((line_q == SWAP) && (way_q == word_t'(k))))
        written_m[w_q ? w_at_q[WORD_W+:SET_W] : set_q] <= w_q || (swaps && (have_q != '0));
      if (used_we[k]) used_m[used_set] <= (line_q != INIT) && (!swaps || (way_q == word_t'(k)));
    end
    assign written[k] = written_m[set_q];
    assign used[k] = used_m[set_q];
  end

  // Who gets the next line. A device or CLEAN must not wait behind ever more of them.
  logic  load_misses, miss;
  logic  bus_takes, line_goes;                    // the bus takes a word or a request; that for line_q
  /* verilator lint_off UNUSEDSIGNAL */           // not the word
  addr_t miss_addr;
  /* verilator lint_on UNUSEDSIGNAL */
  assign can_miss = (line_q == IDLE) && !(side_q inside {DEVICE, ANSWER, CLEAN});
  assign load_misses = page_i.fetch && !wrong_bank && !m2_hit;
  assign miss = can_miss && (load_misses || ((put_looks || side_looks) && !look_hit));
  assign miss_addr = load_misses ? m2_addr : look;
  wire start_clean = (side_q == CLEAN) && (old_state_q == NONE);
  wire last_fill = bus_rsp_valid_i && last_word;
  wire last_send = bus_takes && last_word;
  assign clean_done = (line_q == SCAN) && (old_state_q == NONE) && (written == '0) && last_set;

  // Stores for the line that is missing.
  ways_t      have, joining;
  logic       start_wait, keep_wait;
  assign have = (line_q == PICK) ? '0 : have_q;
  assign joining = ways_t'(1) << put_i.addr[3+:WORD_W];

`ifdef SLOP_DCACHE_COPY
  // A copy writes every word offset again and again, with loads in between.
  // Allow eight cycles between words and back off after failed predictions.
  logic [2:0] idle_q;
  ways_t      row, row_q;                         // what stores have written since the last first word of a line
  logic       candidate, next_q;                  // a first word after stores to every offset
  logic [4:0] skip_q, penalty_q;                  // candidates to skip now and after the next failed wait
  logic       held_q;                             // this line started with a wait
  logic [5:0] time_q, took_q;                     // cycles for this step of the line; the last one from memory took so many
  assign row = !((w_q || joined_q) && (&w_bytes_q)) ? row_q
             : (w_at_q[WORD_W-1:0] == '0) ? ways_t'(1) : row_q | (ways_t'(1) << w_at_q[WORD_W-1:0]);
  assign candidate = (line_q == IDLE) && put_looks && (&put_i.bytes) && (put_i.addr[3+:WORD_W] == '0) &&
                     (&row) && !load_misses;
  assign start_wait = candidate && (skip_q == '0);
  assign keep_wait = time_q < took_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      row_q    <= '0;
      next_q   <= 1'b0;
      skip_q   <= '0;
      penalty_q <= '0;
      took_q   <= '1;
      held_q   <= 1'b0;
    end else begin
      row_q    <= row;
      next_q   <= candidate;
      if (line_q == PICK) begin
        held_q <= hold_q;
        if (next_q && !hold_q) skip_q <= skip_q - 5'd1;
      end else if (held_q && (line_q inside {FILL, SWAP})) begin
        held_q <= 1'b0;
        // Skip 0, 1, 3, ... up to 31 candidates on repeated failures.
        // One success halves the penalty: a single fast line can be a fluke.
        if (line_q == SWAP) penalty_q <= penalty_q >> 1;
        else begin
          skip_q    <= penalty_q;
          penalty_q <= {penalty_q[3:0], 1'b1};
        end
      end
      if ((line_q == FILL) && bus_rsp_valid_i && last_word) took_q <= time_q;
    end
  always_ff @(posedge clk_i)
    time_q <= ((line_q == IDLE) || line_goes) ? '0 : (time_q == '1) ? time_q : time_q + 6'd1;
`else
  // Between misses have_q doubles as the record of full-word stores since word zero.
  logic [1:0] idle_q;
  assign start_wait = (line_q == IDLE) && put_looks && (&put_i.bytes) && (&have_q) && !load_misses;
  assign keep_wait = !load_misses;
`endif

  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      have_q   <= '0;
      whole_q  <= 1'b0;
      hold_q   <= 1'b0;
      joined_q <= 1'b0;
    end else begin
      joined_q <= joins;
      if (line_q inside {PICK, ASK}) begin
        have_q  <= have | ({WAYS{joins}} & joining);
        whole_q <= whole_q || (joins && (&(have | joining)));
        hold_q  <= hold_q && keep_wait && !missed_q && (joins || (!put_may && (idle_q != '1)));
      end else begin
`ifndef SLOP_DCACHE_COPY
        if ((line_q == IDLE) && put_hits && (&put_i.bytes))
          have_q <= (put_i.addr[3+:WORD_W] == '0) ? joining : have_q | joining;
`endif
        whole_q <= 1'b0;
        hold_q  <= start_wait;
      end
    end
  always_ff @(posedge clk_i) idle_q <= (joins || (line_q == IDLE)) ? '0 : idle_q + 1'b1;

  ways_t choice;
  word_t fill_at;                                 // the RAM of the next word
  assign fill_at = count_q ^ way_q;
  assign choice = (same_q != '0) ? same_q : ~used;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      line_q   <= INIT;
      set_q    <= '0;
      cleans_q <= 1'b0;
      miss_o   <= 1'b0;
    end else begin
      miss_o <= miss;
      unique case (line_q)
        INIT: begin
          set_q <= set_q + 1'b1;
          if (last_set) line_q <= POST;
        end
        IDLE: begin
          set_q <= (side_q == CLEAN) ? '0 : miss_addr.set;
          if (miss) line_q <= PICK;
          else if (start_clean) begin
            line_q   <= SCAN;
            cleans_q <= 1'b1;
          end
        end
        PICK, ASK: line_q <= line_goes ? FILL : enters ? SWAP : ASK;
        FILL: if (last_fill) line_q <= SWAP;
        SWAP: line_q <= POST;
        POST: line_q <= cleans_q ? SCAN : IDLE;
        SCAN: if (old_state_q == NONE) begin
          if (written != '0) line_q <= SWAP;
          else begin
            set_q <= set_q + 1'b1;
            if (last_set) begin
              line_q   <= IDLE;
              cleans_q <= 1'b0;
            end
          end
        end
      endcase
    end
  always_ff @(posedge clk_i) begin
    if (line_q == IDLE) begin
      hint_q  <= !load_misses ? '1 : (32'(m2_addr.word) > 4) ? m2_addr.word - word_t'(4) : '0;
      tag_q   <= miss_addr.tag;
      same_q  <= load_misses ? m2_same : look_same;
    end
    if (line_q == PICK) begin
      way_q      <= first(choice);
      all_used_q <= (same_q == '0) && (used == '1);
    end else if (line_q == SCAN) begin
      way_q <= first(written);
    end
    for (int r = 0; r < int'(WAYS); r++)
      if ((line_q == FILL) ? (fill_at == word_t'(r)) && !have_q[count_q]
                           : joined_q && ((w_at_q[WORD_W-1:0] ^ way_q) == word_t'(r)))
        fill_q[r] <= (line_q == FILL) ? bus_rsp_rdata_i : w_data_q;
  end

  // ---- The old line ----
  logic [TAG_W-1:0] old_tag_q;
  set_t             old_set_q;
  word_t            old_way_q, next_bank;
  logic             send_beat;
  assign next_bank = (count_q + 1'b1) ^ old_way_q;
  logic [TAG_W-1:0] old_tag;
  logic [63:0]      old_word_q;
  always_comb begin
    old_tag = '0;
    for (int k = 0; k < int'(WAYS); k++)
      if (way_q == word_t'(k)) old_tag |= look_tags_q[k].tag;
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      old_state_q <= NONE;
      count_q     <= '0;
    end else begin
      if (((line_q == FILL) && bus_rsp_valid_i) || ((old_state_q == SEND) && bus_takes))  // never both
        count_q <= count_q + 1'b1;                // back to 0 behind the last one
      unique case (old_state_q)
        READ1:   old_state_q <= READ2;
        READ2:   old_state_q <= SEND;
        SEND:    if (last_send) old_state_q <= NONE;
        default: if (line_reads) old_state_q <= READ1;
      endcase
    end
  always_ff @(posedge clk_i) begin
    if (old_state_q == READ1) begin
      old_tag_q <= old_tag;
      old_set_q <= set_q;
      old_way_q <= way_q;
    end
    if (old_state_q == READ2) old_q <= ram;
    // Select the first word while capturing the line. count_q can still
    // belong to a refill here. Advance only on an accepted write, so the
    // bus sees a registered word even if it stalls between beats.
    if (old_state_q == READ2) old_word_q <= ram[old_way_q];
    else if (send_beat) old_word_q <= old_q[next_bank];
  end

  // ---- Memory bus ----
  // Decode the request on the edge that enters each state. The arbiter
  // needs valid before it can select a write and return ready through
  // the L2 bypass. Keep the hold and whole-line decisions in parallel.
  (* keep = "true" *) logic bus_idle_q, bus_device_q, bus_line_q, bus_send_q;
  wire idle_d = ((line_q == IDLE) && !miss && !start_clean) ||
                ((line_q == POST) && !cleans_q) || clean_done;
  wire device_d = ((side_q == LOOK) && !cached_q && !early_q) ||
                  ((side_q == DEVICE) && !device_goes);
  wire send_d = (old_state_q == READ2) || ((old_state_q == SEND) && !last_send);
  // SEND may wait behind a stalled refill. Only NONE can start a new one.
  wire fill_stays = (line_q == FILL) && !last_fill;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      bus_idle_q   <= 1'b0;
      bus_device_q <= 1'b0;
      bus_line_q   <= 1'b0;
      bus_send_q   <= 1'b0;
    end else begin
      bus_idle_q   <= idle_d;
      bus_device_q <= idle_d && device_d;
      bus_line_q   <= miss || ((line_q inside {PICK, ASK}) && !line_goes && !enters);
      bus_send_q   <= send_d && !fill_stays;
    end
  assign bus_takes = bus_req_valid_o && bus_req_ready_i;
  assign send_beat = bus_send_q && bus_req_ready_i;
  assign line_goes = bus_takes && (old_state_q == NONE);  // used only if line_q asks
  assign device_goes = bus_req_ready_i && (old_state_q == NONE) && bus_device_q;
  always_comb begin
    bus_req_valid_o = bus_send_q || ((old_state_q == NONE) &&
                       (bus_device_q || (bus_line_q && !hold_q && !whole_q)));
    bus_req_wdata_o = old_word_q;  // to read, it means nothing
    bus_req_be_o = 8'hFF;
    bus_req_last_o = 1'b1;
    if (old_state_q == SEND) begin
      bus_req_addr_o = {8'd0, old_tag_q, old_set_q, count_q, 3'b000};
      bus_req_write_o = 1'b1;
      bus_req_len_o = 8'(WAYS - 1);
      bus_req_last_o = last_word;
    end else if (bus_idle_q) begin
      bus_req_addr_o = side_addr_q;
      bus_req_write_o = side_op_q == DOP_STORE;
      bus_req_len_o = 8'd0;
      bus_req_wdata_o = side_wdata_q;
      bus_req_be_o = side_bytes_q;
    end else begin
      bus_req_addr_o = {8'd0, tag_q, set_q, word_t'(0), 3'b000};
      bus_req_write_o = 1'b0;
      bus_req_len_o = 8'(WAYS - 1);
    end
  end

  // ---- Loads may try again ----
  // While a line comes those that wait for it hear of it three times (own_q): with hint_q,
  // then so early that a load that starts then is in X in the cycle after SWAP, if the last
  // words come without a gap, and with the last word. The others hear of it twice (again_q):
  // one word earlier, so that such a load is in M2 when the next line can be asked for, and with
  // the last word. The load pipe counts only that again_q becomes 1, so two events in a row
  // make two pulses.
  logic happens, owed_q;
  assign happens = enters || put_ready_o ||
                   ((line_q == FILL) && bus_rsp_valid_i &&
                    (last_word || (32'(count_q) + 4 == WAYS))) ||
                   (m2_load_q && (m2_lost_q || (page_i.ok && !page_i.other && wrong_bank)));
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      again_q <= 1'b0;
      owed_q  <= 1'b0;
      own_q   <= 1'b0;
    end else begin
      again_q <= (happens || owed_q) && !again_q;
      owed_q  <= (happens || owed_q) && again_q;
      own_q   <= enters || ((line_q == FILL) && bus_rsp_valid_i &&
                            (last_word || (32'(count_q) + 3 == WAYS) || ((count_q == hint_q) && (same_q == '0))));
    end

`ifndef SYNTHESIS
  // What this block promises (docs/VERIFICATION.md) and what it relies on.
  logic  chk_live_q, chk_old_q;                   // memory has a part of an old line
  ways_t chk_same;                                // ways with the PART bits of the line that goes in
  logic [8:0] chk_put_q;                          // which word the store in w_q is for, if it came from the queue
  initial chk_live_q = 1'b0;
  for (genvar k = 0; k < int'(WAYS); k++) begin : g_check
    always @(posedge clk_i)
      if (chk_live_q && put_looks && (look_tags_q[k] != expand_tag(g_tag[k].side_m[look.set])))
        $error("slop_ooo_dcache: a store is compared with the tags of another set");
  end
  always_comb
    for (int k = 0; k < int'(WAYS); k++)
      chk_same[k] = look_tags_q[k].valid && (look_tags_q[k].tag[PART-1:0] == tag_q[PART-1:0]) &&
                    (word_t'(k) != way_q);
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      chk_live_q <= 1'b1;
      chk_old_q  <= 1'b0;
    end else if (chk_live_q) begin
      chk_put_q <= put_i.addr[11:3];
      if (bus_takes && bus_req_write_o && (bus_req_len_o != 0)) chk_old_q <= !bus_req_last_o;
      if ((bus_idle_q != (line_q == IDLE)) ||
          (bus_device_q != ((line_q == IDLE) && (side_q == DEVICE))) ||
          (bus_line_q != (line_q inside {PICK, ASK})) ||
          (bus_send_q != ((old_state_q == SEND) && (line_q != FILL))))
        $error("slop_ooo_dcache: registered request differs from the bus state");
      if (swaps && (chk_same != '0))
        $error("slop_ooo_dcache: two lines of a set with the same bits that pick the way");
      if (swaps && (TAG_W'(tag_q[RESIDENT_W-1:0]) != tag_q))
        $error("slop_ooo_dcache: a cache fill would discard physical address bits");
      if (m2_load_q && !m2_lost_q && !$onehot0({pick, pick_new}))
        $error("slop_ooo_dcache: two ways for one load");
      if (swaps && (w_q || put_ready_o || side_hits || quick))
        $error("slop_ooo_dcache: a store and a line go in at once");
      if (swaps && written[way_q] && (old_state_q == NONE))
        $error("slop_ooo_dcache: a written line is lost");
      if ((line_q == POST) && (old_state_q == READ1) && !cleans_q)
        $error("slop_ooo_dcache: the old line is read when the new one is in");
      if (miss && load_misses && !(m2_load_q && page_i.ok))
        $error("slop_ooo_dcache: a line for a load that is not there or has no page");
      if (put_ready_o && (walk_lock_i || ((side_q != FREE) && !dropped_q)))
        $error("slop_ooo_dcache: a store between the two halves of another access");
      if (chk_old_q && bus_req_valid_o && !(bus_req_write_o && (bus_req_len_o != 0)))
        $error("slop_ooo_dcache: another request between the words of an old line");
      if (clean_done && (chk_old_q || (old_state_q != NONE)))
        $error("slop_ooo_dcache: CLEAN is over before memory is up to date");
      if (bus_rsp_valid_i && !((line_q == FILL) ? bus_rsp_last_i == last_word
                               : bus_rsp_last_i && (side_q == ANSWER)))
        $error("slop_ooo_dcache: an answer of memory that nobody waits for");
      if (head_req_i && put_i.valid && ((put_i.addr[11:3] == head_addr_i[11:3]) || !head_early_i))
        $error("slop_ooo_dcache: the head asks for a word before the older stores of it are written");
      if (head_wants && w_q && (chk_put_q == head_addr_i[11:3]))
        $error("slop_ooo_dcache: the head reads a word that is being written");
      if (bus_takes && (side_q == DEVICE) && (line_q == IDLE) && !walker_q && head_early_i)
        $error("slop_ooo_dcache: the head reaches a device before the older stores are written");
      if (bus_takes && (side_q == DEVICE) && (line_q == IDLE) && walker_q && !dropped_q && walk_guess_i)
        $error("slop_ooo_dcache: a walk that may be for a wrong guess reaches a device");
      if ((side_q != FREE) && !walker_q && !head_req_i && !((side_q == LOOK) && early_q && !cached_q))
        $error("slop_ooo_dcache: the head has given up its request");
      if ((side_q != FREE) && walker_q && !dropped_q &&
          !(walk_req_i && (walk_addr_i == side_addr_q) && (walk_we_i == (side_op_q == DOP_STORE))))
        $error("slop_ooo_dcache: the walker has given up its request, or asks for something else");
      if (walk_allowed_o != (walk_grant_o && (!walk_ok_i || walk_allow_i)))
        $error("slop_ooo_dcache: allowed walk differs from grant and PMP verdict");
      if (walk_reply != ((side_q == DONE) && walker_q && !dropped_q))
        $error("slop_ooo_dcache: registered walk reply differs from completed walk");
      if (walk_grant_o && (!walk_ok_i || walk_allow_i) && !walk_we_i &&
          ((side_q != DONE) || (walk_rdata_o != side_data_o)))
        $error("slop_ooo_dcache: the walker read without the registered word");
      if (page_i.fetch && !page_i.ok) $error("slop_ooo_dcache: a load without a page");
      if (m2_load_q && page_i.ok && wrong_bank && (tell_o.hit || tell_o.comes || load_misses))
        $error("slop_ooo_dcache: unverified bank used for a hit or a fill");
    end
`endif
endmodule
`default_nettype wire
