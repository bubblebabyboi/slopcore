// Checks of the whole out-of-order core, in every cycle of every simulation (#193). Bound to
// slop_ooo_core. Each block has checks of its own, in its own file; these look at the wires
// between the blocks and keep books of their own, so a block that is wrong about itself is
// found, too. docs/VERIFICATION.md, "What the out-of-order core must promise".
//
//   Order      what retires lies behind each other as the program runs: after a branch the
//              way that it really went, after a flush where that leads. A trap names the
//              instruction that is next
//   Registers  whoever gets a register is its only user until the next writer of the same name
//              retires or a flush removes him. Every operand names the last writer. Nobody
//              retires before his register is written. (Rename always has 32 numbers in its
//              ring: if it lost one, another one would be there twice)
//   Devices    memory that is not cached is read and written only by the instruction that runs
//              at the head, or by the page walker, when nothing older can fail any more. It is
//              not removed after that, and a scalar one does it once, but an AMO reads and
//              writes. Fetch, and a walk for fetch, go there only for the next instruction of
//              the program, when nothing is in the window, and fetch calls no walk certain
//              before that. Lines never come from there
//   Stores     the cache gets each store of the window once, after it has retired, in program
//              order, with its address, bytes and data. What the head writes is not removed.
//              Older stores are written before an access to a device, before a page walk for a
//              store or for the head, which may set a D bit, and before a load behind a FENCE
//              that orders both
`ifndef SYNTHESIS
`default_nettype none
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off BLKSEQ */              // one process, in this order
module slop_ooo_checks
  import slop_ooo_pkg::*, slop_cache_pkg::pma_cacheable, slop_cache_pkg::DOP_LOAD, slop_cache_pkg::DOP_STORE;
#(
    parameter logic [63:0] C0_BASE = 64'h0,
    parameter logic [63:0] C0_SIZE = 64'h0,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0
) (
    input wire                          clk_i,
    input wire                          rst_ni,
    input wire                          cache_en_i,
    input wire            [63:0]        boot_pc_i,
    input wire uop_t      [NUM_LANES-1:0] uop_i,
    input wire commit_t   [NUM_LANES-1:0] commit_i,
    input wire flush_t                  flush_i,
    input wire resolve_t                resolve_i,
    input wire                          trap_i,
    input wire            [63:0]        trap_pc_i,
    input wire            [WINDOW-1:0]  open_i,         // of the reorder buffer: it can still fail
    // Results
    input wire write_t    [NUM_LANES-1:0] alu_write_i,
    input wire write_t                  load_write_i,
    // Stores of the window
    input wire search_t                 search_i,
    input wire leave_t                  leave_i,
    input wire data_go_t                data_came_i,
    input wire            [63:0]        store_data_i,
    input wire store_put_t              put_i,
    input wire                          put_ready_i,
    // Head
    input wire head_runs_t              head_runs_i,
    input wire                          head_req_i,
    input wire            [1:0]         head_op_i,
    input wire                          head_rsp_i,
    input wire            [63:0]        head_pa_i,
    // Page walker, and for whom it works
    input wire                          walk_req_i,
    input wire            [63:0]        walk_addr_i,
    input wire                          walk_for_data_i,
    input wire            [63:0]        walk_va_i,
    input wire                          data_must_i,    // who asks for a page of data may walk:
    input wire            [63:0]        data_va_i,
    input wire                          head_asks_i,    // the head,
    input wire rob_t                    page_rob_i,     // or this load or store
    input wire                          fetch_must_i,   // fetch calls its page walk certain:
    input wire            [63:0]        fetch_va_i,     // for this address
    // Fetch, and the bus of the data cache
    input wire                          ireq_valid_i,
    input wire                          ireq_ready_i,
    input wire            [63:0]        ireq_addr_i,
    input wire                          bus_valid_i,
    input wire                          bus_ready_i,
    input wire            [63:0]        bus_addr_i,
    input wire            [7:0]         bus_len_i
);
  // What is known about an instruction in the window.
  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] insn;
    logic        half;
    unit_e       unit;
    branch_t     branch;
    logic        writes;
    logic [4:0]  rd;
    reg_t        dst;
  } item_t;
  item_t                item [WINDOW];
  logic [ROB_W-1:0]     first, next;        // the oldest place that is taken, and the next free one
  int unsigned          count;              // from there on
  logic [63:0]          pc;                 // of the instruction that has to retire next
  logic                 halves;             // fetch has read what follows its first 16 bits: it has 32

  logic                 ran  [NUM_BRANCHES];  // this branch has said where it goes
  logic                 took [NUM_BRANCHES];
  logic [63:0]          goes [NUM_BRANCHES];

  // Registers, by {fp, number}, and names, by {fp, name}. After the reset nobody has said
  // which register a name has: its first reader does.
  logic                 used    [2 * NUM_REGS];
  logic                 written [2 * NUM_REGS];
  logic                 known   [64];         // the same for the next two
  reg_t                 newest  [64];         // with the window,
  logic                 kept    [64];
  reg_t                 oldest  [64];         // and without it

  // Stores: in the window by place, then in program order until the cache has them.
  typedef struct packed {
    logic        there, paged, filled;        // its offset, page and data are known
    logic [55:3] addr;
    logic [7:0]  bytes;
    logic [63:0] data;                        // as in the register
  } stores_t;
  stores_t              store [WINDOW];
  stores_t              left  [$];
  logic [ROB_W-1:0]     store_at [NUM_STORES];
  logic                 found_q, filled_q;    // M2 of a load or store; the data of a store come in this cycle
  logic [ROB_W-1:0]     found_at, filled_at;
  int unsigned          fences;               // in the window, that order writes before reads, and devices, too

  logic [WINDOW-1:0]    acted;                // it has written memory or reached a device
  logic [1:0]           touched [WINDOW];     // how many accesses to devices
  logic                 bus_waits_q;
  logic                 may_walk, must_q;     // the walker may read tables for walk_va_i; somebody asked
  logic [63:12]         may_page, must_page;  // for this page, and may walk: in the last cycle
  logic                 live;
  initial live = 1'b0;

  function automatic logic cached(input logic [63:0] pa);
    return pma_cacheable(pa, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE);
  endfunction
  // Nothing older than the instruction in this place can fail.
  function automatic logic is_certain(input logic [ROB_W-1:0] at);
    logic [ROB_W-1:0] older;
    is_certain = (at - first) < ROB_W'(count) || (count == WINDOW);
    older = at - first;
    for (int i = 0; i < int'(older); i++) if (open_i[ROB_W'(int'(first) + i)]) is_certain = 1'b0;
  endfunction
  // A store that is older than the instruction in this place is not written yet. With
  // fence: older than a FENCE that orders, in front of that place.
  function automatic logic waits_for_store(input logic [ROB_W-1:0] at, input logic fence);
    logic [ROB_W-1:0] older;
    logic             some;
    some = left.size() != 0;
    waits_for_store = some && !fence;
    older = at - first;
    for (int i = 0; i < int'(older); i++) begin
      if (item[ROB_W'(int'(first) + i)].unit == U_STORE) some = 1'b1;
      if (some && (!fence || orders(item[ROB_W'(int'(first) + i)].insn))) waits_for_store = 1'b1;
    end
  endfunction
  function automatic logic orders(input logic [31:0] insn);
    return (insn[6:0] == 7'b0001111) && (insn[14:12] == 3'b000) && insn[24] && insn[21] &&
           ({insn[27:26], insn[23:22]} != '0);
  endfunction
  // The next instruction has bytes in the 2^n bytes around this address, as far as bits
  // top to n say. If only its second half does, it has to have one: see halves.
  function automatic logic is_next(input logic [63:0] va, input int n, input int top);
    logic [63:0] mask;
    mask = (64'd2 << top) - (64'd1 << n);
    is_next = (count == 0) && ((((va ^ pc) & mask) == '0) || (((va ^ (pc + 64'd2)) & mask) == '0));
    if (((va ^ pc) & mask) != '0) halves = 1'b1;
  endfunction
  function automatic logic [63:0] by_lanes(input logic [7:0] bytes, input logic [63:0] data);
    unique case ($countones(bytes))
      1:       return {8{data[7:0]}};
      2:       return {4{data[15:0]}};
      4:       return {2{data[31:0]}};
      default: return data;
    endcase
  endfunction
  function automatic logic [63:0] bits(input logic [7:0] bytes);
    for (int b = 0; b < 8; b++) bits[8*b+:8] = {8{bytes[b]}};
  endfunction

  // One that comes from rename
  task automatic enters(input uop_t u);
    logic [ROB_W-1:0] at;
    at = u.rob[ROB_W-1:0];
    if ((at != next) || (count == WINDOW))
      $error("slop_ooo_checks: the instruction at %h gets a place that is not the next free one", u.d.pc);
    item[at] = '{pc: u.d.pc, insn: u.d.insn, half: u.d.half, unit: u.d.unit, branch: u.d.branch,
                 writes: u.d.writes, rd: u.d.rd, dst: u.dst};
    if (u.d.unit == U_BRANCH) ran[u.d.branch] = 1'b0;
    if (u.d.unit == U_STORE) store_at[u.store[STORE_W-1:0]] = at;
    {store[at].there, store[at].paged, store[at].filled} = '0;
    touched[at] = '0;
    for (int s = 0; s < 3; s++)
      if (u.src[s].used) begin
        automatic logic [5:0] name = {u.src[s].from.fp, (s == 0) ? u.d.rs1 : (s == 1) ? u.d.rs2 : u.d.rs3};
        automatic logic [REG_W:0] r = {u.src[s].from.fp, u.src[s].from.tag};
        if (u.src[s].from.fp != ((s == 0) ? u.d.fp1 : (s == 1) ? u.d.fp2 : 1'b1))
          $error("slop_ooo_checks: operand %0d of %h is of the other kind of registers", s, u.d.pc);
        if (known[name]) begin
          if (newest[name] != u.src[s].from)
            $error("slop_ooo_checks: operand %0d of %h is not the register of the last writer", s, u.d.pc);
        end else begin
          if (used[r]) $error("slop_ooo_checks: operand %0d of %h is a register of somebody else", s, u.d.pc);
          {known[name], kept[name], used[r], written[r]} = '1;
          newest[name] = u.src[s].from;
          oldest[name] = u.src[s].from;
        end
      end
    if (u.d.writes) begin
      automatic logic [REG_W:0] r = {u.dst.fp, u.dst.tag};
      if (used[r] || (u.dst.fp != u.d.fpd))
        $error("slop_ooo_checks: %h gets a register that is in use", u.d.pc);
      used[r] = 1'b1;
      written[r] = 1'b0;
      known[{u.d.fpd, u.d.rd}] = 1'b1;
      newest[{u.d.fpd, u.d.rd}] = u.dst;
    end
    if (orders(u.d.insn)) fences++;
    next = next + 1'b1;
    count++;
  endtask

  task automatic result(input write_t w, input logic fp);
    automatic logic [REG_W:0] r = {fp, w.tag};
    if (w.valid && (r != '0)) begin
      if (!used[r] || written[r]) $error("slop_ooo_checks: a result for register %0d, which nobody waits for", r);
      written[r] = 1'b1;
    end
  endtask

  // The oldest one retires
  task automatic retires(input commit_t c);
    automatic item_t i = item[first];
    automatic logic [5:0] name = {c.fpd, i.rd};
    if ((count == 0) || (i.pc != pc))
      $error("slop_ooo_checks: %h retires, but %h is next", i.pc, pc);
    if ((c.writes != i.writes) || (i.writes && ((c.rd != i.rd) || (c.fpd != i.dst.fp))) ||
        (c.is_store != (i.unit == U_STORE)) || (c.is_branch != (i.unit == U_BRANCH)))
      $error("slop_ooo_checks: the commit of %h is not about this instruction", i.pc);
    if (halves && i.half) $error("slop_ooo_checks: fetch has read a device behind %h before that was over", i.pc);
    halves = 1'b0;
    // Where the program goes on
    if (i.insn[6:0] == 7'b1101111)
      pc = i.pc + {{44{i.insn[31]}}, i.insn[19:12], i.insn[20], i.insn[30:21], 1'b0};
    else begin
      pc = i.pc + (i.half ? 64'd2 : 64'd4);
      if (i.unit == U_BRANCH) begin
        if (!ran[i.branch]) $error("slop_ooo_checks: the branch at %h retires, but it did not run", i.pc);
        if (i.insn[2]) pc = goes[i.branch];
        else if (took[i.branch])
          pc = i.pc + {{52{i.insn[31]}}, i.insn[7], i.insn[30:25], i.insn[11:8], 1'b0};
      end
    end
    // The register that the name had until now is free
    if (i.writes) begin
      if (!written[{i.dst.fp, i.dst.tag}])
        $error("slop_ooo_checks: %h retires, but its register is not written", i.pc);
      if (kept[name]) used[{oldest[name].fp, oldest[name].tag}] = 1'b0;
      kept[name] = 1'b1;
      oldest[name] = i.dst;
    end
    if (i.unit == U_STORE) begin
      if (!(store[first].there && store[first].paged && store[first].filled))
        $error("slop_ooo_checks: the store at %h retires without its address or its data", i.pc);
      left.push_back(store[first]);
    end
    if (orders(i.insn)) fences--;
    acted[first] = 1'b0;
    first = first + 1'b1;
    count--;
  endtask

  // Everything that is left in the window goes
  task automatic flushes(input logic commits);
    automatic item_t i = item[first];
    if (trap_i) begin
      if (commits || (count == 0) || (i.pc != pc) || (trap_pc_i != pc))
        $error("slop_ooo_checks: a trap at %h, but %h is next", trap_pc_i, pc);
      if (halves && i.half) $error("slop_ooo_checks: fetch has read a device behind %h before that was over", i.pc);
      // A vector load or store may trap in the middle.
      if (i.insn[6:0] inside {7'b0000111, 7'b0100111}) acted[first] = 1'b0;
    end else if (flush_i.steer) begin
      // xRET goes where its CSR says. All others go on, or do it again.
      if (commits && (item[ROB_W'(first - 1'b1)].insn inside {32'h3020_0073, 32'h1020_0073})) pc = flush_i.pc;
      if (flush_i.pc != pc) $error("slop_ooo_checks: a flush to %h, but %h is next", flush_i.pc, pc);
    end else if (!commits)
      $error("slop_ooo_checks: a wrong branch before %h is removed, and does not retire", pc);
    if (trap_i) pc = flush_i.pc;
    if (acted != '0)
      $error("slop_ooo_checks: an instruction before %h is removed after it wrote memory or reached a device", pc);
    acted = '0;
    for (int k = 0; k < int'(count); k++) begin
      automatic item_t gone = item[ROB_W'(int'(first) + k)];
      if (gone.writes) used[{gone.dst.fp, gone.dst.tag}] = 1'b0;
    end
    for (int n = 0; n < 64; n++) begin
      known[n] = kept[n];
      newest[n] = oldest[n];
    end
    next = first;
    count = 0;
    fences = 0;
    halves = 1'b0;
  endtask

  // Memory that is not cached
  task automatic device;
    if (bus_len_i != 0) $error("slop_ooo_checks: a line from %h, which is not cached", bus_addr_i);
    else if (head_req_i && (head_pa_i[63:3] == bus_addr_i[63:3])) begin
      automatic logic [ROB_W-1:0] at = head_runs_i.rob[ROB_W-1:0];
      automatic logic [6:0] opcode = item[at].insn[6:0];
      automatic logic       amo = (opcode == 7'b0101111) && !(item[at].insn[31:27] inside {5'b00010, 5'b00011});  // LR, SC
      if (!head_runs_i.valid || !is_certain(at))
        $error("slop_ooo_checks: %h reaches the device %h, but something older can still fail", item[at].pc, bus_addr_i);
      if (waits_for_store(at, 1'b0))
        $error("slop_ooo_checks: %h reaches the device %h before an older store is written", item[at].pc, bus_addr_i);
      acted[at] = 1'b1;
      if (!((opcode inside {7'b0000111, 7'b0100111}) && !(item[at].insn[14:12] inside {3'd1, 3'd2, 3'd3, 3'd4}))) begin
        if (touched[at] >= (amo ? 2'd2 : 2'd1))
          $error("slop_ooo_checks: %h reaches the device %h once more", item[at].pc, bus_addr_i);
        touched[at]++;
      end
    end else if (walk_req_i && (walk_addr_i[63:3] == bus_addr_i[63:3])) begin
      if (!walk_for_data_i && !is_next(walk_va_i, 12, 63))
        $error("slop_ooo_checks: a page walk for fetch reads the device %h, but %h is next", bus_addr_i, pc);
    end else $error("slop_ooo_checks: the device %h is asked by nobody", bus_addr_i);
  endtask

  // Who asks for a page of data may walk only if he is certain. The walk itself comes later, and
  // may go on when he has got the page from somebody else and is gone.
  task automatic walks;
    automatic logic [ROB_W-1:0] at = head_asks_i ? head_runs_i.rob[ROB_W-1:0] : page_rob_i[ROB_W-1:0];
    if (may_page != walk_va_i[63:12]) may_walk = 1'b0;
    may_page = walk_va_i[63:12];
    may_walk |= must_q && (must_page == may_page);
    if (walk_req_i && walk_for_data_i && !may_walk)
      $error("slop_ooo_checks: a page walk for %h, and nobody who is certain has asked for it", walk_va_i);
    if (data_must_i && !is_certain(at))
      $error("slop_ooo_checks: the load or store at %h may walk, but something older can still fail", item[at].pc);
    if (data_must_i && (head_asks_i || (item[at].unit == U_STORE)) && waits_for_store(at, 1'b0))
      $error("slop_ooo_checks: %h may set a D bit before an older store is written", item[at].pc);
    must_q = data_must_i;
    must_page = data_va_i[63:12];
    if (fetch_must_i && !is_next(fetch_va_i, 12, 63))
      $error("slop_ooo_checks: fetch calls a page walk for %h certain, but %h is next", fetch_va_i, pc);
  endtask

  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      live = 1'b1;
      {first, next, count, fences} = '0;
      pc = boot_pc_i;
      for (int r = 0; r < 2 * int'(NUM_REGS); r++) {used[r], written[r]} = '0;
      for (int n = 0; n < 64; n++) {known[n], kept[n]} = '0;
      for (int b = 0; b < int'(NUM_BRANCHES); b++) ran[b] = 1'b0;
      left.delete();
      halves = 1'b0;
      acted = '0;
      {found_q, filled_q, bus_waits_q, may_walk, must_q} = '0;
    end else if (live) begin
      // The memory bus, and fetch. What they ask for now was decided when the window was as it is
      // known here.
      if (bus_valid_i && !bus_waits_q && !cached(bus_addr_i)) device();
      bus_waits_q = bus_valid_i && !bus_ready_i;
      walks();
      if (ireq_valid_i && ireq_ready_i && !cached(ireq_addr_i) && !is_next(ireq_addr_i, 3, 11))
        $error("slop_ooo_checks: fetch reads %h, which is not cached, but %h is next", ireq_addr_i, pc);

      // Stores
      if (found_q && leave_i.valid && (leave_i.answer == M_DATA))
        if (item[found_at].unit == U_STORE) begin
          store[found_at].addr[55:12] = leave_i.page;
          store[found_at].paged = 1'b1;
        end else if ((fences != 0) && waits_for_store(found_at, 1'b1))
          $error("slop_ooo_checks: the load at %h does not wait for the FENCE before it", item[found_at].pc);
      found_q = search_i.valid && !flush_i.valid;
      if (found_q) begin
        found_at = search_i.rob[ROB_W-1:0];
        store[found_at].addr[11:3] = search_i.offset[11:3];
        store[found_at].bytes = search_i.bytes;
        store[found_at].there = 1'b1;
      end
      if (filled_q) begin
        store[filled_at].data = store_data_i;
        store[filled_at].filled = 1'b1;
      end
      filled_q = data_came_i.valid && !flush_i.valid;
      if (filled_q) filled_at = store_at[data_came_i.store[STORE_W-1:0]];
      if (put_i.valid && put_ready_i) begin
        if (left.size() == 0)
          $error("slop_ooo_checks: a store to %h, but none that has retired is left", {put_i.addr, 3'd0});
        else begin
          automatic stores_t s = left.pop_front();
          if ((put_i.addr != s.addr) || (put_i.bytes != s.bytes) ||
              (((put_i.data ^ by_lanes(s.bytes, s.data)) & bits(s.bytes)) != '0))
            $error("slop_ooo_checks: the cache gets another store than the one to %h", {s.addr, 3'd0});
        end
      end
      if (head_rsp_i && head_req_i && (head_op_i == DOP_STORE)) begin
        if (!is_certain(head_runs_i.rob[ROB_W-1:0]))
          $error("slop_ooo_checks: %h writes memory, but something older can still fail",
                 item[head_runs_i.rob[ROB_W-1:0]].pc);
        acted[head_runs_i.rob[ROB_W-1:0]] = 1'b1;
      end

      // The window. In the cycle of a flush only the commit counts.
      if (resolve_i.valid && !flush_i.valid) begin
        ran[resolve_i.branch] = 1'b1;
        took[resolve_i.branch] = resolve_i.taken;
        goes[resolve_i.branch] = resolve_i.pc;
      end
      if (!flush_i.valid) begin
        for (int l = 0; l < int'(NUM_LANES); l++) if (alu_write_i[l].valid) result(alu_write_i[l], 1'b0);
        if (load_write_i.valid) result(load_write_i, load_write_i.fp);
        for (int l = 0; l < int'(NUM_LANES); l++) if (uop_i[l].d.valid) enters(uop_i[l]);
      end
      for (int l = 0; l < int'(NUM_LANES); l++) if (commit_i[l].valid) retires(commit_i[l]);
      if (flush_i.valid) flushes(commit_i[0].valid);
    end
endmodule
/* verilator lint_on BLKSEQ */
/* verilator lint_on UNUSEDSIGNAL */

bind slop_ooo_core slop_ooo_checks #(
    .C0_BASE(C0_BASE), .C0_SIZE(C0_SIZE), .C1_BASE(C1_BASE), .C1_SIZE(C1_SIZE)
) u_checks (
    .clk_i, .rst_ni, .cache_en_i, .boot_pc_i, .uop_i(uop), .commit_i(commit), .flush_i(flush),
    .resolve_i(resolve), .trap_i(trap), .trap_pc_i(trap_pc), .open_i(u_rob.open_q),
    .alu_write_i(alu_write), .load_write_i(load_write),
    .search_i(search), .leave_i(leave), .data_came_i(data_came), .store_data_i(opnd[1]),
    .put_i(store_put), .put_ready_i(store_put_ready),
    .head_runs_i(head_runs), .head_req_i(head_req), .head_op_i(head_op), .head_rsp_i(head_rsp),
    .head_pa_i(head_pa), .walk_req_i(walk_req), .walk_addr_i(walk_addr),
    .walk_for_data_i(u_mmu.req_is_data_q), .walk_va_i(u_mmu.req_va_q), .data_must_i(data_must && u_mmu.d_walk_i),
    .data_va_i(data_va),
    .head_asks_i(head_asks), .page_rob_i(u_mem.ask_q.rob),
    .fetch_must_i(nothing_older && page_first), .fetch_va_i(fetch_va),
    .ireq_valid_i(ireq_valid_o), .ireq_ready_i(ireq_ready_i), .ireq_addr_i(ireq_addr_o),
    .bus_valid_i(dbus_req_valid_o), .bus_ready_i(dbus_req_ready_i), .bus_addr_i(dbus_req_addr_o),
    .bus_len_i(dbus_req_len_o)
);
`default_nettype wire
`endif
