// Queue handoff from D1 to decode (#193). Check a transition at *any*
// position of the real 32-place ring, including the lap change. Check the
// data both on the direct path and on the next cycle after enqueueing
// into an empty ring. Older contents and predictions are arbitrary.
// This does not prove the contents of an arbitrary backlog by induction.
`default_nettype none
module fv_ooo_fetch_queue import slop_ooo_fetch_pkg::*, slop_ooo_pkg::*; (
    input wire clk_i, rst_ni, clear_i, room_i, arrive_i,
    input wire [3:0][15:0] parcel_i,
    input wire [63:1] pc_i, low_pc_i,
    input wire [1:0] last_i, jump_i, late_jump_i,
    input wire word_i, half_i, jumps_i, fault_i, fault_page_i,
    input wire [15:0] low_i,
    input wire jump_t to_i, late_to_i,
    input wire bad_i, stays_i, late_i, late_ends_i,
    input wire [4:0] watch_i,
    output wire ok, pair, rollback, trap, conflict, wrap
);
  // A step starts at or before its last parcel. D1 sends no new step
  // while correcting the previous one. Ends after last_i do not enter.
  wire [1:0] start = pc_i[2:1];
  wire here = arrive_i && !bad_i && last_i >= start && (!word_i || last_i[1] == start[1]);
  wire [3:0] ends, wide;
  wire [3:0][15:0] prior;
  slop_ooo_fetch_look look (
      .parcel_i, .start_i(start), .word_i, .half_i, .low_i,
      .first_i(first_half(low_i)), .said_i('0), .right_o(), .meets_o(),
      .ends_o(ends), .wide_o(wide), .prior_o(prior), .opens_o());

  wire [5:0] used;
  wire idle, back, fault, page;
  wire [63:0] addr;
  wire [1:0] give;
  wire branch_t branch;
  wire slop_pkg::fetched_t [1:0] instr;
  slop_ooo_fetch_queue dut (
      .clk_i, .rst_ni, .clear_i, .here_i(here), .parcel_i, .prior_i(prior),
      .ends_i(ends), .wide_i(wide), .pc_i, .last_i, .half_i, .low_i, .low_pc_i,
      .jumps_i, .jump_i, .to_i, .fault_i, .fault_page_i, .bad_i, .stays_i,
      .late_i, .late_jump_i, .late_ends_i, .late_to_i,
      .used_o(used), .idle_o(idle), .room_i, .give_o(give), .take_back_o(back),
      .instr_o(instr), .branch_o(branch), .fault_o(fault), .fault_page_o(page), .fault_addr_o(addr));

  // Scan in program order. Use the same decompressor as decode: this
  // checks selection and assembly of its result, not RV64C semantics.
  wire [3:0][31:0] expanded;
  wire [3:0] illegal;
  for (genvar i = 0; i < 4; i++) begin : g_short
    slop_rvc rvc (.in_i(parcel_i[i]), .out_o(expanded[i]), .illegal_o(illegal[i]));
  end
  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] code;
    logic [15:0] parcel;
    logic short_insn;
    logic jump;
  } item_t;
  item_t [3:0] in;
  logic [2:0] count, keep;
  always_comb begin
    count = 0;
    keep = 0;
    in = '0;
    for (int i = 0; i < 4; i++) begin
      if (late_i && dut.ends_q[i] && (!late_ends_i || i <= late_jump_i)) keep++;
      if (ends[i] && i <= last_i) begin
        in[count].pc = (2'(i) == start && half_i) ? {low_pc_i, 1'b0} :
                        {pc_i[63:3], 2'(i) - 2'(wide[i]), 1'b0};
        in[count].code = wide[i] ? {parcel_i[i], prior[i]} : illegal[i] ? 0 : expanded[i];
        in[count].parcel = parcel_i[i];
        in[count].short_insn = !wide[i];
        in[count].jump = jumps_i && jump_i == 2'(i);
        count++;
      end
    end
    if (fault_i) begin
      count = 1;
      in[0].pc = {half_i ? low_pc_i : pc_i, 1'b0};
    end
  end

  // Occupancy, one fault at a time, at most one jump. A bad step is
  // already absent when deciding how many older instructions may leave.
  wire [5:0] front = dut.take_q;
  wire [5:0] tail = dut.put_q;
  wire [5:0] older = (bad_i ? dut.before_q : tail) - front;
  wire [1:0] b = front[1:0], c = b + 2'd1;
  wire blocked = dut.read[b].fault || dut.read[c].fault ||
                 (dut.read_jumps[b] && dut.read_jumps[c]);
  wire bypass = here && !fault_i && front == tail;
  wire undo = bad_i && dut.gave_q;
  wire [1:0] send = !room_i || clear_i || undo ? 2'b00 :
                    bypass ? {count >= 2, count != 0} : {older >= 2 && !blocked, older != 0};
  wire [1:0] pop = {send[1], send == 2'b01};
  wire control = give == send && back == undo && idle == (front == tail) && used == tail - front;

  // The next contents of the read-row registers are a function of the
  // head alone. Check the invariant at reset and across every update.
  logic rows_ok, check_rows, gave;
  logic [5:0] next_front, next_tail, before_step;
  always_comb begin
    rows_ok = 1'b1;
    for (int i = 0; i < 4; i++)
      if (dut.take_row_q[i] != (front[4:2] + 3'(i < b))) rows_ok = 1'b0;
  end
  always_ff @(posedge clk_i) begin
    check_rows <= rows_ok || clear_i || !rst_ni || undo;
    gave <= rst_ni && bypass && send[0];
    next_front <= (!rst_ni || clear_i) ? 0 : undo ? dut.before_q : front + 6'(pop);
    next_tail <= (!rst_ni || clear_i) ? 0 : bad_i ? dut.before_q + 6'(keep) : tail + (here ? 6'(count) : 0);
    before_step <= (!rst_ni || clear_i) ? 0 : bad_i ? dut.before_q : tail;
  end
  wire moved = !rst_ni ? rows_ok && front == 0 && tail == 0 && !dut.gave_q :
               (!check_rows || rows_ok) && front == next_front && tail == next_tail &&
               dut.before_q == before_step && dut.gave_q == gave;

  // Independently index the physical RAMs by logical place. Check the
  // read ports, and the two decode lanes even for an arbitrary backlog.
  wire [3:0] read_ok;
  for (genvar r = 0; r < 4; r++) begin : g_bank
    wire [2:0] row = front[4:2] + 3'(r < b);
    assign read_ok[r] = dut.read[r] == dut.g_ram[r].ram[row] &&
                        dut.read_jumps[r] == dut.g_ram[r].jumps_ram[row];
  end
  wire jump_t head_jump = dut.jump_ram[dut.jump_take_q];
  wire [1:0] older_ok;
  for (genvar l = 0; l < 2; l++) begin : g_older
    localparam logic [1:0] L = 2'(l);
    wire [1:0] k = b + L;
    wire [63:0] pc = {dut.pc_ram[dut.read[k].step], dut.read[k].offset, 1'b0};
    wire predicted = dut.read_jumps[k] && head_jump.taken;
    wire correct = !fault && instr[l].instr == dut.read[k].code && instr[l].rvc == !dut.read[k].wide &&
        (dut.read[k].wide || instr[l].parcel == dut.read[k].parcel) &&
        instr[l].pred == predicted && (!dut.read_jumps[k] ||
        (branch == head_jump.no && instr[l].ptgt == {{25{head_jump.to[38]}}, head_jump.to, 1'b0}));
    assign older_ok[l] = !give[l] || (instr[l].pc == pc &&
        (dut.read[k].fault ? fault && give == 1 : correct));
  end
  wire backlog = (!rows_ok || &read_ok) && (front == tail || &older_ok);

  // Watch any one of the 32 instruction slots through an enqueue. D1
  // reserves four consecutive slots even if it fills fewer of them.
  // Check the new contents of every filled slot, including a wrapped
  // write, and preservation of every slot outside that reservation.
  typedef struct packed {
    logic [31:0] code;
    logic [15:0] parcel;
    logic wide, fault;
    logic [5:0] step;
    logic [1:0] offset;
  } slot_t;
  logic [4:0] watch_q;
  wire slot_t [3:0] slots, after;
  for (genvar r = 0; r < 4; r++) begin : g_watch
    assign slots[r] = dut.g_ram[r].ram[watch_i[4:2]];
    assign after[r] = dut.g_ram[r].ram[watch_q[4:2]];
  end
  wire [4:0] distance = watch_i - tail[4:0];
  wire item_t item = in[distance[1:0]];
  wire across = half_i && distance == 0;
  slot_t want_slot;
  logic unchanged, filled;
  always_ff @(posedge clk_i) begin
    watch_q <= watch_i;
    unchanged <= !here || distance >= 4;
    filled <= here && distance < 5'(count);
    want_slot <= (!here || distance >= 4) ? slots[watch_i[1:0]] :
        slot_t'{code: item.code, parcel: item.parcel, wide: !item.short_insn, fault: fault_i,
                step: dut.step_q - 6'(across), offset: item.pc[2:1]};
  end
  wire slot_t got = after[watch_q[1:0]];
  wire slot_ok = unchanged ? got == want_slot : !filled ||
      (got.fault == want_slot.fault && got.step == want_slot.step && got.offset == want_slot.offset &&
       (got.fault || (got.wide == want_slot.wide && got.code == want_slot.code &&
                      (got.wide || got.parcel == want_slot.parcel))));

  // Compare both outputs to the original input step, including any tail
  // after a direct pair. The preceding step owns the high PC of a split
  // instruction. A queued jump's metadata requires an empty jump ring too.
  item_t [1:0] held;
  logic [2:0] left;
  logic preserve, have_jump, failed, failed_page;
  logic [63:0] failed_addr;
  jump_t dest;
  always_ff @(posedge clk_i) begin
    preserve <= rst_ni && !clear_i && here && front == tail && rows_ok;
    left <= count - 3'(pop);
    held <= {in[2'(pop + 2'd1)], in[pop]};
    if (half_i && pop == 0) held[0].pc[63:3] <= dut.pc_ram[dut.step_q - 6'd1];
    have_jump <= dut.jump_take_q == dut.jump_put_q;
    dest <= to_i;
    failed <= fault_i;
    failed_page <= fault_page_i;
    failed_addr <= {pc_i, 1'b0};
  end
  wire queued = preserve && rst_ni && !bad_i && left != 0;
  wire [1:0] expected = !room_i || clear_i ? 2'b00 : {left > 1, 1'b1};
  wire [1:0] match;
  for (genvar l = 0; l < 2; l++) begin : g_compare
    wire item_t want = bypass ? in[l] : held[l];
    wire jump_t target = bypass ? to_i : dest;
    wire jump_ok = want.jump ? !(bypass || have_jump) ||
        (branch == target.no && instr[l].pred == target.taken &&
         instr[l].ptgt == {{25{target.to[38]}}, target.to, 1'b0}) : !instr[l].pred;
    wire correct = instr[l].instr == want.code && instr[l].rvc == want.short_insn &&
                   (!want.short_insn || instr[l].parcel == want.parcel) && jump_ok;
    assign match[l] = !give[l] || (instr[l].pc == want.pc && fault == (!bypass && failed) &&
        (!bypass && failed ? page == failed_page && addr == failed_addr : correct));
  end
  wire data_ok = (!queued || give == expected) && (!(queued || bypass) || &match);
  assign ok = control && moved && backlog && slot_ok && data_ok;
  assign pair = queued && left == 2 && give == 3 && gave;
  assign wrap = pair && front == 1 && tail == 3 && filled && watch_q == 0;
  assign rollback = rst_ni && back && gave && !clear_i;
  assign trap = queued && give == 1 && fault && page;
  assign conflict = !bad_i && older == 2 && give == 1 && dut.read_jumps[b] && dut.read_jumps[c] &&
                    !dut.read[b].fault && !dut.read[c].fault;
endmodule
`default_nettype wire
