// slop_fetch as the out-of-order core uses it (ANY_ORDER = 1, #295): numbers
// for branches and JALR, and both predictors at their real place.
//
// A random program lies in memory: short and long instructions, branches, jumps,
// calls, returns, indirect jumps. ooo_window.h stands behind fetch and says which
// guess was wrong, what commits and when there is a trap. In every cycle:
//   - the instructions are those of the program, one after the other: where the
//     guess leads, behind a wrong guess where it really goes, after a trap there
//   - the one branch or JALR among them, never two, gets the next number;
//     nothing comes while all 16 are in use
//   - every guess is that of the predictors of tools/core-model and of the return
//     stack in returns.h there, which hear the same news. So a signal of the wrong
//     instruction shows as another guess
#include <vector>

#include "Vslop_fetch.h"
#include "bpred.h"
#include "jpred.h"
#include "ooo_tb.h"
#include "ooo_window.h"
#include "returns.h"

enum Kind { kPlain, kBranch, kJump, kCall, kReturn, kIndirect, kIndirectCall };
static bool IsCall(Kind k) { return k == kCall || k == kIndirectCall; }
static bool IsIndirect(Kind k) { return k == kIndirect || k == kIndirectCall; }
static bool HasNumber(Kind k) { return k == kBranch || k == kReturn || IsIndirect(k); }

struct Insn {
  Kind kind = kPlain;
  uint32_t code = 0;
  int length = 0;          // 0: no instruction starts here
  uint64_t target = 0;     // of a branch or JAL
};

// What the program has done so far.
struct Program {
  std::vector<uint64_t> calls;
  uint64_t dirs = 0;
};

struct Op {
  bool numbered = false, wrong = false;
  Insn insn;
  uint64_t pc = 0, next = 0;    // next: where it really goes
  bool guess = false, taken = false;
  Program before, after;
  int64_t branch = 0;           // the next branch before it
  Jpred::Count count;           // the same for jumps
  Returns::View returns;        // the return stack behind it
};

struct Bench {
  static constexpr uint64_t kSize = 4096;
  Vslop_fetch* dut;
  Bpred directions{2048, true};
  Jpred jumps{8, Jpred::kIndexBits, true};
  Returns returns;              // instead of the return stack of `jumps`
  Window<Op> window;
  Insn code[kSize];
  uint8_t memory[kSize + 8] = {};
  std::vector<uint64_t> starts;
  Program program;
  uint64_t pc = 0;
  bool asked = false;           // the I$ owes an answer
  uint64_t asked_at = 0;
  long given = 0, pairs = 0, jumps_guessed = 0, returns_right = 0;

  static uint32_t BranchBits(int64_t d) {
    return uint32_t((d >> 12 & 1) << 31 | (d >> 5 & 63) << 25 | (d >> 1 & 15) << 8 | (d >> 11 & 1) << 7);
  }
  static uint32_t JalBits(int64_t d) {
    return uint32_t((d >> 20 & 1) << 31 | (d >> 1 & 1023) << 21 | (d >> 11 & 1) << 20 | (d >> 12 & 255) << 12);
  }

  void Write() {
    std::vector<uint64_t> at;
    uint64_t end = 0;
    while (end < kSize - 8) {
      Insn x;
      const uint64_t r = Rnd(100);
      x.kind = r < 55 ? kPlain : r < 78 ? kBranch : r < 82 ? kJump : r < 88 ? kCall : r < 94 ? kReturn
               : r < 98 ? kIndirect : kIndirectCall;
      const bool is_short = x.kind != kBranch && x.kind != kJump && x.kind != kCall && Percent(50);
      x.length = is_short ? 2 : 4;
      switch (x.kind) {
        case kReturn: x.code = is_short ? 0x8082 : 0x00008067; break;         // jr ra
        case kIndirect: x.code = is_short ? 0x8502 : 0x00050067; break;       // jr a0
        case kIndirectCall: x.code = is_short ? 0x9502 : 0x000500e7; break;   // jalr a0
        default: x.code = is_short ? 0x0505 : 0x00150513 | uint32_t(Rnd(8)) << 23;  // addi a0, a0
      }
      code[end] = x;
      at.push_back(end);
      end += uint64_t(x.length);
    }
    // The last one goes back to the start.
    code[end] = {kJump, 0, 4, 0};
    at.push_back(end);
    static const uint32_t conditions[] = {0, 1, 4, 5, 6, 7};
    for (uint64_t a : at) {
      Insn& x = code[a];
      if (x.kind == kBranch || x.kind == kJump || x.kind == kCall) {
        if (a != end) x.target = at[Rnd(at.size())];
        const int64_t d = int64_t(x.target - a);
        x.code = x.kind == kBranch ? 0x00050063 | conditions[Rnd(6)] << 12 | BranchBits(d)
                                   : 0x6f | JalBits(d) | (x.kind == kCall ? (Percent(50) ? 1 : 5) << 7 : 0);
      }
      for (int i = 0; i < x.length; i++) memory[a + uint64_t(i)] = uint8_t(x.code >> (8 * i));
    }
    starts = at;
  }
  uint64_t Anywhere() { return starts[Rnd(starts.size())]; }

  // What fetch makes of the instruction at `at`: is it guessed taken, to where?
  bool Guess(uint64_t at, bool after_branch, uint64_t* to) const {
    const Insn& x = code[at];
    *to = at + uint64_t(x.length);
    bool taken = false;
    if (x.kind == kBranch) taken = directions.Guess(at, after_branch), *to = taken ? x.target : *to;
    if (x.kind == kJump || x.kind == kCall) taken = true, *to = x.target;
    if (x.kind == kReturn) taken = true, *to = returns.Guess();
    if (IsIndirect(x.kind) && jumps.known) taken = true, *to = jumps.to;
    return taken;
  }

  // The instruction leaves fetch. Where it really goes is known here already.
  uint64_t Hand(uint64_t at, bool guess, uint64_t to) {
    Op op;
    op.insn = code[at];
    op.pc = at;
    op.guess = guess;
    op.before = program;
    op.branch = directions.next;
    op.count = jumps.now;
    op.numbered = HasNumber(op.insn.kind);
    const uint64_t behind = at + uint64_t(op.insn.length);
    op.next = guess ? to : behind;
    op.taken = guess;
    if (op.insn.kind == kBranch) {
      // Hard to guess, but not random: it depends on the last three.
      op.taken = ((at >> 1) * 0x9e37 + (program.dirs & 7) * 0x79b9) >> 5 & 1;
      op.next = op.taken ? op.insn.target : behind;
      op.wrong = op.taken != guess;
      program.dirs = program.dirs << 1 | op.taken;
      directions.Give(guess);
    } else if (op.insn.kind == kReturn) {
      op.next = program.calls.empty() ? 0 : program.calls.back();
      if (!program.calls.empty()) program.calls.pop_back();
    } else if (IsIndirect(op.insn.kind)) {
      op.taken = true;
      op.next = starts[(at * 31 + (program.dirs & 1) * 977) % starts.size()];
    }
    if (op.insn.kind != kBranch && op.numbered) op.wrong = op.next != to;
    if (IsCall(op.insn.kind)) program.calls.push_back(behind);
    if (program.calls.size() > 12) program.calls.erase(program.calls.begin());
    op.after = program;
    returns.Hand(IsCall(op.insn.kind), op.insn.kind == kReturn, behind);
    op.returns = returns.now;
    window.Give(op);
    given++;
    jumps_guessed += IsIndirect(op.insn.kind) && guess;
    returns_right += op.insn.kind == kReturn && !op.wrong;
    return to;
  }

  // One instruction as it comes out.
  template <class Port>
  void See(const char* what, int lane, const Port& port, uint64_t at, bool taken, uint64_t to) {
    const Insn& x = code[at];
    Check(what, lane, Get(port, 114, 64), at);
    Check("guess", lane, Get(port, 64, 1), taken);
    if (taken) Check("target", lane, Get(port, 0, 64), to);
    Check("short", lane, Get(port, 81, 1), x.length == 2);
    if (x.length == 2) Check("parcel", lane, Get(port, 65, 16), x.code);
    else Check("instruction", lane, Get(port, 82, 32), x.code);
  }

  void Cycle(int commit, int find, int trap_rate, int stall) {
    window.Plan(commit, find, trap_rate);
    const Op back = window.wrong >= 0 ? window.items[size_t(window.wrong)].op : Op();
    const Op old = window.committed ? *window.committed : Op();
    const bool trap = window.trap, flush = window.wrong >= 0;
    const uint64_t trap_pc = Anywhere();
    dut->trap_i = trap;
    dut->trap_pc_i = trap_pc;
    dut->flush_i = flush && !trap;
    dut->flush_pc_i = flush ? back.next : rng();
    dut->wrong_no_i = (flush ? window.Number(window.wrong) : int64_t(rng())) & 15;
    // outcome_t: only taken, jumped and to count.
    dut->outcome_i = rng();
    if (flush) {
      Put(dut->outcome_i, 44, 1, back.taken);
      Put(dut->outcome_i, 43, 1, back.taken);
      Put(dut->outcome_i, 5, 38, back.next >> 1);
    }
    dut->mem_pc_i = rng() & 63;
    dut->commit_i = old.numbered;
    dut->commit_wrong_i = old.wrong;
    dut->calls_i = 0;
    for (int i = 0; i < window.commits; i++)
      if (window.items[size_t(i)].op.insn.kind == kCall) dut->calls_i |= 1 << i;
    const bool room = window.Room() >= 2 && returns.Room() && !Percent(unsigned(stall));
    dut->room1_i = room;
    dut->room2_i = room && !Percent(10);
    dut->pa_ok_i = !Percent(3);
    // The I$: one answer after one cycle or later, then it may take the next.
    const bool answer = asked && !Percent(20);
    dut->irsp_valid_i = answer;
    dut->irsp_rdata_i = rng();
    if (answer) {
      uint64_t word = 0;
      for (uint64_t i = 0; i < 8; i++) word |= uint64_t(memory[(asked_at & ~7ULL) % kSize + i]) << (8 * i);
      dut->irsp_rdata_i = word;
    }
    dut->ireq_ready_i = (!asked || answer) && !Percent(10);
    dut->eval();
    dut->pa_i = dut->va_o;
    dut->eval();

    // What comes out.
    uint64_t to1, to2 = 0;
    const Insn one = code[pc], two = code[pc + uint64_t(one.length)];
    const bool taken1 = Guess(pc, false, &to1);
    const uint64_t pc2 = pc + uint64_t(one.length);
    const bool give1 = dut->give1_o, give2 = dut->give2_o;
    const bool taken2 = give2 && !taken1 ? Guess(pc2, one.kind == kBranch, &to2) : false;
    const int left = Window<Op>::kNumbers - window.numbered;
    if (give1) {
      See("pc", 0, dut->instr1_o, pc, taken1, to1);
      Check("instruction in a cycle with a flush, or without room or number", 0, trap || flush || !room || left == 0, 0);
    }
    if (give2) {
      See("pc", 1, dut->instr2_o, pc2, taken2, to2);
      Check("something behind a jump, or a second branch", 1,
            taken1 || !give1 || (HasNumber(one.kind) && HasNumber(two.kind)), 0);
    }
    const bool numbered = (give1 && HasNumber(one.kind)) || (give2 && HasNumber(two.kind));
    if (numbered) Check("number", 0, dut->no_o, uint64_t(window.Next()) & 15);
    Check("fault", 0, dut->fault_o, 0);
    const bool asks = dut->ireq_valid_o && dut->ireq_ready_i;
    if (asks) asked_at = dut->ireq_addr_o;
    asked = asks || (asked && !answer);
    Clock(dut);

    // The models hear the same.
    directions.LookUpAndTrain(pc);
    jumps.LookUpAndLearn(pc);
    if (old.insn.kind == kBranch) directions.Retire(old.pc, old.taken, old.wrong);
    if (old.wrong && IsIndirect(old.insn.kind))
      jumps.learn = {true, old.guess, old.count.indirect, old.next};
    returns.Move();
    for (int i = 0; i < window.commits; i++) {
      const Op& op = window.items[size_t(i)].op;
      returns.Commit(op.returns, IsCall(op.insn.kind));
    }
    if (trap) {
      Jpred::Count to = jumps.now;
      for (const auto& x : window.items)
        if (x.op.numbered) {
          to = x.op.count;
          break;
        }
      jumps.GoBack(to);
      returns.now = returns.committed;
      directions.GoBack(directions.mem, false, false);
      if (!window.items.empty()) program = window.items.front().op.before;
      pc = trap_pc;
    } else if (flush) {
      const Kind k = back.insn.kind;
      jumps.GoBack(jumps.Behind(back.count, back.taken, back.next, IsCall(k), k == kReturn, IsIndirect(k)));
      directions.GoBack(back.branch, k == kBranch, back.taken);
      returns.now = back.returns;
      program = back.after;
      pc = back.next;
    }
    window.Apply();
    if (trap || flush) return;
    if (give1) pc = Hand(pc, taken1, to1);
    if (give2) pc = Hand(pc2, taken2, to2);
    pairs += give2;
    const Insn& last = give2 ? two : one;
    const uint64_t at = give2 ? pc2 : pc2 - uint64_t(one.length);
    if (give1)
      jumps.HandOver(give2 ? taken2 : taken1, IsCall(last.kind), last.kind == kReturn, IsIndirect(last.kind),
                     at + uint64_t(last.length));
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Bench b;
  auto* dut = b.dut = new Vslop_fetch;
  b.Write();
  dut->clk_i = dut->rst_ni = 0;
  dut->boot_pc_i = 0;
  dut->go_i = dut->flush_jump_i = dut->allow_i = dut->page_allow_i = dut->irsp_wide_i = 1;
  dut->fault_i = dut->fault_page_i = dut->inval_i = dut->block_i = 0;
  dut->trap_i = dut->flush_i = dut->commit_i = dut->commit_wrong_i = dut->calls_i = 0;
  dut->room1_i = dut->room2_i = dut->pa_ok_i = dut->ireq_ready_i = dut->irsp_valid_i = 0;
  for (int i = 0; i < 4; i++) Clock(dut);
  dut->rst_ni = 1;

  // Percent: commits, branches find out, traps, decode has no room.
  static const int mixes[][4] = {{90, 90, 0, 0},  {90, 60, 0, 5}, {60, 90, 1, 10}, {95, 95, 1, 0},
                                 {40, 40, 2, 20}, {80, 30, 5, 0}, {20, 90, 0, 0},  {90, 90, 15, 0}};
  for (int round = 0; round < 5; round++)
    for (const auto& m : mixes)
      for (int i = 0; i < 40000; i++) b.Cycle(m[0], m[1], m[2], m[3]);
  Check("wrong guesses and traps of every kind", 0, b.window.Reached(), 1);
  Happened("instructions", b.given);
  Happened("cycles with two of them", b.pairs);
  Happened("indirect jumps with a guess", b.jumps_guessed);
  Happened("returns guessed right", b.returns_right);
  return Finish(dut, "fetch");
}
