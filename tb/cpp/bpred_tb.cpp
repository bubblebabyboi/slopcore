// Slopcore in-house core: testbench of slop_bpred against the C++ predictor
// of the core model (tools/core-model/bpred.h).
//
// A small model of the pipeline (IF hands over up to two instructions, a
// queue of two in ID, EX, MEM, WB) runs made-up code: every address holds
// an instruction, given by a hash of the address. Branches follow patterns
// the tables can learn, so the entries are used. Wrong guesses run into
// wrong code until EX sees them; other instructions restart fetch from EX
// or trap in WB; an interrupt takes the place of an instruction in ID, and
// what follows it moves on until it traps; ID, EX and MEM wait at random. In every cycle the RTL must
// give the same guesses as the model, for the branches of that cycle and for
// random other addresses. A history that is not restored exactly, or an
// entry that learns something else, shows as another guess.
//
// Built with -DANY_ORDER it does the same for the out-of-order core: there
// ooo_window.h stands behind IF. Wrong guesses come to light in any order, also
// inside a path that is wrong itself, together with a commit or a trap, and
// with up to 16 branches and JALR on their way. With -DSMALL_BPRED the
// predictor has two tables of 32 entries to exercise more collisions.

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>

#include "verilated.h"
#include "verilated_cov.h"
#include "Vslop_bpred.h"
#include "bpred.h"
#include "ooo_window.h"

#ifdef ANY_ORDER
constexpr bool kAnyOrder = true;
#else
constexpr bool kAnyOrder = false;
#endif

#ifdef SMALL_BPRED
constexpr size_t kEntries = 32;
constexpr BpredTables kShape = kTwoTables;
#else
constexpr size_t kEntries = 8192;
constexpr BpredTables kShape = kFourTables;
#endif

enum Kind { kPlain, kBranch, kJump, kRestart, kTrap };

struct Slot {
  bool valid = false;
  Kind kind = kPlain;
  uint64_t pc = 0;
  bool guess = false;
};

// What waits in ooo_window.h.
struct Op {
  bool numbered = false, wrong = false;
  bool branch = false;                // else a JALR
  uint64_t pc = 0, next_pc = 0;       // where it really goes
  bool taken = false;                 // what it really does
  int64_t no = 0;                     // the next branch before it
  uint64_t before = 0, after = 0;     // the real directions so far
};

struct Rates {        // percent
  int branch, jump, restart, trap;    // of the instructions
  int id_wait, ex_wait, mem_wait, fetch_wait;  // of the cycles
};

static std::mt19937_64 rng(0x180);
static bool chance(int percent) { return int(rng() % 100) < percent; }

static uint64_t hash(uint64_t x) {
  x = (x ^ 0x5bd1e995) * 0x9e3779b97f4a7c15u;
  x = (x ^ x >> 29) * 0xbf58476d1ce4e5b9u;
  return x ^ x >> 32;
}

struct Bench {
  Vslop_bpred* dut;
  VerilatedContext* ctx;
  Bpred ref{kEntries, kAnyOrder, 64, true, kShape};
  Rates rates;
  uint64_t code = 0;                  // which made-up code
  uint64_t size = 0;                  // of the code in bytes
  uint64_t pc = 0x80000000;
  Slot id[2], ex, mem, wb;
  int waiting = 0;                    // instructions in id
  uint64_t taken_so_far = 0;          // real directions, newest lowest
  uint64_t seen[4096] = {};           // how often each branch ran
  long cycles = 0, branches = 0, wrong = 0, pairs = 0, traps = 0, restarts = 0, fails = 0;
  bool interrupt = false;
  int on_their_way = 0;               // branches given by IF, not yet out of MEM or thrown away
  long five = 0;                      // traps with five of them
  long busy = 0;                      // two blocks waiting for lookup
  Window<Op> window;                  // kAnyOrder: instead of id to wb

  uint64_t H(uint64_t at) const { return hash(at ^ code << 40); }
  uint64_t Len(uint64_t at) const { return H(at) & 1 ? 4 : 2; }
  uint64_t Wrap(uint64_t at) const { return 0x80000000 + (at - 0x80000000) % size; }
  Kind What(uint64_t at) const {
    int r = int(H(at) >> 8 & 0xffff) % 100;
    if ((r -= rates.branch) < 0) return kBranch;
    if ((r -= rates.jump) < 0) return kJump;
    if ((r -= rates.restart) < 0) return kRestart;
    return (r -= rates.trap) < 0 ? kTrap : kPlain;
  }
  uint64_t Target(uint64_t at) const { return Wrap(0x80000000 + (H(at) >> 24) % size / 2 * 2); }

  // The real direction of the branch in EX: loops, earlier directions, or
  // nothing one could guess.
  bool Direction(uint64_t at) {
    const uint64_t h = H(at) >> 44, n = seen[at >> 1 & 4095]++;
    switch (h & 7) {
      case 0: return h >> 3 & 1;
      case 1: case 2: return n % (2 + (h >> 3 & 15)) != 0;
      case 3: return taken_so_far >> (h >> 3 & 7) & 1;
      case 4: return (taken_so_far >> (h >> 3 & 7) ^ taken_so_far >> (h >> 6 & 31)) & 1;
      case 5: return n >> (h >> 3 & 3) & 1;
      case 6: return rng() % 8 != 0;
      default: return rng() & 1;
    }
  }

  void Fail(const char* what, uint64_t at, int got, int want) {
    if (fails++ < 15)
      std::printf("FAIL %s at %llx in cycle %ld: got %d, expected %d\n", what,
                  (unsigned long long)at, cycles, got, want);
  }

  // One cycle of the out-of-order core.
  void CycleAnyOrder() {
    window.Plan(100 - rates.mem_wait, 100 - rates.ex_wait, rates.trap);
    const Op back = window.wrong >= 0 ? window.items[size_t(window.wrong)].op : Op();
    const bool trap = window.trap, restart = trap || window.wrong >= 0;
    const Op old = window.committed ? *window.committed : Op();
    dut->redirect_i = restart;
    dut->trap_i = trap;
    // Without a wrong guess, or without a commit, these mean nothing.
    dut->wrong_no_i = (window.wrong >= 0 ? window.Number(window.wrong) : int64_t(rng())) & 15;
    dut->taken_i = back.branch ? back.taken : rng() & 1;
    dut->commit_i = old.numbered;
    dut->commit_wrong_i = old.numbered ? old.wrong : rng() & 1;
    dut->oldest_i = window.oldest & 15;

    // The two instructions IF has. Any pair of addresses may be asked for.
    const uint64_t pc2 = pc + Len(pc);
    const Kind one = What(pc), two = What(pc2);
    bool guess1, guess2;
    Compare(pc2, &guess1, &guess2);
    // Keep handing over branches even when busy, to exercise back-to-back
    // delayed lookups. Fetch itself waits for the tables in this case.
    const bool waits = ref.block < ref.next;
    if (dut->busy_o != waits) Fail("lookup busy", pc, dut->busy_o, waits);
    busy += waits;
    // A restart is a JALR here, and every other jump, too.
    const auto numbered = [&](Kind k, uint64_t at) {
      return k == kBranch || k == kRestart || (k == kJump && (H(at) >> 60 & 1));
    };
    const bool n1 = numbered(one, pc), n2 = numbered(two, pc2);
    const bool leaves1 = one == kJump || one == kRestart || (one == kBranch && guess1);
    const bool leaves2 = two == kJump || two == kRestart || (two == kBranch && guess2);
    const int left = Window<Op>::kNumbers - window.numbered;
    const bool give1 = !restart && !chance(rates.fetch_wait) && window.Room() >= 2 && left > 0;
    const bool give2 = give1 && !leaves1 && !(n1 && n2) && chance(80);
    dut->give_i = give1 && one == kBranch;
    dut->give2_i = give2 && two == kBranch;
    dut->give2_taken_i = guess2;
    dut->jalr_i = (give1 && n1 && one != kBranch) || (give2 && n2 && two != kBranch);
    dut->no_i = window.Next() & 15;
    dut->no_pc_i = (give1 && n1 ? pc : pc2) >> 1 & 63;
    Clock();

    ref.LookUpAndTrain(pc);
    if (old.branch) {
      ref.Retire(old.pc, old.taken, old.wrong);
      branches++;
      wrong += old.wrong;
    }
    if (trap) {
      if (!window.items.empty()) taken_so_far = window.items.front().op.before;
      ref.GoBack(ref.mem, false, false);
      pc = Target(rng());
    } else if (restart) {
      taken_so_far = back.after;
      ref.GoBack(back.no, back.branch, back.taken);
      pc = back.next_pc;
      restarts += !back.branch;
    }
    window.Apply();
    if (give1) pc = Hand(pc, one, n1, guess1);
    if (give2) pc = Hand(pc2, two, n2, guess2);
    pairs += give2 && n1 + n2;
    cycles++;
  }
  // IF hands over an instruction. Where it goes on.
  uint64_t Hand(uint64_t at, Kind kind, bool numbered, bool guess) {
    Op op;
    op.numbered = numbered;
    op.branch = kind == kBranch;
    op.pc = at;
    op.no = ref.next;
    op.before = op.after = taken_so_far;
    uint64_t to = kind == kJump || kind == kRestart || (op.branch && guess) ? Target(at) : Wrap(at + Len(at));
    op.next_pc = to;
    if (op.branch) {
      op.taken = Direction(at);
      op.wrong = op.taken != guess;
      op.after = taken_so_far = taken_so_far << 1 | op.taken;
      op.next_pc = op.taken ? Target(at) : Wrap(at + Len(at));
      ref.Give(guess);
    } else if (numbered && chance(20)) {
      op.wrong = true;
      op.next_pc = Target(rng());
    }
    window.Give(op);
    return to;
  }

  // IF asks for the guesses at pc and behind it, and at a random address.
  void Compare(uint64_t pc2, bool* guess1, bool* guess2) {
    const uint64_t other = rng() & 0xffff;
    const int at = Len(pc) == 4;
    const bool br = What(pc) == kBranch;
    dut->pc_i = pc >> 1 & 0x7fff;
    dut->br_i = br;
    dut->pc2_i = uint32_t((pc2 >> 1 & 63) << 6 * at | (other >> 1 & 63) << 6 * !at);
    dut->eval();
    *guess1 = ref.Guess(pc), *guess2 = ref.Guess(pc2, br);
    if (dut->taken_o != *guess1) Fail("first guess", pc, dut->taken_o, *guess1);
    if ((dut->taken2_o >> at & 1) != *guess2)
      Fail("second guess", pc2, dut->taken2_o >> at & 1, *guess2);
    if ((dut->taken2_o >> !at & 1) != ref.Guess(other, br))
      Fail("guess elsewhere", other, dut->taken2_o >> !at & 1, ref.Guess(other, br));
  }
  void Clock() {
    dut->eval();
    dut->clk_i = 1;
    dut->eval();
    ctx->timeInc(1);
    dut->clk_i = 0;
    dut->eval();
    ctx->timeInc(1);
  }

  // One cycle of the in-order core.
  void Cycle() {
    // What moves in this cycle.
    const bool trap = wb.valid && wb.kind == kTrap;
    const bool mem_go = !chance(rates.mem_wait);
    const bool ex_go = mem_go && !trap && !chance(rates.ex_wait);
    const bool done = ex.valid && ex_go;
    BpredIn in;
    in.pc = pc;
    in.mem_go = mem_go;
    in.mem_pc = mem.pc;
    in.trap = trap;
    bool restart = trap;
    uint64_t to = Target(wb.pc ^ 0x55554);
    if (done && ex.kind == kBranch) {
      in.done = true;
      in.taken = Direction(ex.pc);
      in.wrong = in.taken != ex.guess;
      taken_so_far = taken_so_far << 1 | in.taken;
      branches++;
      wrong += in.wrong;
      restart |= in.wrong;
      to = in.taken ? Target(ex.pc) : ex.pc + Len(ex.pc);
    } else if (done && ex.kind == kRestart) {
      restart = true;
      restarts++;
      to = Target(ex.pc);
    }
    traps += trap;
    five += trap && on_their_way == 5;
    if (mem_go && !trap) on_their_way -= mem.valid && mem.kind == kBranch;
    in.redirect = restart;
    // Without a branch in EX these mean nothing.
    dut->done_i = in.done;
    dut->taken_i = in.done ? in.taken : rng() & 1;
    dut->wrong_i = in.done ? in.wrong : rng() & 1;
    dut->redirect_i = restart;
    dut->trap_i = trap;
    dut->mem_go_i = mem_go;
    dut->mem_pc_i = mem.pc >> 1 & 63;

    // ID issues its older instruction, or both if one is plain; IF fills up.
    Slot issue;
    if (ex_go && waiting && !chance(rates.id_wait)) {
      issue = id[0];
      int leave = 1;
      if (waiting == 2 && chance(50) && (id[0].kind == kPlain || id[1].kind == kPlain)) {
        if (id[0].kind == kPlain) issue = id[1];
        leave = 2;
      }
      // An interrupt; it may take the next ones too, until its trap.
      interrupt = rates.trap && chance(interrupt ? 50 : 3);
      if (interrupt) {
        issue = id[0];
        issue.kind = kTrap;
        leave = 1;
      }
      waiting -= leave;
      if (waiting) id[0] = id[1];
    }
    const int room = restart || chance(rates.fetch_wait) ? 0 : 2 - waiting;

    // The two instructions IF has. Any pair of addresses may be asked for.
    const uint64_t pc2 = pc + Len(pc);
    const Kind one = What(pc), two = What(pc2);
    const bool br = one == kBranch;
    bool guess1, guess2;
    Compare(pc2, &guess1, &guess2);

    const bool leaves1 = one == kJump || (br && guess1);
    const bool leaves2 = two == kJump || (two == kBranch && guess2);
    const bool give1 = room >= 1, give2 = room == 2 && !leaves1 && chance(80);
    dut->give_i = give1 && br;
    dut->give2_i = give2 && two == kBranch;
    dut->give2_taken_i = guess2;
    Clock();
    ref.Clock(in);
    if (give1 && br) ref.Give(guess1);
    if (give2 && two == kBranch) ref.Give(guess2);
    pairs += give1 && br && give2 && two == kBranch;
    on_their_way += (give1 && br) + (give2 && two == kBranch);

    // The pipeline registers.
    if (trap) {
      mem.valid = wb.valid = ex.valid = false;
    } else if (mem_go) {
      wb = mem;
      mem = ex;
      mem.valid = done;
      if (ex_go) ex = restart ? Slot() : issue;
    }
    if (restart) {
      waiting = 0;
      on_their_way = mem.valid && mem.kind == kBranch;
      interrupt = false;
    }
    if (give1) id[waiting++] = {true, one, pc, guess1};
    if (give2) id[waiting++] = {true, two, pc2, guess2};
    if (restart) pc = to;
    else if (give2) pc = Wrap(leaves2 ? Target(pc2) : pc2 + Len(pc2));
    else if (give1) pc = Wrap(leaves1 ? Target(pc) : pc2);
    cycles++;
  }
};

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  const char* cov_path = std::getenv("COV_FILE");
  Bench b;
  b.ctx = &context;
  b.dut = new Vslop_bpred{&context};
  b.dut->rst_ni = 0;
  for (int i = 0; i < 4; i++) {
    b.dut->clk_i = i & 1;
    b.dut->eval();
  }
  b.dut->clk_i = 0;
  b.dut->eval();
  b.dut->rst_ni = 1;
  b.dut->eval();

  // From straight-line speed to a pipeline that hardly moves, without and
  // with traps and restarts; from tight loops to code larger than a table.
  const Rates mixes[] = {
      {30, 5, 0, 0, 0, 0, 0, 0},     {60, 5, 0, 0, 10, 0, 0, 0},   {25, 10, 2, 0, 20, 5, 10, 10},
      {50, 5, 3, 3, 20, 10, 20, 10}, {25, 5, 5, 5, 50, 30, 50, 50}, {80, 0, 5, 5, 5, 5, 5, 5},
  };
  const uint64_t sizes[] = {64, 512, 4096, 1 << 17};
  int run = 0;
  for (int round = 0; round < 4; round++)
    for (const Rates& r : mixes)
      for (uint64_t size : sizes) {
        b.rates = r;
        b.size = size;
        b.code = ++run;
        const long before = b.branches, wrong = b.wrong;
        for (int i = 0; i < 40000; i++) kAnyOrder ? b.CycleAnyOrder() : b.Cycle();
        if (round == 0)
          std::printf("  %3d%% branches, %6llu bytes: %6ld branches, %5.1f%% guessed wrong\n", r.branch,
                      (unsigned long long)size, b.branches - before,
                      100.0 * double(b.wrong - wrong) / double(b.branches - before + 1));
      }
  if (cov_path) context.coveragep()->write(cov_path);
  if (kAnyOrder) b.traps = b.window.traps;
  const bool reached = b.pairs > 10000 && b.restarts > 10000 &&
                       (kAnyOrder ? b.window.Reached() && b.busy > 1000 : b.traps > 10000 && b.five > 1000);
  std::printf("BPRED TB %s: %ld cycles, %ld branches, %ld guessed wrong, %ld pairs, %ld traps "
              "(%ld with five branches on their way), %ld restarts, %ld fails\n",
              b.fails || !reached ? "FAIL" : "PASS", b.cycles, b.branches, b.wrong, b.pairs, b.traps,
              b.five, b.restarts, b.fails);
  delete b.dut;
  return b.fails || !reached;
}
