// Slopcore in-house core: testbench of slop_jpred against the C++ predictor
// of the core model (tools/core-model/jpred.h).
//
// A small model of the pipeline (IF hands over up to two instructions, a
// queue of two in ID, EX, MEM, WB) runs made-up code: every address holds
// an instruction, given by a hash of the address. Calls push a real stack of
// return addresses, so returns go where they should, except some that leave
// several calls at once. Indirect jumps go to one place, to one that depends
// on the jumps before, or to any. Wrong guesses run into wrong code, with
// calls and returns of its own, until EX sees them; other instructions
// restart fetch from EX or trap in WB; ID, EX and MEM wait at random. In every
// cycle the RTL must give the same guesses as the model. A path or a number that
// is not restored exactly shows as another guess.
//
// Traps and restarts often go to another privilege level, and some write satp. All
// levels run the same code at the same addresses, each with its own calls: so the
// tables are full of targets that would fit, if somebody else had not put them there.
//
// Built with -DANY_ORDER it does the same for the out-of-order core, with
// ooo_window.h behind IF instead of the pipeline. Its return stack is compared
// with returns.h of the core model, which is always restored exactly.

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <string>
#include <vector>

#include "verilated.h"
#include "verilated_cov.h"
#include "Vslop_jpred.h"
#include "jpred.h"
#include "ooo_window.h"
#include "returns.h"

#ifdef ANY_ORDER
constexpr bool kAnyOrder = true;
#else
constexpr bool kAnyOrder = false;
#endif

enum Kind { kPlain, kBranch, kJump, kCall, kReturn, kIndirect, kIndirectCall, kRestart, kTrap };

struct Slot {
  bool valid = false;
  Kind kind = kPlain;
  uint64_t pc = 0;
  bool guess = false;                 // IF went on somewhere else, to
  uint64_t to = 0;
};

struct Rates {        // percent
  int branch, jump, call, indirect, restart, trap;  // of the instructions
  int id_wait, ex_wait, mem_wait, fetch_wait;       // of the cycles
};

static std::mt19937_64 rng(0x182);
static bool chance(int percent) { return int(rng() % 100) < percent; }

static uint64_t hash(uint64_t x) {
  x = (x ^ 0x5bd1e995) * 0x9e3779b97f4a7c15u;
  x = (x ^ x >> 29) * 0xbf58476d1ce4e5b9u;
  return x ^ x >> 32;
}

static bool Is(Kind k, Kind a, Kind b) { return k == a || k == b; }
static bool IsIndirect(Kind k) { return Is(k, kIndirect, kIndirectCall); }
static bool IsJalr(Kind k) { return IsIndirect(k) || k == kReturn; }
static bool IsCall(Kind k) { return Is(k, kCall, kIndirectCall); }

// The program's own state: its stack, and a hash of the last real targets.
struct Program {
  std::vector<uint64_t> calls;
  uint64_t jumps = 0;
};

// What waits in ooo_window.h.
struct Op {
  bool numbered = false, wrong = false;
  Slot slot;                          // what IF did with it
  uint64_t next = 0;                  // where it really goes
  Program before, after;
  Jpred::Count count;                 // before it
  Returns::View returns;              // behind it
};

struct Bench {
  Vslop_jpred* dut;
  VerilatedContext* ctx;
  Jpred ref{8, Jpred::kIndexBits, kAnyOrder};
  Rates rates;
  uint64_t code = 0;                  // which made-up code
  uint64_t size = 0;                  // of the code in bytes
  uint64_t base = 0;                  // where it lies
  uint64_t pc = 0;
  Slot id[2], ex, mem, wb;
  int waiting = 0;                    // instructions in id
  Program program;
  Program others[4];                  // of the other levels, as they left it
  int level = 3, next_level = 3;      // in this cycle and in the next one
  bool satp = false, next_satp = false;   // it was written in the last cycle, it is in this one
  bool fresh = false;                 // the first cycle of another level, or with another satp
  Window<Op> window;                  // kAnyOrder: instead of id to wb
  Returns stack;                      // and instead of that of ref
  long cycles = 0, returns = 0, wrong_returns = 0, jumps = 0, wrong_jumps = 0, repairs = 0,
       traps = 0, restarts = 0, fails = 0, levels = 0, writes = 0, refused = 0, unknown = 0;

  uint64_t H(uint64_t at) const { return hash(at ^ code << 40); }
  uint64_t Len(uint64_t at) const { return H(at) & 1 ? 4 : 2; }
  uint64_t Wrap(uint64_t at) const { return base + (at - base) % size; }
  Kind What(uint64_t at) const {
    int r = int(H(at) >> 8 & 0xffff) % 100;
    if ((r -= rates.branch) < 0) return kBranch;
    if ((r -= rates.jump) < 0) return kJump;
    if ((r -= rates.call) < 0) return kCall;
    if ((r -= rates.call) < 0) return kReturn;
    if ((r -= rates.indirect) < 0) return H(at) & 2 ? kIndirect : kIndirectCall;
    if ((r -= rates.restart) < 0) return kRestart;
    return (r -= rates.trap) < 0 ? kTrap : kPlain;
  }
  uint64_t Target(uint64_t h) const { return base + (h >> 24) % size / 2 * 2; }

  // Where the instruction in EX really goes.
  uint64_t Next(const Slot& s) {
    const uint64_t h = H(s.pc), next = Wrap(s.pc + Len(s.pc));
    switch (s.kind) {
      case kBranch: return rng() % 4 < (h >> 44 & 3) ? Target(h) : next;
      case kJump: case kCall: return Target(h);
      case kReturn: {
        std::vector<uint64_t>& calls = program.calls;
        for (int leave = chance(3) ? int(rng() % 4) : 0; leave > 0 && calls.size() > 1; leave--)
          calls.pop_back();
        if (calls.empty()) return Target(h);
        const uint64_t to = calls.back();
        calls.pop_back();
        return to;
      }
      case kIndirect: case kIndirectCall:
        if ((h >> 44 & 3) == 0) return Target(h);
        if ((h >> 44 & 3) == 1) return Target(hash(h ^ rng() % 4));
        return Target(hash(h ^ program.jumps % 5));
      default: return next;
    }
  }

  void Fail(const char* what, uint64_t got, uint64_t want) {
    if (fails++ < 15)
      std::printf("FAIL %s in cycle %ld: got %llx, expected %llx\n", what, cycles,
                  (unsigned long long)got, (unsigned long long)want);
  }

  uint64_t Return() const { return kAnyOrder ? stack.Guess() : ref.Return(); }

  // What IF does with an instruction: where it goes on.
  Slot Guess(uint64_t at) const {
    Slot s = {true, What(at), at, false, 0};
    const uint64_t to = Target(H(at));
    if (s.kind == kBranch) s.guess = H(at) >> 46 & 1, s.to = to;
    else if (Is(s.kind, kJump, kCall)) s.guess = true, s.to = to;
    else if (s.kind == kReturn && Return()) s.guess = true, s.to = Return();
    else if (IsIndirect(s.kind) && ref.known) s.guess = true, s.to = ref.to;
    if (!s.guess) s.to = Wrap(at + Len(at));
    return s;
  }

  // The instruction runs: where it goes, and what that does to the program.
  uint64_t Run(const Slot& s) {
    const uint64_t next = Next(s);
    if (IsCall(s.kind)) program.calls.push_back(Wrap(s.pc + Len(s.pc)));
    if (program.calls.size() > 40) program.calls.erase(program.calls.begin());
    if (IsIndirect(s.kind)) program.jumps = hash(program.jumps % 5 ^ next);
    return next;
  }
  bool Taken(const Slot& s, uint64_t next) const {
    return s.kind != kBranch ? s.kind > kBranch && s.kind < kRestart : next != Wrap(s.pc + Len(s.pc));
  }
  void Count(const Slot& s, bool wrong) {
    if (s.kind == kReturn) returns++, wrong_returns += wrong;
    if (IsIndirect(s.kind)) jumps++, wrong_jumps += wrong;
  }

  // Fetch starts again: maybe at another level, or with another satp.
  void PlanLevel(bool restart) {
    static constexpr int kLevels[] = {0, 1, 3};
    next_level = restart && chance(15) ? kLevels[rng() % 3] : level;
    next_satp = restart && chance(4);
    dut->priv_i = level;
    dut->satp_i = next_satp;
  }
  // The end of the cycle.
  void NextLevel() {
    fresh = next_satp || next_level != level;
    writes += next_satp;
    if (next_level != level) {
      levels++;
      others[level] = program;
      program = others[next_level];
    }
    level = next_level;
    satp = next_satp;
  }

  // The guesses, and what IF hands over in this cycle: one, or none.
  void Compare() {
    dut->eval();
    const auto full = [](uint64_t va) { return Jpred::Kept(va << 1); };
    if (!fresh) {                     // else nobody asks
      if (dut->ret_known_o != (Return() != 0)) Fail("a return", dut->ret_known_o, Return());
      else if (Return() && full(dut->ret_o) != Return()) Fail("return", full(dut->ret_o), Return());
      unknown += !Return();
    }
    refused += ref.looking && ref.look.refused;
    if (dut->known_o != ref.known) Fail("a guess", dut->known_o, ref.known);
    else if (ref.known && full(dut->to_o) != ref.to) Fail("jump", full(dut->to_o), ref.to);
  }
  void Clock() {
    dut->clk_i = 1;
    dut->eval();
    ctx->timeInc(1);
    dut->clk_i = 0;
    dut->eval();
    ctx->timeInc(1);
  }

  // One cycle of the out-of-order core.
  void CycleAnyOrder() {
    window.Plan(100 - rates.mem_wait, 100 - rates.ex_wait, rates.trap);
    const Op back = window.wrong >= 0 ? window.items[size_t(window.wrong)].op : Op();
    const Op old = window.committed ? *window.committed : Op();
    const bool trap = window.trap, restart = trap || window.wrong >= 0;
    const bool taken = Taken(back.slot, back.next);
    dut->redirect_i = restart;
    dut->trap_i = trap;
    PlanLevel(trap);
    // Without a wrong guess these mean nothing.
    dut->wrong_no_i = (window.wrong >= 0 ? window.Number(window.wrong) : int64_t(rng())) & 15;
    dut->ex_jump_i = back.numbered ? taken : rng() & 1;
    dut->ex_to_i = (back.numbered && taken ? back.next : rng()) >> 1 & 0x3fffffffff;
    dut->none_i = !window.numbered;
    dut->oldest_i = window.oldest & 15;
    dut->commit_i = old.numbered;
    dut->commit_wrong_i = old.wrong;
    dut->calls_i = 0;
    for (int i = 0; i < window.commits; i++)
      if (window.items[size_t(i)].op.slot.kind == kCall) dut->calls_i |= 1 << i;

    const bool give1 = !restart && !fresh && !chance(rates.fetch_wait) && window.Room() >= 2 &&
                       window.numbered < Window<Op>::kNumbers && stack.Room();
    const auto numbered = [](Kind k) { return k == kBranch || k == kReturn || IsIndirect(k); };
    const Slot one = Guess(pc), two = Guess(Wrap(pc + Len(pc)));
    const bool give2 = give1 && !one.guess && !IsJalr(one.kind) &&
                       !(numbered(one.kind) && numbered(two.kind)) && chance(80);
    const Slot last = give2 ? two : give1 ? one : Slot();
    const uint64_t after = IsCall(last.kind) ? Wrap(last.pc + Len(last.pc)) : rng();
    dut->pc_i = pc >> 1 & 0x3ffff;
    dut->jump_i = last.guess;
    dut->call_i = IsCall(last.kind);
    dut->after_i = after >> 1 & 0x3fffffffff;
    dut->ret_i = last.kind == kReturn;
    dut->ind_i = IsIndirect(last.kind);
    dut->give_i = (give1 && numbered(one.kind)) || (give2 && numbered(two.kind));
    dut->no_i = window.Next() & 15;
    Compare();
    Clock();

    const int64_t pops = ref.now.pops;
    stack.Move();
    if (fresh) {
      ref.Enter(level, satp);
      stack.Enter(level, satp);
    }
    ref.LookUpAndLearn(pc);
    for (int i = 0; i < window.commits; i++) {
      const Op& op = window.items[size_t(i)].op;
      stack.Commit(op.returns, IsCall(op.slot.kind));
    }
    if (old.numbered) Count(old.slot, old.wrong);
    if (old.wrong && IsIndirect(old.slot.kind))
      ref.learn = {true, old.slot.guess, old.count.indirect, old.next};
    if (trap) {
      const Op* first = nullptr;      // the oldest one with a number
      for (const auto& x : window.items)
        if (x.op.numbered) {
          first = &x.op;
          break;
        }
      if (!window.items.empty()) program = window.items.front().op.before;
      ref.GoBack(Jpred::Count(first ? first->count : ref.now));
      stack.now = stack.committed;
      pc = Target(rng());
    } else if (restart) {
      program = back.after;
      const Kind k = back.slot.kind;
      ref.GoBack(ref.Behind(back.count, taken, back.next, IsCall(k), k == kReturn, IsIndirect(k)));
      stack.now = back.returns;
      pc = back.next;
      restarts++;
    }
    repairs += restart && pops != ref.now.pops;
    window.Apply();
    if (give1) Hand(one, numbered(one.kind));
    if (give2) Hand(two, numbered(two.kind));
    if (give1) pc = last.to;
    if (!restart)
      ref.HandOver(last.guess, IsCall(last.kind), last.kind == kReturn, IsIndirect(last.kind), after);
    NextLevel();
    cycles++;
  }
  void Hand(const Slot& s, bool numbered) {
    Op op;
    op.numbered = numbered;
    op.slot = s;
    op.before = program;
    op.next = Run(s);
    op.after = program;
    op.wrong = numbered && (s.kind == kBranch ? Taken(s, op.next) != s.guess : op.next != s.to);
    op.count = ref.now;
    stack.Hand(IsCall(s.kind), s.kind == kReturn, Jpred::Kept(Wrap(s.pc + Len(s.pc))));
    op.returns = stack.now;
    window.Give(op);
  }

  // Directed cases for the return stack. What the returns have to say is written
  // down here, without a model.
  int64_t next_no = 0, oldest_no = 0;
  // One cycle: IF hands over a branch, a call or a return, or nothing. Gives back
  // where a return goes, 0 if nobody knows.
  uint64_t Step(Kind kind, uint64_t after = 0, int calls = 0) {
    dut->pc_i = dut->ex_jump_i = dut->ex_to_i = dut->wrong_no_i = dut->ind_i = 0;
    dut->commit_i = dut->commit_wrong_i = dut->redirect_i = dut->trap_i = dut->satp_i = 0;
    dut->jump_i = Is(kind, kCall, kReturn);
    dut->priv_i = level;
    dut->call_i = kind == kCall;
    dut->after_i = after >> 1;
    dut->ret_i = kind == kReturn;
    dut->give_i = Is(kind, kBranch, kReturn);
    dut->no_i = next_no & 15;
    dut->none_i = next_no == oldest_no;
    dut->oldest_i = oldest_no & 15;
    dut->calls_i = calls;             // direct calls that commit, by lane
    dut->eval();
    const uint64_t to = dut->ret_known_o ? Jpred::Kept(dut->ret_o << 1) : 0;
    next_no += dut->give_i;
    Clock();
    return to;
  }
  // Fetch starts again: behind number `wrong`, or without it because of a trap.
  void GoBack(int64_t wrong = -1, bool writes_satp = false) {
    Step(kPlain);                     // sets everything to nothing
    dut->satp_i = writes_satp;
    dut->redirect_i = 1;
    dut->trap_i = wrong < 0;
    dut->wrong_no_i = wrong & 15;
    dut->eval();
    Clock();
    next_no = wrong < 0 ? oldest_no : wrong + 1;
  }
  // The same because of a trap, to another level or with a write to satp.
  void Enter(int to, bool writes_satp) {
    GoBack(-1, writes_satp);
    level = to;
    Step(kPlain);
  }
  void CheckReturn(const std::string& behind, uint64_t want) {
    const uint64_t got = Step(kReturn);
    if (got != want) Fail(("return behind " + behind).c_str(), got, want);
  }
  // Four calls, `old` of them commit. A branch, or none. Then `path`, by bits a
  // call or a return, that has to leave nothing behind.
  void ThrowAway(int old, int length, unsigned path, bool trap, bool branch) {
    const uint64_t base = 0x1000;
    std::string name = trap ? "a trap and" : "the wrong path";
    for (int i = 0; i < length; i++) name += path >> i & 1 ? " call" : " return";
    GoBack();
    for (int i = 0; i < 4; i++) Step(kCall, base + 16 * uint64_t(i));
    for (int i = 0; i < old; i += 2) Step(kPlain, 0, old - i >= 2 ? 3 : 1);
    const int64_t no = next_no;
    if (branch) Step(kBranch);
    for (int i = 0; i < length; i++) Step(path >> i & 1 ? kCall : kReturn, 0x9000 + 16 * uint64_t(i));
    GoBack(trap ? -1 : no);
    for (int i = trap ? old : 4; i-- > 0;) CheckReturn(name, base + 16 * uint64_t(i));
  }
  void ReturnStack() {
    // Every path of up to eight. Among them those that found #326: "return, return,
    // call" lost a lower entry, and "call, return, return, call" the newest one.
    for (int old = 0; old <= 4; old++)
      for (int length = 0; length <= 8; length++)
        for (unsigned path = 0; path < 1u << length; path++) {
          ThrowAway(old, length, path, false, true);
          ThrowAway(old, length, path, true, true);
          ThrowAway(old, length, path, true, false);
        }
    // A call has moved to the stack of 8 and the 32nd one behind it has its place in
    // the ring, while the one above it has not moved yet.
    GoBack();
    Step(kCall, 0x1000);
    for (int i = 0; i < 30; i++) Step(kCall, 0x9000), Step(kReturn);
    Step(kCall, 0x2000);
    for (int i = 0; i < 16; i++) Step(kPlain, 0, i ? 3 : 1);
    for (int i = 0; i < 32; i++) Step(kPlain);
    Step(kCall, 0x3000);
    for (uint64_t want : {0x3000, 0x2000, 0x1000}) CheckReturn("a place that is taken again", want);
    // As many calls in the ring as it holds, 32. The last one returns `wait` cycles
    // after they have committed, in one of these runs just when it has moved. Then
    // another call takes the place of the first one. With `early` there are 33: the
    // first one commits that many cycles before the last one takes its place. One
    // cycle would not be enough, it has not moved by then.
    for (int early : {0, 2, 3, 4, 5})
      for (int wait = 0; wait < 32; wait++) {
        GoBack();
        Step(kCall, 0x1000);
        for (int i = 0; i < (early ? 31 : 30); i++) Step(kCall, 0x9000), Step(kReturn);
        for (int i = 0; i < early; i++) Step(kPlain, 0, i == 0);
        Step(kCall, 0x2000);
        for (int i = 0; i < 16; i++) Step(kPlain, 0, 3);
        for (int i = 0; i < wait; i++) Step(kPlain);
        const std::string name = "a full ring " + std::to_string(early) + " " + std::to_string(wait);
        CheckReturn(name, 0x2000);
        Step(kCall, 0x3000);
        for (uint64_t want : {0x3000, 0x1000}) CheckReturn(name, want);
        for (int i = 0; i < 32; i++) Step(kPlain);
      }
    // More calls on their way than there is room for. A trap still goes back to
    // the last one that has committed, and once all have, the last eight are there.
    GoBack();
    for (int i = 0; i < 8; i++) Step(kCall, 0x1000 + 16 * uint64_t(i));
    for (int i = 0; i < 4; i++) Step(kPlain, 0, 3);
    for (int i = 0; i < 44; i++) Step(kCall, 0x9000);
    GoBack();
    for (int i = 8; i-- > 0;) CheckReturn("too many calls and a trap", 0x1000 + 16 * uint64_t(i));
    GoBack();
    for (int i = 0; i < 44; i++) Step(kCall, 0x1000 + 16 * uint64_t(i));
    for (int i = 0; i < 22; i++) Step(kPlain, 0, 3);
    for (int i = 0; i < 44; i++) Step(kPlain);
    for (int i = 44; i-- > 36;) CheckReturn("too many calls", 0x1000 + 16 * uint64_t(i));
  }

  // Calls commit, and `wait` cycles later another level runs, or another satp counts.
  // It must not see them. Back at the first level they are there, but for some that had
  // no time to move.
  void Levels() {
    for (int from : {0, 1, 3})
      for (int to : {0, 1, 3})
        for (int calls = 1; calls <= 8; calls++)
          for (int wait = 0; wait <= 8; wait++) {
            const std::string name = "level " + std::to_string(from) + ", then " + std::to_string(to);
            Enter(from, true);
            for (int i = 0; i < calls; i++) Step(kCall, 0x1000 + 16 * uint64_t(i));
            for (int i = 0; i < calls; i += 2) Step(kPlain, 0, calls - i >= 2 ? 3 : 1);
            for (int i = 0; i < wait; i++) Step(kPlain);
            Enter(to, to == from);
            for (int i = 0; i < 9; i++) CheckReturn(name, 0);
            GoBack();                 // none of them commits
            Step(kCall, 0x5000);
            CheckReturn(name + ", its own call", 0x5000);
            Step(kPlain, 0, 1);       // the call commits, the return never does
            for (int i = 0; i < 4; i++) Step(kPlain);
            if (to == from) continue;
            Enter(from, false);
            for (int i = calls; i-- > 0;) {
              const uint64_t want = 0x1000 + 16 * uint64_t(i), got = Step(kReturn);
              if (got != want && (got || wait >= calls)) Fail((name + " and back").c_str(), got, want);
            }
            Enter(to, false);
            CheckReturn(name + " twice", 0x5000);
            for (int again : {to, from}) {
              Enter(again, again == to);
              for (int i = 0; i < 9; i++) CheckReturn(name + ", then satp", 0);
            }
          }
    Enter(3, false);
  }

  // One cycle of the in-order core.
  void Cycle() {
    // What moves in this cycle.
    const bool trap = wb.valid && wb.kind == kTrap;
    const bool mem_go = !chance(rates.mem_wait);
    const bool ex_go = mem_go && !trap && !chance(rates.ex_wait);
    const bool done = ex.valid && ex_go;
    JpredIn in;
    in.pc = pc;
    in.mem_go = mem_go;
    in.trap = trap;
    bool restart = trap;
    uint64_t to = Target(H(wb.pc ^ 0x55554));
    if (done) {
      const uint64_t next = Run(ex);
      in.done = true;
      in.taken = Taken(ex, next);
      in.was_call = IsCall(ex.kind);
      in.was_ret = ex.kind == kReturn;
      in.was_indirect = IsIndirect(ex.kind);
      in.target = in.taken ? next : rng();
      in.guessed = ex.guess;
      in.wrong = in.taken != ex.guess || next != ex.to;
      Count(ex, in.wrong);
      if (ex.kind == kRestart) restarts++;
      if (in.wrong || ex.kind == kRestart) restart = true, to = next;
    }
    traps += trap;
    in.redirect = restart;
    // An xRET or a write to satp in EX. It does nothing if what is in MEM traps.
    PlanLevel(trap || (done && ex.kind == kRestart && !(mem.valid && mem.kind == kTrap)));

    // ID issues its older instruction, or both if one is plain; IF fills up.
    Slot issue;
    if (ex_go && waiting && !chance(rates.id_wait)) {
      issue = id[0];
      int leave = 1;
      if (waiting == 2 && chance(50) && (id[0].kind == kPlain || id[1].kind == kPlain)) {
        if (id[0].kind == kPlain) issue = id[1];
        leave = 2;
      }
      waiting -= leave;
      if (waiting) id[0] = id[1];
    }
    const int room = restart || fresh || chance(rates.fetch_wait) ? 0 : 2 - waiting;
    // No second instruction behind a jump, guessed or not.
    const Slot one = Guess(pc), two = Guess(Wrap(pc + Len(pc)));
    const bool give1 = room >= 1;
    const bool give2 = room == 2 && !one.guess && !IsJalr(one.kind) && chance(80);
    const Slot& last = give2 ? two : one;
    if (give1) {
      in.jump = last.guess;
      in.call = IsCall(last.kind);
      in.ret = last.kind == kReturn;
      in.indirect = IsIndirect(last.kind);
    }
    in.after = in.call ? Wrap(last.pc + Len(last.pc)) : rng();

    dut->pc_i = pc >> 1 & 0x3ffff;
    dut->jump_i = in.jump;
    dut->call_i = in.call;
    dut->after_i = in.after >> 1 & 0x3fffffffff;
    dut->ret_i = in.ret;
    dut->ind_i = in.indirect;
    // Without an instruction leaving EX the others mean nothing.
    dut->done_i = in.done;
    dut->ex_jump_i = in.done ? in.taken : rng() & 1;
    dut->ex_to_i = in.target >> 1 & 0x3fffffffff;
    dut->ex_call_i = in.done ? in.was_call : rng() & 1;
    dut->ex_ret_i = in.done ? in.was_ret : rng() & 1;
    dut->ex_ind_i = in.done ? in.was_indirect : rng() & 1;
    dut->ex_guessed_i = in.done ? in.guessed : rng() & 1;
    dut->ex_wrong_i = in.done ? in.wrong : rng() & 1;
    dut->redirect_i = restart;
    dut->trap_i = trap;
    dut->mem_go_i = mem_go;
    Compare();
    Clock();
    const int64_t pops = ref.now.pops;
    if (fresh) ref.Enter(level, satp);
    ref.Clock(in);
    repairs += restart && pops != ref.now.pops;

    // The pipeline registers.
    if (trap) {
      mem.valid = wb.valid = ex.valid = false;
    } else if (mem_go) {
      wb = mem;
      mem = ex;
      mem.valid = done;
      if (ex_go) ex = restart ? Slot() : issue;
    }
    if (restart) waiting = 0;
    if (give1) id[waiting++] = one;
    if (give2) id[waiting++] = two;
    if (restart) pc = to;
    else if (give1) pc = last.to;
    NextLevel();
    cycles++;
  }
};

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  const char* cov_path = std::getenv("COV_FILE");
  Bench b;
  b.ctx = &context;
  b.dut = new Vslop_jpred{&context};
  b.dut->rst_ni = 0;
  b.dut->priv_i = b.level;
  b.dut->satp_i = 0;
  b.ref.closed = 1 << Jpred::kIndexBits;
  for (int i = 0; i < 4; i++) {
    b.dut->clk_i = i & 1;
    b.dut->eval();
  }
  b.dut->clk_i = 0;
  b.dut->eval();
  b.dut->rst_ni = 1;
  b.dut->eval();

  // From straight-line speed to a pipeline that hardly moves, without and
  // with traps and restarts; from tight loops to code with more jumps than a
  // table has entries, at user, bare and kernel addresses.
  const Rates mixes[] = {
      {15, 5, 8, 8, 0, 0, 0, 0, 0, 0},      {10, 5, 15, 5, 0, 0, 10, 0, 0, 0},
      {15, 5, 6, 10, 2, 0, 20, 5, 10, 10},  {10, 2, 20, 8, 3, 3, 20, 10, 20, 10},
      {10, 5, 5, 10, 3, 3, 50, 30, 50, 50}, {0, 0, 5, 30, 3, 3, 5, 5, 5, 5},
  };
  const uint64_t sizes[] = {64, 512, 4096, 1 << 17};
  const uint64_t bases[] = {0x80000000, 0x3ffff7a000, 0xffffffff80200000};
  int run = 0;
  for (int round = 0; round < 6; round++)
    for (const Rates& r : mixes)
      for (uint64_t size : sizes) {
        b.rates = r;
        b.size = size;
        b.base = bases[run % 3];
        b.code = ++run;
        const long jumps = b.jumps, wrong_jumps = b.wrong_jumps, returns = b.returns,
                   wrong_returns = b.wrong_returns;
        for (int i = 0; i < 40000; i++) kAnyOrder ? b.CycleAnyOrder() : b.Cycle();
        if (round == 0)
          std::printf("  %6llu bytes: %5ld indirect jumps, %5.1f%% not guessed, %5ld returns, "
                      "%5.1f%% wrong\n",
                      (unsigned long long)size, b.jumps - jumps,
                      100.0 * double(b.wrong_jumps - wrong_jumps) / double(b.jumps - jumps + 1),
                      b.returns - returns,
                      100.0 * double(b.wrong_returns - wrong_returns) / double(b.returns - returns + 1));
      }
  if (kAnyOrder) b.ReturnStack();
  if (kAnyOrder) b.Levels();
  if (cov_path) context.coveragep()->write(cov_path);
  if (kAnyOrder) b.traps = b.window.traps;
  const bool reached = b.repairs > 10000 && b.traps > 10000 && b.restarts > 10000 &&
                       (!kAnyOrder || b.window.Reached()) &&
                       b.levels > 5000 && b.writes > 2000 && b.refused > 10000 && b.unknown > 10000 &&
                       b.jumps - b.wrong_jumps > 10000 && b.returns - b.wrong_returns > 10000;
  std::printf("  %ld times another level, %ld writes to satp; %ld times the tables knew a target, but of "
              "somebody else; %ld cycles in which the stack was empty\n", b.levels, b.writes, b.refused, b.unknown);
  std::printf("JPRED TB %s: %ld cycles, %ld indirect jumps, %ld not guessed, %ld returns, "
              "%ld wrong, %ld stack repairs, %ld traps, %ld restarts, %ld fails\n",
              b.fails || !reached ? "FAIL" : "PASS", b.cycles, b.jumps, b.wrong_jumps, b.returns,
              b.wrong_returns, b.repairs, b.traps, b.restarts, b.fails);
  delete b.dut;
  return b.fails || !reached;
}
