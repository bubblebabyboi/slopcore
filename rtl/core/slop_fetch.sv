// Instruction fetch: the PC, the fetch buffer in front of the I$, the
// target buffer, the predictors, and up to two instructions per cycle for
// decode, expanded to 32 bits. The caller translates va_o in the same
// cycle, lets the PMP judge it, and says how much decode can take.
// docs/CORE.md, "Memory interface and L1 caches", describes the buffers.
//
// ANY_ORDER = 1 is for the out-of-order core: there a wrong guess may come to
// light while older branches are still open. So every branch and JALR gets a
// number, in program order, and comes back with it.
`default_nettype none
module slop_fetch import slop_pkg::*, slop_cache_pkg::*; #(
    parameter bit DUAL = 1'b1,              // 0: one instruction per cycle
    parameter bit ANY_ORDER = 1'b0,
    parameter int unsigned BRANCHES = ANY_ORDER ? 16 : 4,  // branches (and JALR) on their way at a time
    localparam int unsigned BW = $clog2(BRANCHES)
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire [63:0]  boot_pc_i,          // a strap
    // Instructions for decode, in the cycle they are handed over
    input  wire         go_i,               // 0: everything stands still, but for a trap
    input  wire         room1_i,            // decode can take one,
    input  wire         room2_i,            // or two, or a fault
    output wire         give1_o,
    output wire fetched_t instr1_o,
    output wire         give2_o,            // and a second one: never a fault
    output wire fetched_t instr2_o,
    output wire         fault_o,            // the first one could not be fetched
    output wire [63:0]  cause_o,
    output wire [63:0]  tval_o,
    output wire         stall_o,            // waits for its translation or the I$
    // Go on somewhere else, and drop everything on its way
    input  wire         trap_i,             // even without go_i
    input  wire [63:0]  trap_pc_i,
    input  wire         flush_i,            // with go_i
    input  wire [63:0]  flush_pc_i,
    input  wire         flush_jump_i,       // for a jump or branch: translation and PMP are what they were
    // What came of the guesses
    /* verilator lint_off UNUSEDSIGNAL */   // ANY_ORDER = 1: only taken, jumped and to, with flush_i
    input  wire outcome_t outcome_i,
    input  wire [6:1]   mem_pc_i,           // the instruction after EX: with go_i nothing before it can trap
    // ANY_ORDER = 1 (docs/OOO_DESIGN.md: resolve_t, commit_t, flush_t). flush_i
    // is a wrong guess, and trap_i a flush with a PC: it wins.
    input  wire [BW-1:0] wrong_no_i,        // flush_i: the number of the wrong one
    input  wire         commit_i,           // the oldest branch or JALR commits,
    input  wire         commit_wrong_i,     // and its guess was wrong: a flush without a PC
    input  wire [1:0]   calls_i,            // direct calls (JAL with rd x1 or x5) that commit: they have no number
    /* verilator lint_on UNUSEDSIGNAL */
    output wire [BW-1:0] no_o,              // of the branch or JALR, if there is one. Never two in a cycle
    // Translation and PMP of va_o, in the same cycle
    output wire [63:0]  va_o,
    input  wire         pa_ok_i,            // translated, and the PMP's verdict is known
    input  wire [63:0]  pa_i,
    input  wire         fault_i,            // the translation failed:
    input  wire         fault_page_i,       // with a page fault, not an access fault
    input  wire         allow_i,            // the PMP allows the word
    output wire [43:0]  page_o,             // a physical page
    input  wire         page_allow_i,       // the PMP allows all of it (FPGA_TIMING: of va_o's page)
    // I$
    input  wire         inval_i,            // the code may have changed
    input  wire         block_i,            // no requests
    output logic        ireq_valid_o,
    input  wire         ireq_ready_i,
    output wire [63:0]  ireq_addr_o,
    input  wire         irsp_valid_i,
    input  wire [63:0]  irsp_rdata_i,
    input  wire         irsp_wide_i
);
  logic [63:0] pc_q, pc_d;
  // Reset PC without an async-load flop: pc_r resets to 0 and
  // boot_q (async-set, cleared by the first PC update after
  // reset) selects boot_pc_i until then. With boot_pc_i stable
  // until that update (a strap), pc_q reads exactly as an async
  // load of boot_pc_i would, but maps to plain set/reset flops
  // (ASIC libraries have no async-load D flop).
  logic [63:0] pc_r;
  logic        boot_q;
  assign pc_q = boot_q ? boot_pc_i : pc_r;

  // Fetch realignment for 16-bit parcels (stage 5 C):
  // the MMU translates (and the PMP checks) one aligned 32-bit
  // fetch word at a time. A 32-bit instruction starting in the
  // upper half completes in the same cycle when the fetch buffer
  // holds its second parcel and that word is known to be allowed
  // (split_ok, below). Otherwise it latches its low parcel
  // (straddle_q) and completes from the next aligned word next
  // cycle; that second fetch is translated (and may fault)
  // independently, with tval naming the second half's address.
  logic        straddle_q;
  logic [15:0] straddle_lo_q;
  assign va_o = straddle_q ? (pc_q + 64'd2)
                           : {pc_q[63:2], 2'b00};
  // Physical addresses are 56 bits: an untranslated (M-mode /
  // Bare) address at or above 2^56 access-faults. Translated
  // PAs from the MMU are 56-bit by construction. Gated on
  // pa_ok_i: while a walk is in flight pa_i still carries
  // the raw VA, which may be a high canonical address.
  logic fetch_pa_illegal;
  assign fetch_pa_illegal = pa_ok_i && |pa_i[63:56];
  // IALIGN=16 (C extension): only translation and PMP faults
  // remain at fetch.
  assign fault_o = fault_i || fetch_pa_illegal ||
                   (pa_ok_i && !allow_i);
  assign cause_o = (fault_i && fault_page_i) ? 64'd12 : 64'd1;
  // Fetch buffer (#61): two doubleword slots. Slot 0 holds the
  // doubleword of pc_q, slot 1 the one after it; fb_v_q marks the
  // valid 32-bit words (an uncacheable fetch returns only one).
  // The buffer supplies data only: the word IF consumes is still
  // translated and PMP-checked in that cycle, as before, so faults
  // and their priority do not depend on what was prefetched.
  // A demand request fetches the word IF waits for. While IF has
  // its word and slot 1 is empty, the next doubleword is
  // prefetched if it is in the same page (same translation), slot 0
  // came from cacheable memory (cacheability is per page or
  // coarser), and the PMP allows the whole page. It is requested
  // while slot 0 is still on its way: the I$ takes a request before
  // it has answered the last one only if that one hit, so it was
  // cacheable (#58).
  logic [63:0] fb_q [2];
  logic [1:0]  fb_v_q [2];
  logic        fb_wide_q, fb_wide1_q;   // slot 0/1: whole, from cacheable memory
  logic        ifq_pend_q, ifq_drop_q;  // request outstanding / stale
  logic        ifq_slot_q, ifq_w1_q;    // its slot, its word in it
  logic        if_shift, fb_kill;
  logic        rsp_ok;
  logic [1:0]  rsp_mask;
  assign rsp_ok = irsp_valid_i && ifq_pend_q && !ifq_drop_q;
  assign rsp_mask = irsp_wide_i ? 2'b11 : ifq_w1_q ? 2'b10 : 2'b01;
  // Target buffer (#138): the doublewords at the last targets of jumps
  // and taken branches, looked up with pc_q. When slot 0 is empty after
  // a jump, a hit supplies it in the target's first IF cycle, and the
  // I$ is free to fetch the doubleword after it. An entry was cacheable
  // and its page wholly allowed by the PMP when stored. Everything that can change the translation, the PMP,
  // the privilege or the code empties the buffer (tb_kill). IF still
  // translates and PMP-checks each word it consumes.
  localparam int unsigned TB = 16;
  logic [TB-1:0] tb_v_q;
  logic [56:0]   tb_tag_q [TB];
  logic [63:0]   tb_d_q [TB];
  logic [3:0]    tb_idx;
  logic          tb_hit, tb_use, tb_kill, tb_alloc, tb_tgt_q;
  assign tb_idx = pc_q[6:3];
  assign tb_hit = tb_v_q[tb_idx] && (tb_tag_q[tb_idx] == pc_q[63:7]);
  assign tb_use = tb_hit && (fb_v_q[0] == 2'b00);
  // Slot contents including this cycle's response.
  logic [63:0] fb_d [2];
  logic [1:0]  fb_v [2];
  always_comb begin
    for (int s = 0; s < 2; s++) begin
      fb_v[s] = fb_v_q[s];
      if (rsp_ok && (ifq_slot_q == s[0])) fb_v[s] = fb_v_q[s] | rsp_mask;
      fb_d[s][31:0]  = fb_v_q[s][0] ? fb_q[s][31:0]  : irsp_rdata_i[31:0];
      fb_d[s][63:32] = fb_v_q[s][1] ? fb_q[s][63:32] : irsp_rdata_i[63:32];
    end
    if (tb_use) begin
      fb_v[0] = 2'b11;
      fb_d[0] = tb_d_q[tb_idx];
    end
  end
  logic        need_slot, need_w1, fetch_word_ok, need_held, same_page;
  logic        ifq_live, need_cov;
  logic [31:0] fetch_word;
  assign need_slot = straddle_q && pc_q[2];
  assign need_w1 = straddle_q ? !pc_q[2] : pc_q[2];
  assign fetch_word_ok = fb_v[need_slot][need_w1];
  assign need_held = fb_v_q[need_slot][need_w1] || (tb_use && !need_slot);
  // Held, or requested and still wanted (from flops: the request
  // address does not wait for the I$'s hit).
  assign ifq_live = ifq_pend_q && !ifq_drop_q;
  assign need_cov = need_held || (ifq_live && (ifq_slot_q == need_slot));
  assign fetch_word = need_w1 ? fb_d[need_slot][63:32] : fb_d[need_slot][31:0];
  assign same_page = (pc_q[11:3] != 9'h1FF);
  // A translation miss, or a translated (non-faulting) fetch
  // whose word has not arrived yet.
  assign stall_o = !fault_o && !(pa_ok_i && fetch_word_ok);

  // PMP verdict for the whole page of pc_q, from a registered address:
  // usable in the cycle it is computed, then kept for as long as fetch
  // stays in that page (also across jumps). tb_kill drops it with the
  // target buffer. A page the PMP splits counts as not allowed: IF then
  // fetches word by word.
  logic [43:0] fpa_q;
  logic [51:0] pgv_vpn_q;
  logic        fpa_v_q, fpa_set, pgv_v_q, pgv_ok_q, pgv_match, pg_ok;
  assign pgv_match = (pgv_vpn_q == pc_q[63:12]) && (fpa_v_q || pgv_v_q);
  // FPGA_TIMING: the PMP table gives the verdict of the page being
  // fetched from along with its translation; the register serves while
  // the second half of an instruction is fetched (straddle_q).
  if (FPGA_TIMING) begin : g_pg_tab
    assign pg_ok = tb_hit || (straddle_q ? (pgv_match && pgv_ok_q) : (pa_ok_i && page_allow_i));
  end else begin : g_pg_reg
    assign pg_ok = tb_hit || (pgv_match && (fpa_v_q ? page_allow_i : pgv_ok_q));
  end
  assign fpa_set = pa_ok_i && !fault_o && !straddle_q && !pgv_match;

  logic ifq_demand, ifq_ahead;
  logic f2_v, f2_taken;   // a second instruction (below); predicted taken
  assign ifq_demand = pa_ok_i && !fault_o && !need_cov;
  assign ifq_ahead = pa_ok_i && !fault_o && need_cov && !straddle_q &&
                     (fb_v_q[1] == 2'b00) && !(ifq_live && ifq_slot_q) &&
                     (fb_wide_q || tb_use || ifq_live) && same_page &&
                     pg_ok && !(fetch_word_ok && bp_taken && !straddle_enter) &&
                     !(f2_v && f2_taken);
  assign ireq_valid_o = (ifq_demand || ifq_ahead) && !block_i;
  assign ireq_addr_o = need_cov ? {pa_i[63:12], pc_q[11:3] + 9'd1, 3'b000}
                                : pa_i;

  // Parcel assembly and decompression.
  logic [15:0] parcel16;
  logic        parcel_long, rvc_illegal, straddle_enter;
  logic [31:0] fetch_instr, rvc_expanded;
  logic        fetch_rvc;
  assign parcel16 = pc_q[1] ? fetch_word[31:16]
                            : fetch_word[15:0];
  assign parcel_long = (parcel16[1:0] == 2'b11);
  // The second parcel of an instruction in the upper half of a word
  // is at hand: in the same doubleword, or first in slot 1 (same
  // page), with the PMP allowing that whole page.
  logic        split_ok;
  logic [15:0] split_hi;
  assign split_ok = pc_q[2] ? (fb_v[1][0] && same_page && pg_ok)
                            : (fb_v[0][1] && pg_ok);
  assign split_hi = pc_q[2] ? fb_d[1][15:0] : fb_d[0][47:32];
  assign straddle_enter = !straddle_q && parcel_long && pc_q[1] &&
                          !split_ok && !fault_o && !stall_o;
  slop_rvc u_rvc (
      .in_i      (parcel16),
      .out_o     (rvc_expanded),
      .illegal_o (rvc_illegal)
  );
  always_comb begin
    if (straddle_q) begin
      fetch_instr = {fetch_word[15:0], straddle_lo_q};
      fetch_rvc = 1'b0;
    end else if (!parcel_long) begin
      fetch_instr = rvc_illegal ? 32'b0 : rvc_expanded;
      fetch_rvc = 1'b1;
    end else begin
      fetch_instr = pc_q[1] ? {split_hi, parcel16} : fetch_word;
      fetch_rvc = 1'b0;
    end
  end
  assign tval_o = straddle_q ? (pc_q + 64'd2) : pc_q;

  // Branch prediction (#57), on the instruction IF is about to hand to
  // ID: a conditional branch by the direction predictor (slop_bpred), a
  // JAL always, both to the target in the instruction itself, a return
  // (JALR through x1/x5) to the top of the return stack, and any other
  // JALR where slop_jpred thinks it goes, if it knows it. EX checks
  // every prediction (flush_i), so the state here is only a hint and
  // needs no invalidation.
  logic        jp_known;                // a target for the next indirect jump
  logic        jp_busy, ind_waits;      // is still looked up
  logic [38:1] jp_ret_va, jp_ind_va;    // bit 38 is the sign (Sv39)
  logic [63:0] jp_ret, jp_ind;
  assign jp_ret = {{25{jp_ret_va[38]}}, jp_ret_va, 1'b0};
  assign jp_ind = {{25{jp_ind_va[38]}}, jp_ind_va, 1'b0};
  logic        bp_jal, bp_br, bp_jalr, bp_link_rd, bp_link_rs1;
  logic        bp_call, bp_ret, bp_taken;
  logic [63:0] bp_seq, bp_target, bp_imm;
  logic        bp_dir;                  // the guess if it is a branch
  assign bp_jal  = (fetch_instr[6:0] == 7'b1101111);
  assign bp_br   = (fetch_instr[6:0] == 7'b1100011) && (fetch_instr[14:13] != 2'b01);
  assign bp_jalr = (fetch_instr[6:0] == 7'b1100111) && (fetch_instr[14:12] == 3'b000);
  assign bp_link_rd  = (fetch_instr[11:7] == 5'd1) || (fetch_instr[11:7] == 5'd5);
  assign bp_link_rs1 = (fetch_instr[19:15] == 5'd1) || (fetch_instr[19:15] == 5'd5);
  assign bp_call = (bp_jal || bp_jalr) && bp_link_rd;
  assign bp_ret  = bp_jalr && bp_link_rs1 && !bp_link_rd;
  assign bp_taken = !fault_o && (bp_jal || (bp_br && bp_dir) ||
                                     (bp_jalr && (bp_ret || jp_known)));
  assign bp_seq = pc_q + (fetch_rvc ? 64'd2 : 64'd4);
  assign bp_imm = bp_jal ?
      {{43{fetch_instr[31]}}, fetch_instr[31], fetch_instr[19:12], fetch_instr[20],
       fetch_instr[30:21], 1'b0} :
      {{51{fetch_instr[31]}}, fetch_instr[31], fetch_instr[7], fetch_instr[30:25],
       fetch_instr[11:8], 1'b0};
  assign bp_target = bp_jalr ? (bp_ret ? jp_ret : jp_ind) : (pc_q + bp_imm);

  // The instruction after it (#58), handed over in the same cycle if
  // its bytes are buffered, in the same page, and that page is allowed
  // as a whole (so it cannot fault), and if the first one is not a jump
  // or predicted taken. Its position depends on the first one's length:
  // both cases are worked out in parallel.
  logic [7:0][15:0] f2_win;
  logic [7:0]       f2_have;
  logic [1:0]       f2c_ok, f2c_rvc, f2c_br, f2c_dir, f2c_taken, f2c_call, f2c_ret, f2c_ind;
  logic [1:0][15:0] f2c_parcel;
  logic [1:0][31:0] f2c_instr;
  logic [1:0][63:0] f2c_pc, f2c_seq, f2c_target;
  logic             f2_rvc, f2_br, f2_call, f2_ret, f2_ind;
  logic [15:0]      f2_parcel;
  logic [31:0]      f2_instr;
  logic [63:0]      f2_pc, f2_seq, f2_target;
  assign f2_win = {fb_d[1], fb_d[0]};
  assign f2_have = {{2{fb_v[1][1] && same_page}}, {2{fb_v[1][0] && same_page}},
                    {2{fb_v[0][1]}}, {2{fb_v[0][0]}}};
  for (genvar c = 0; c < 2; c++) begin : g_f2
    logic [2:0]  pos, pos1;
    logic        long_i, ill, jal, jalr, link_rd, link_rs1;
    logic [31:0] exp_i, ins;
    logic [63:0] imm;
    assign pos = {1'b0, pc_q[2:1]} + 3'(c + 1);
    assign pos1 = {1'b0, pc_q[2:1]} + 3'(c + 2);
    assign f2c_parcel[c] = f2_win[pos];
    assign long_i = (f2c_parcel[c][1:0] == 2'b11);
    assign f2c_ok[c] = f2_have[pos] && (!long_i || f2_have[pos1]);
    slop_rvc u_rvc2 (
        .in_i      (f2c_parcel[c]),
        .out_o     (exp_i),
        .illegal_o (ill)
    );
    assign ins = long_i ? {f2_win[pos1], f2c_parcel[c]} : ill ? 32'd0 : exp_i;
    assign f2c_instr[c] = ins;
    assign f2c_rvc[c] = !long_i;
    assign f2c_pc[c] = pc_q + 64'(2 * (c + 1));
    assign f2c_seq[c] = pc_q + (long_i ? 64'(2 * (c + 3)) : 64'(2 * (c + 2)));
    assign jal = (ins[6:0] == 7'b1101111);
    assign f2c_br[c] = (ins[6:0] == 7'b1100011) && (ins[14:13] != 2'b01);
    assign jalr = (ins[6:0] == 7'b1100111) && (ins[14:12] == 3'b000);
    assign link_rd = (ins[11:7] == 5'd1) || (ins[11:7] == 5'd5);
    assign link_rs1 = (ins[19:15] == 5'd1) || (ins[19:15] == 5'd5);
    assign f2c_call[c] = (jal || jalr) && link_rd;
    assign f2c_ret[c] = jalr && link_rs1 && !link_rd;
    assign f2c_ind[c] = jalr && !f2c_ret[c];
    assign f2c_taken[c] = jal || (f2c_br[c] && f2c_dir[c]) || f2c_ret[c] ||
                          (f2c_ind[c] && jp_known);
    assign imm = jal ?
        {{43{ins[31]}}, ins[31], ins[19:12], ins[20], ins[30:21], 1'b0} :
        {{51{ins[31]}}, ins[31], ins[7], ins[30:25], ins[11:8], 1'b0};
    assign f2c_target[c] = jalr ? (f2c_ret[c] ? jp_ret : jp_ind) : (f2c_pc[c] + imm);
  end
  assign f2_v = DUAL && !straddle_q && !fault_o && !stall_o && pg_ok &&
                !straddle_enter && !bp_taken && !bp_jalr && f2c_ok[parcel_long] &&
                !(ANY_ORDER && ((bp_br && (f2_br || f2_ret || f2_ind)) || (f2_ind && jp_busy)));
  assign f2_taken = f2c_taken[parcel_long];
  assign f2_br = f2c_br[parcel_long];
  assign f2_call = f2c_call[parcel_long];
  assign f2_ret = f2c_ret[parcel_long];
  assign f2_ind = f2c_ind[parcel_long];
  assign f2_rvc = f2c_rvc[parcel_long];
  assign f2_parcel = f2c_parcel[parcel_long];
  assign f2_instr = f2c_instr[parcel_long];
  assign f2_pc = f2c_pc[parcel_long];
  assign f2_seq = f2c_seq[parcel_long];
  assign f2_target = f2c_target[parcel_long];

  // Next PC
  logic if_room;         // IF can hand over an instruction
  logic no_number;       // but all numbers are given out
  // The tables answer in the second cycle of a block and the guess is there in the
  // third. An indirect jump that comes sooner waits: two cycles, and a wrong guess
  // costs many. In today's core few come so soon.
  assign ind_waits = ANY_ORDER && bp_jalr && !bp_ret && jp_busy && !fault_o;
  assign if_room = (fault_o ? room2_i : room1_i) && !no_number && !ind_waits;
  always_comb begin
    if (flush_i)                           pc_d = flush_pc_i;
    else if (!if_room || stall_o || straddle_enter)
                                           pc_d = pc_q;
    else if (fault_o)                      pc_d = pc_q + 64'd4;
    else if (f2_v && room2_i)              pc_d = f2_taken ? f2_target : f2_seq;
    else                                   pc_d = bp_taken ? bp_target : bp_seq;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pc_r <= 64'd0;
      boot_q <= 1'b1;
      straddle_q <= 1'b0;
      straddle_lo_q <= 16'd0;
    end else if (trap_i) begin
      // Also drops a half-fetched straddled instruction.
      boot_q <= 1'b0;
      pc_r <= trap_pc_i;
      straddle_q <= 1'b0;
    end else if (go_i) begin
      boot_q <= 1'b0;
      pc_r <= pc_d;
      if (flush_i) begin
        straddle_q <= 1'b0;
      end else if (if_consume) begin
        // A straddle holds the low parcel and completes next cycle.
        straddle_q <= straddle_enter;
        if (straddle_enter) straddle_lo_q <= parcel16;
      end
    end
  end

  // Fetch-buffer bookkeeping (see fetch_word_ok above). IF
  // consumes on the same condition that gives instructions (or enters a
  // straddle) above; when pc_q moves into the next doubleword, slot
  // 1 becomes slot 0 (if_shift). A flush or trap empties the
  // buffer.
  logic if_redirect, if_consume, if_jump, ifq_issue, ifq_left;
  assign if_redirect = trap_i || (flush_i && go_i);
  assign if_consume = !trap_i && go_i && !flush_i &&
                      !stall_o && if_room;
  assign give1_o = if_consume && !straddle_enter;
  assign give2_o = give1_o && f2_v && room2_i;
  assign if_shift = give1_o && !bp_taken && !(give2_o && f2_taken) &&
                    (pc_d[3] != pc_q[3]);
  // A predicted jump leaves the buffer like a flush does.
  assign if_jump = give1_o && (bp_taken || (give2_o && f2_taken));
  assign fb_kill = if_redirect || if_jump;
  assign ifq_issue = ireq_valid_o && ireq_ready_i;
  assign ifq_left = ifq_pend_q && !irsp_valid_i;  // stays outstanding
  // Target buffer upkeep. Slot 0 is stored while it still holds the
  // doubleword of the last jump's target (tb_tgt_q).
  assign tb_kill = trap_i || inval_i || (if_redirect && !flush_jump_i);
  assign tb_alloc = tb_tgt_q && !tb_hit && pa_ok_i && !fault_o &&
                    (fb_v[0] == 2'b11) && pg_ok &&
                    (fb_wide_q || (rsp_ok && !ifq_slot_q && irsp_wide_i));
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      tb_v_q <= '0;
      tb_tgt_q <= 1'b0;
    end else begin
      if (tb_alloc) tb_v_q[tb_idx] <= 1'b1;
      if (tb_kill) tb_v_q <= '0;
      if (if_redirect || if_jump) tb_tgt_q <= 1'b1;
      else if (if_shift) tb_tgt_q <= 1'b0;
    end
  end
  always_ff @(posedge clk_i) begin
    if (tb_alloc) begin
      tb_tag_q[tb_idx] <= pc_q[63:7];
      tb_d_q[tb_idx] <= fb_d[0];
    end
  end

  // Numbers for branches and JALR, in program order. The oldest one stays
  // until it commits.
  logic          any_br, any_jalr;       // IF hands over one of them
  logic [BW-1:0] oldest_no;
  logic          no_branch;              // none is on its way
  assign any_br = give1_o && !fault_o && (bp_br || (give2_o && f2_br));
  assign any_jalr = give1_o && !fault_o && (bp_jalr || (give2_o && (f2_ret || f2_ind)));
  if (ANY_ORDER) begin : g_numbers
    logic [BW:0] next_q, oldest_q;       // with a lap bit on top
    assign no_o = next_q[BW-1:0];
    assign oldest_no = oldest_q[BW-1:0];
    assign no_branch = next_q == oldest_q;
    assign no_number = next_q == {!oldest_q[BW], oldest_q[BW-1:0]};
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        next_q <= '0;
        oldest_q <= '0;
      end else begin
        oldest_q <= oldest_q + (BW + 1)'(commit_i);
        if (trap_i)
          next_q <= oldest_q;
        else if (flush_i)
          next_q <= {oldest_q[BW] ^ (wrong_no_i < oldest_q[BW-1:0]), wrong_no_i} + (BW + 1)'(1);
        else
          next_q <= next_q + (BW + 1)'(any_br || any_jalr);
      end
    end
`ifndef SYNTHESIS
    always @(posedge clk_i or negedge rst_ni) if (rst_ni) begin
      if (commit_i && no_branch)
        $error("slop_fetch: a branch commits, but none is on its way");
      if (flush_i && !trap_i &&
          ({1'b0, BW'(wrong_no_i - oldest_no)} >= (next_q - oldest_q)))
        $error("slop_fetch: a wrong guess of a branch that is not on its way");
    end
`endif
  end else begin : g_no_numbers
    assign no_o = '0;
    assign oldest_no = '0;
    assign no_branch = 1'b0;
    assign no_number = 1'b0;
  end

  slop_bpred #(.IW(BPRED_IW), .ANY_ORDER(ANY_ORDER), .BRANCHES(BRANCHES)) u_bpred (
      .clk_i         (clk_i),
      .rst_ni        (rst_ni),
      .pc_i          (pc_q[15:1]),
      .pc2_i         ({f2c_pc[1][6:1], f2c_pc[0][6:1]}),
      .br_i          (bp_br),
      .taken_o       (bp_dir),
      .taken2_o      (f2c_dir),
      .give_i        (give1_o && !fault_o && bp_br),
      .give2_i       (give2_o && f2_br),
      .give2_taken_i (f2_taken),
      .redirect_i    (if_redirect),
      .trap_i        (trap_i),
      .taken_i       (outcome_i.taken),
      .done_i        (outcome_i.done && outcome_i.branch),
      .wrong_i       (outcome_i.wrong),
      .mem_go_i      (go_i),
      .mem_pc_i      (mem_pc_i),
      .jalr_i        (any_jalr),
      .no_i          (no_o),
      .no_pc_i       (bp_br ? pc_q[6:1] : f2_pc[6:1]),
      .wrong_no_i    (wrong_no_i),
      .commit_i      (commit_i),
      .commit_wrong_i(commit_wrong_i),
      .oldest_i      (oldest_no)
  );

  slop_jpred #(.IW(JPRED_IW), .ANY_ORDER(ANY_ORDER), .BRANCHES(BRANCHES)) u_jpred (
      .clk_i         (clk_i),
      .rst_ni        (rst_ni),
      .pc_i          (pc_q[18:1]),
      .jump_i        (if_jump),
      // (No second instruction behind a jump.)
      .call_i        (give1_o && !fault_o && (bp_call || (give2_o && f2_call))),
      .after_i       (bp_call ? bp_seq[38:1] : f2_seq[38:1]),
      .ret_i         (give1_o && !fault_o && (bp_ret || (give2_o && f2_ret))),
      .ind_i         (give1_o && !fault_o && ((bp_jalr && !bp_ret) || (give2_o && f2_ind))),
      .ret_o         (jp_ret_va),
      .known_o       (jp_known),
      .to_o          (jp_ind_va),
      .busy_o        (jp_busy),
      .ex_jump_i     (outcome_i.jumped),
      .ex_to_i       (outcome_i.to),
      .done_i        (outcome_i.done),
      .ex_call_i     (outcome_i.call),
      .ex_ret_i      (outcome_i.ret),
      .ex_ind_i      (outcome_i.ind),
      .ex_guessed_i  (outcome_i.guessed),
      .ex_wrong_i    (outcome_i.wrong),
      .mem_go_i      (go_i),
      .give_i        (any_br || any_jalr),
      .no_i          (no_o),
      .wrong_no_i    (wrong_no_i),
      .none_i        (no_branch),
      .oldest_i      (oldest_no),
      .commit_i      (commit_i),
      .commit_wrong_i(commit_wrong_i),
      .calls_i       (calls_i),
      .redirect_i    (if_redirect),
      .trap_i        (trap_i)
  );

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int s = 0; s < 2; s++) begin
        fb_v_q[s] <= 2'b00;
        fb_q[s] <= 64'd0;
      end
      fb_wide_q <= 1'b0;
      fb_wide1_q <= 1'b0;
      ifq_pend_q <= 1'b0;
      ifq_drop_q <= 1'b0;
      ifq_slot_q <= 1'b0;
      ifq_w1_q <= 1'b0;
      fpa_q <= 44'd0;
      fpa_v_q <= 1'b0;
      pgv_vpn_q <= 52'd0;
      pgv_v_q <= 1'b0;
      pgv_ok_q <= 1'b0;
    end else begin
      // Data. Slot 1 is prefetched only behind a cacheable slot 0, or
      // fetched on demand for a straddle into the next page.
      fb_v_q[0] <= if_shift ? fb_v[1] : fb_v[0];
      fb_q[0]   <= if_shift ? fb_d[1] : fb_d[0];
      fb_v_q[1] <= if_shift ? 2'b00 : fb_v[1];
      fb_q[1]   <= fb_d[1];
      fb_wide_q <= if_shift ? (fb_wide1_q || (rsp_ok && ifq_slot_q && irsp_wide_i))
                            : (fb_wide_q || tb_use ||
                               (rsp_ok && !ifq_slot_q && irsp_wide_i));
      fb_wide1_q <= !if_shift && (fb_wide1_q || (rsp_ok && ifq_slot_q && irsp_wide_i));
      // Outstanding request.
      if (irsp_valid_i) ifq_pend_q <= 1'b0;
      if (ifq_issue) begin
        ifq_pend_q <= 1'b1;
        ifq_drop_q <= 1'b0;
        ifq_slot_q <= need_cov || need_slot;
        ifq_w1_q <= ireq_addr_o[2];
      end
      if (if_shift && (ifq_left || ifq_issue)) begin
        // Its slot moves down; a request for the doubleword IF just
        // left (a fetch fault was consumed over it) is stale.
        if (ifq_issue ? (need_cov || need_slot) : ifq_slot_q) ifq_slot_q <= 1'b0;
        else ifq_drop_q <= 1'b1;
      end
      // PMP verdict.
      fpa_v_q <= fpa_set && !tb_kill;
      if (fpa_set) begin
        fpa_q <= pa_i[55:12];
        pgv_vpn_q <= pc_q[63:12];
      end
      if (FPGA_TIMING ? fpa_set : fpa_v_q) pgv_ok_q <= page_allow_i;
      if (tb_kill || fpa_set) pgv_v_q <= 1'b0;
      else if (fpa_v_q) pgv_v_q <= 1'b1;
      if (fb_kill) begin
        fb_v_q[0] <= 2'b00;
        fb_v_q[1] <= 2'b00;
        fb_wide_q <= 1'b0;
        fb_wide1_q <= 1'b0;
        if (ifq_left || ifq_issue) ifq_drop_q <= 1'b1;
      end
    end
  end

  assign instr1_o = '{pc: pc_q, instr: fetch_instr, rvc: fetch_rvc, parcel: parcel16,
                      pred: bp_taken, ptgt: bp_target};
  assign instr2_o = '{pc: f2_pc, instr: f2_instr, rvc: f2_rvc, parcel: f2_parcel,
                      pred: f2_taken, ptgt: f2_target};
  assign page_o = fpa_q;

`ifndef SYNTHESIS
  logic chk_live_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) chk_live_q <= 1'b0;
    else chk_live_q <= 1'b1;
  end
  a_page: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (pg_ok && pa_ok_i && !straddle_q) |-> allow_i)
    else $error("slop_fetch: page verdict allows a word the PMP refuses");
  a_ireq: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (ireq_valid_o && ireq_ready_i) |-> (!ifq_pend_q || irsp_valid_i))
    else $error("slop_fetch: fetch request accepted over an unanswered one");
  a_irsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      irsp_valid_i |-> ifq_pend_q)
    else $error("slop_fetch: fetch response with no request");
`endif
endmodule
`default_nettype wire
