// Testbench of rename (rtl/ooo/slop_ooo_rename.sv). It plays the rest of the
// core at random: decode, queues, reorder buffer, store queue and head. The
// reference is a list of the instructions between rename and commit, oldest
// first. It says exactly what has to go in in every cycle, into which queue
// and with which places. Of the registers it only knows what must be true:
//   - a source is the register of the last instruction before it that wrote
//     this name and is still wanted, and the bank of whoever wrote it
//   - a new register is really free: no name had it after the last commit,
//     and no instruction in the list has it
//   - there is always one, so none ever gets lost
#include <algorithm>
#include <deque>
#include <set>
#include <vector>

#include "Vslop_ooo_rename.h"
#include "ooo_tb.h"

// ---- slop_ooo_pkg ----
constexpr int kLanes = 2, kWindow = 32, kRegs = 64, kBankPipe = kLanes;
constexpr int kStores = 8, kAluPlaces = 6;
enum Unit { kAlu, kBranch, kSlow, kLoad, kStore, kHead, kStop, kNone };
enum Queue { kAlu0, kAlu1, kMemQ, kSlowQ, kHeadQ, kQueues };
constexpr int kSize[kQueues] = {kAluPlaces, kAluPlaces, 8, 3, 4};
constexpr int kStopIrq = 3;

// The fields of dec_t, the first one in the highest bits.
enum Dec { dValid, dUnit, dOp, dBars, dSafe, dAlu, dUses1, dUses2, dUses3, dFp1, dFp2, dWrites, dFpd, dRs1, dRs2,
           dRs3, dRd, dUseKonst, dKonst, dOffset, dTarget, dTaken, dBranch, dPc, dHalf, dInsn, kDecFields };
constexpr int kDecBits[kDecFields] = {1, 3, 7, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 5, 5, 5, 5, 1, 64, 12, 64, 1, 4, 64, 1, 32};
constexpr int kReg = 1 + 2 + 6, kSource = 2 + kReg;       // reg_t, source_t
constexpr int kBehindDec = 2 + 6 + 4 + 3 * kSource + kReg;  // uop_t: lane, rob, store, src, dst
constexpr int kCommit = 11, kFlush = 67, kResolve = 71;
constexpr int DecLsb(int field) {
  int lsb = 0;
  for (int f = field + 1; f < kDecFields; f++) lsb += kDecBits[f];
  return lsb;
}
constexpr int kDec = DecLsb(-1), kUop = kDec + kBehindDec;

struct Reg {
  int fp = 0, bank = 0, tag = 0;
};
struct Insn {
  uint64_t f[kDecFields] = {};
  int unit() const { return int(f[dUnit]); }
  bool writes(int fp) const { return f[dWrites] && int(f[dFpd]) == fp; }
  bool has_over() const { return f[dBars] || unit() == kStop; }
};
struct InFlight {
  Insn d;
  Reg dst;
  int rob = 0, queue = -1;
  int also = -1;                      // a vset*: `queue` is that of an ALU, and it is in that of the head, too
  bool over = false;                  // its access or CSR, for a stop and for those that keep loads waiting
  uint64_t since = 0;
};
struct Inputs {
  int commits = 0;
  bool flush = false, steer = false, to_head = false, resolve = false, redirect = false, irq = false;
  int leaves[kQueues] = {};           // how many: up to two in an ALU queue, else one
  bool over = false;
  int over_rob = 0;
};

// ---- Reference ----
static Vslop_ooo_rename* dut;
static std::deque<Insn> program;      // what decode has, lane 0 first
static int shown = 0;                 // how many of them it shows
static std::deque<InFlight> window;   // oldest first
static Reg now[2][32], done[2][32];   // the register of each name: after the newest one, after the last commit
static int next_rob = 0, next_store = 0;
static std::deque<int> unwritten;     // stores that have committed but are not in the cache
static std::vector<uint64_t> freed[kQueues];  // cycles in which an instruction left
static bool wrong = false, stopped = false, first = false, filling = true;
static int stop_rob = 0;               // the stop instruction whose CSR has to be over

static struct {
  long renamed = 0, pairs = 0, one_of_two = 0, markers = 0, redone = 0, flushes = 0, flushed_full = 0,
       with_commit = 0, right_away = 0, wrong = 0, wrong_twice = 0, stops = 0, stop_left = 0, bars = 0,
       behind_bar = 0, other_over = 0, window_full = 0, no_store = 0, queue_full[kQueues] = {}, two_leave = 0, second_alu = 0,
       both_f = 0, same_name = 0, in_group = 0, com_same = 0, all_x = 0, all_f = 0, empties = 0,
       noise = 0, no_redo = 0, both = 0, both_full = 0;
} seen;

static int Places(int q) {            // free ones: a place is filled again two cycles after it was left
  int n = kSize[q];
  for (const InFlight& x : window) n -= x.queue == q || x.also == q;
  for (uint64_t t : freed[q]) n -= t + 2 > cycle;
  return n;
}
static int OldestStore() {            // mem_left_t.store
  if (!unwritten.empty()) return unwritten.front();
  int stores = 0;
  for (const InFlight& x : window) stores += x.d.unit() == kStore;
  return (next_store - stores) & 15;
}

struct Expect {
  int take = 0;                       // instructions that decode gets rid of
  std::vector<InFlight> out;
};

// What goes in in this cycle. Only the registers are missing.
static Expect Rename(const Inputs& in) {
  Expect e;
  if (filling || in.flush || wrong || stopped || shown == 0) return e;
  int places[kQueues];
  for (int q = 0; q < kQueues; q++) places[q] = Places(q);
  int stores = kStores - ((next_store - OldestStore()) & 15);
  bool alu_taken[2] = {false, false}, f_taken = false;
  const bool marker = in.irq && !first;
  for (int l = 0; l < (marker ? 1 : shown); l++) {
    InFlight x;
    x.d = program[size_t(l)];
    if (marker) {
      x.d.f[dUnit] = kStop;
      x.d.f[dOp] = kStopIrq;
      for (int f : {dBars, dSafe, dAlu, dUses1, dUses2, dUses3, dWrites}) x.d.f[f] = 0;
    } else if (l == 0 && first && (x.d.unit() == kLoad || x.d.unit() == kStore)) {
      x.d.f[dUnit] = kHead;
      x.d.f[dBars] = 1;
    }
    if (int(window.size() + e.out.size()) == kWindow) {
      seen.window_full++;
      break;
    }
    const bool f = x.d.writes(1);
    if (f && f_taken) {
      seen.both_f++;
      break;
    }
    if (x.d.unit() == kStore && stores-- == 0) {
      seen.no_store++;
      break;
    }
    if (x.d.f[dAlu] && x.d.unit() == kHead) x.also = kHeadQ;
    switch (x.also >= 0 ? int(kAlu) : x.d.unit()) {
      case kAlu:
        // The emptier one, but each only once per cycle.
        x.queue = alu_taken[1] || (!alu_taken[0] && places[0] > places[1]) ? kAlu0 : kAlu1;
        break;
      case kBranch: x.queue = kAlu0; break;
      case kLoad: case kStore: x.queue = kMemQ; break;
      case kSlow: x.queue = kSlowQ; break;
      case kHead: case kStop: x.queue = kHeadQ; break;
    }
    if (x.queue == kAlu0 || x.queue == kAlu1) {
      if (alu_taken[x.queue]) {
        seen.second_alu++;
        break;
      }
      alu_taken[x.queue] = true;
    }
    if (x.queue >= 0 && places[x.queue]-- == 0) {
      seen.queue_full[x.queue]++;
      break;
    }
    if (x.also >= 0 && places[x.also]-- == 0) {
      seen.both_full++;
      break;
    }
    seen.both += x.also >= 0;
    f_taken |= f;
    seen.markers += marker;
    seen.redone += x.d.unit() == kHead && program[size_t(l)].unit() != kHead;
    e.out.push_back(x);
    if (x.d.unit() == kStop) break;
  }
  if (!marker) e.take = int(e.out.size());
  return e;
}

static bool InUse(int fp, int tag) {
  for (const Reg& r : done[fp]) if (r.tag == tag) return true;
  for (const InFlight& x : window) if (x.d.writes(fp) && x.dst.tag == tag) return true;
  return false;
}

// uop_o against what had to go in, and the registers that it brings.
static void CheckUops(Expect* e) {
  int writers[2] = {-1, -1};          // lane 1: name and class that lane 0 writes
  for (int l = 0; l < kLanes; l++) {
    const int at = l * kUop, dec = at + kBehindDec;
    const bool valid = l < int(e->out.size());
    Check("valid", l, Get(dut->uop_o, dec + DecLsb(dValid), 1), valid);
    if (!valid) continue;
    InFlight& x = e->out[size_t(l)];
    for (int f = 1; f < kDecFields; f++)
      Check("field of dec_t", f, Get(dut->uop_o, dec + DecLsb(f), kDecBits[f]), x.d.f[f]);
    if (x.queue == kAlu0 || x.queue == kAlu1)
      Check("lane", l, Get(dut->uop_o, at + kBehindDec - 2, 2), uint64_t(x.queue));
    Check("place in the reorder buffer", l, Get(dut->uop_o, at + kBehindDec - 8, 6), uint64_t(next_rob));
    Check("place in the store queue", l, Get(dut->uop_o, at + kBehindDec - 12, 4), uint64_t(next_store));
    x.rob = next_rob;
    next_rob = (next_rob + 1) % (2 * kWindow);
    if (x.d.unit() == kStore) next_store = (next_store + 1) % (2 * kStores);
    // Sources, before the own result.
    for (int s = 0; s < 3; s++) {
      const int lsb = at + kReg + s * kSource;
      const int name = int(x.d.f[dRs1 + s]), fp = s == 2 || x.d.f[dFp1 + s];
      const bool used = x.d.f[dUses1 + s] != 0;
      Check("source used", s, Get(dut->uop_o, lsb + kReg + 1, 1), used);
      // x0 is register 0, also for those who do not look at `used`.
      if (name == 0 && !fp) Check("x0", s, Get(dut->uop_o, lsb, 6), 0);
      if (!used) continue;
      const bool pair = writers[0] == name && writers[1] == fp;
      seen.in_group += pair;
      Check("source of the same group", s, Get(dut->uop_o, lsb + kReg, 1), pair);
      Check("class of a source", s, Get(dut->uop_o, lsb + 8, 1), uint64_t(fp));
      Check("bank of a source", s, Get(dut->uop_o, lsb + 6, 2), uint64_t(now[fp][name].bank));
      Check("register of a source", s, Get(dut->uop_o, lsb, 6), uint64_t(now[fp][name].tag));
    }
    if (x.d.f[dWrites]) {
      const int fp = int(x.d.f[dFpd]), name = int(x.d.f[dRd]);
      x.dst = {fp, x.queue == kAlu0 || x.queue == kAlu1 ? x.queue : kBankPipe, int(Get(dut->uop_o, at, 6))};
      Check("class of the result", l, Get(dut->uop_o, at + 8, 1), uint64_t(fp));
      Check("bank of the result", l, Get(dut->uop_o, at + 6, 2), uint64_t(x.dst.bank));
      Check("new register is x0", l, x.dst.tag == 0 && !fp, 0);
      Check("new register in use", l, InUse(fp, x.dst.tag), 0);
      seen.same_name += writers[0] == name && writers[1] == fp;
      now[fp][name] = x.dst;
      writers[0] = name;
      writers[1] = fp;
    }
    x.since = cycle;
    seen.bars += x.d.f[dBars];
    if (x.d.unit() == kLoad)           // that is the memory queue's business
      for (const InFlight& y : window) seen.behind_bar += y.d.f[dBars] && !y.over;
    if (x.d.unit() == kStop) {
      stopped = true;
      stop_rob = x.rob;
    }
    seen.stops += x.d.unit() == kStop;
    window.push_back(x);
    int given[2] = {0, 0};
    for (const InFlight& y : window) for (int c = 0; c < 2; c++) given[c] += y.d.writes(c);
    seen.all_x += given[0] == kRegs - 32;
    seen.all_f += given[1] == kRegs - 32;
  }
}

static void Drive(const Inputs& in) {
  for (int l = 0; l < kLanes; l++) {
    const bool valid = l < shown;
    for (int f = 0; f < kDecFields; f++)
      Put(dut->dec_i, l * kDec + DecLsb(f), kDecBits[f], valid ? program[size_t(l)].f[f] : rng());
    Put(dut->dec_i, l * kDec + DecLsb(dValid), 1, valid);
    // {valid, writes, fpd, rd, is_store, is_branch, is_load, is_call}
    const bool commits = l < in.commits;
    const Insn x = commits ? window[size_t(l)].d : Insn();
    uint64_t c = rng();
    if (commits)
      c = x.f[dWrites] << 10 | x.f[dFpd] << 9 | x.f[dRd] << 4 | uint64_t(x.unit() == kStore) << 3 |
          uint64_t(x.unit() == kBranch) << 2 | uint64_t(x.unit() == kLoad) << 1 | (rng() & 1);
    Put(dut->commit_i, l * (kCommit + 1), kCommit, c);
    Put(dut->commit_i, l * (kCommit + 1) + kCommit, 1, commits);
  }
  // {valid, steer, pc, to_head}
  for (int i = 0; i < kFlush; i += 32) Put(dut->flush_i, i, std::min(32, kFlush - i), rng());
  Put(dut->flush_i, 66, 1, in.flush);
  if (in.flush) {
    Put(dut->flush_i, 65, 1, in.steer);
    Put(dut->flush_i, 0, 1, in.to_head);
  }
  // {valid, branch, taken, pc, redirect}
  for (int i = 0; i < kResolve; i += 32) Put(dut->resolve_i, i, std::min(32, kResolve - i), rng());
  Put(dut->resolve_i, 70, 1, in.resolve);
  if (in.resolve) Put(dut->resolve_i, 0, 1, in.redirect);
  // {started, gone}, each [lane][place]
  Put(dut->places_i, 2 * kAluPlaces, 2 * kAluPlaces, rng());
  for (int a = 0; a < 2; a++) {
    const uint64_t one = Rnd(kAluPlaces), two = (one + 1 + Rnd(kAluPlaces - 1)) % kAluPlaces;
    Put(dut->places_i, a * kAluPlaces, kAluPlaces,
        uint64_t(in.leaves[a] > 0) << one | uint64_t(in.leaves[a] > 1) << two);
  }
  dut->mem_gone_i = in.leaves[kMemQ];
  dut->slow_gone_i = in.leaves[kSlowQ];
  dut->head_gone_i = in.leaves[kHeadQ];
  dut->left_i = IData(Rnd(128) << 4 | uint64_t(OldestStore()));  // {load, load_rob, store}
  dut->over_i = CData(uint64_t(in.over) << 6 | uint64_t(in.over ? in.over_rob : int(Rnd(64))));
  dut->irq_i = in.irq;
}

// One cycle: what goes in, the clock, what came out, and then what the others said.
static void Cycle(const Inputs& in) {
  Drive(in);
  dut->eval();
  if (filling && dut->take_o) filling = false;
  Expect e = Rename(in);
  Check("take", 0, dut->take_o, (1u << e.take) - 1);
  const bool nothing_left = window.empty() && shown == 0;
  Clock(dut);
  Check("empty", 0, dut->empty_o, nothing_left);
  seen.empties += nothing_left;

  seen.other_over += in.over && stopped && in.over_rob != stop_rob;
  if (in.over && in.over_rob == stop_rob) stopped = false;
  if (!e.out.empty())
    for (const InFlight& x : window) seen.stop_left += x.d.unit() == kStop;
  if (!e.out.empty()) first = false;
  seen.renamed += long(e.out.size());
  seen.pairs += e.out.size() == 2;
  seen.one_of_two += e.out.size() == 1 && e.take == 1 && shown == 2;
  CheckUops(&e);
  program.erase(program.begin(), program.begin() + e.take);
  shown = 0;

  for (int q = 0; q < kQueues; q++) {
    freed[q].erase(std::remove_if(freed[q].begin(), freed[q].end(), [](uint64_t t) { return t + 2 <= cycle; }),
                   freed[q].end());
    seen.two_leave += in.leaves[q] == 2 && !in.flush;
    for (int k = 0; k < in.leaves[q]; k++) {
      auto it = window.begin();       // which one does not matter to rename
      while (it != window.end() && it->queue != q && it->also != q) ++it;
      if (it != window.end()) (it->queue == q ? it->queue : it->also) = -1;
      freed[q].push_back(cycle - 1);
    }
  }
  if (in.over)
    for (InFlight& x : window) if (x.d.has_over() && x.rob == in.over_rob) x.over = true;
  if (in.commits == 2 && window[0].d.f[dWrites] && window[1].d.f[dWrites] &&
      window[0].d.f[dFpd] == window[1].d.f[dFpd])
    seen.com_same += window[0].d.f[dRd] == window[1].d.f[dRd];
  for (int i = 0; i < in.commits; i++) {
    const InFlight& x = window.front();
    if (x.d.f[dWrites]) done[x.d.f[dFpd]][x.d.f[dRd]] = x.dst;
    if (x.d.unit() == kStore) {
      int before = 0;                 // stores in the window
      for (const InFlight& y : window) before += y.d.unit() == kStore;
      unwritten.push_back((next_store - before) & 15);
    }
    window.pop_front();
  }
  if (in.resolve && in.redirect) {
    seen.wrong += !in.flush;
    seen.wrong_twice += wrong;
    wrong = true;
    program.clear();                  // the wrong path
  }
  if (in.flush) {
    seen.flushes++;
    seen.with_commit += in.commits > 0;
    int stores = 0;
    for (const InFlight& x : window) stores += x.d.unit() == kStore;
    seen.flushed_full += int(window.size()) + in.commits >= kWindow - 1;
    next_store = (next_store - stores) & 15;
    next_rob = (next_rob - int(window.size())) & (2 * kWindow - 1);
    std::copy(&done[0][0], &done[0][0] + 64, &now[0][0]);
    window.clear();
    for (auto& f : freed) f.clear();
    wrong = stopped = false;
    first = in.steer && in.to_head;
    seen.no_redo += !in.steer && in.to_head;
    if (in.steer) program.clear();
  }
}

// ---- The rest of the core ----
struct Mix {
  const char* what;
  unsigned shows, fetch;              // percent: decode has something, and has two
  unsigned units[8];                  // how often each unit comes, in Unit's order
  unsigned names;                     // of 32
  unsigned writes, f;                 // percent: has a result, and it is an f register
  unsigned commit, leave, written;    // percent per cycle
  unsigned flush, wrong, irq, over;   // per 1000 cycles, but `over` in percent
};

static Insn NewInsn(const Mix& mix) {
  Insn x;
  for (int f = 0; f < kDecFields; f++) x.f[f] = rng() >> (64 - kDecBits[f]);
  x.f[dValid] = 1;
  unsigned all = 0, unit = 0;
  for (unsigned u : mix.units) all += u;
  for (unsigned r = unsigned(Rnd(all)); r >= mix.units[unit]; unit++) r -= mix.units[unit];
  x.f[dUnit] = unit;
  for (int f : {dRs1, dRs2, dRs3, dRd}) x.f[f] = Rnd(mix.names);
  x.f[dBars] = unit == kHead && Percent(40);
  x.f[dSafe] = unit == kHead && !x.f[dBars] && Percent(50);
  x.f[dAlu] = unit <= kBranch || (x.f[dSafe] && Percent(70));
  const bool only_x = (unit != kLoad && unit != kHead) || x.f[dAlu];
  x.f[dFpd] = !only_x && Percent(mix.f);
  if (unit == kStore || unit == kNone) x.f[dWrites] = 0;
  else if (Percent(mix.writes)) x.f[dWrites] = 1;
  if (!x.f[dFpd] && !x.f[dRd]) x.f[dWrites] = 0;
  if (!x.f[dFp1] && !x.f[dRs1]) x.f[dUses1] = 0;
  if (!x.f[dFp2] && !x.f[dRs2]) x.f[dUses2] = 0;
  return x;
}

static Inputs NextInputs(const Mix& mix) {
  Inputs in;
  while (program.size() < 2) program.push_back(NewInsn(mix));
  shown = Percent(mix.shows) ? 1 + Percent(mix.fetch) : 0;
  in.irq = Rnd(1000) < mix.irq;
  in.flush = Rnd(1000) < (wrong ? 100 : mix.flush);
  // Commit: only who has left his queue, at most one f register, and an access of
  // the head only after it is over.
  int fs = 0;
  while (in.commits < kLanes && in.commits < int(window.size()) && Percent(mix.commit)) {
    const InFlight& x = window[size_t(in.commits)];
    fs += x.d.writes(1);
    if (x.queue >= 0 || x.also >= 0 || fs == 2 || (x.d.has_over() && !x.over)) break;
    in.commits++;
  }
  if (in.flush) {                     // the failed one commits alone, or not at all
    in.commits = std::min(in.commits, 1);
    in.steer = !wrong || Percent(50);
    in.to_head = Percent(50);         // means nothing without steer
  }
  in.resolve = Percent(20);
  in.redirect = Rnd(1000) < 5 * mix.wrong;
  if (window.empty() && !in.flush) in.redirect = false;
  for (int q = 0; q < kQueues; q++) {
    int has = 0;
    for (const InFlight& x : window) has += x.queue == q || x.also == q;
    in.leaves[q] = (has || in.flush) && Percent(mix.leave);
    if (q < kMemQ && in.leaves[q] && (has > 1 || in.flush)) in.leaves[q] += Percent(30);
    seen.noise += in.flush && in.leaves[q] && !has;
  }
  if (Percent(mix.over)) {            // the head works in program order
    for (const InFlight& x : window)
      if (x.d.has_over() && !x.over) {
        in.over = true;
        in.over_rob = x.rob;
        seen.right_away += x.since == cycle;
        break;
      }
  }
  if (!unwritten.empty() && Percent(mix.written)) unwritten.pop_front();
  return in;
}

static void Reset() {
  dut->rst_ni = 0;
  program.clear();
  window.clear();
  unwritten.clear();
  for (auto& f : freed) f.clear();
  shown = next_rob = next_store = 0;
  wrong = stopped = first = false;
  filling = true;
  for (int fp = 0; fp < 2; fp++)
    for (int r = 0; r < 32; r++) now[fp][r] = done[fp][r] = {fp, fp ? kBankPipe : 0, r};
  Drive({});
  Clock(dut);
  Clock(dut);
  dut->rst_ni = 1;
}

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  dut = new Vslop_ooo_rename{&context};
  const Mix mixes[] = {
      //                 shows    alu br sl ld st hd sp no  names wr f  com leave wr  fl  wr irq over
      {"everything",      90, 80, {40, 15, 5, 20, 10, 6, 1, 3}, 32, 80, 50, 70, 70, 50, 10, 10, 2, 30},
      {"full speed",     100, 100, {100, 0, 0, 0, 0, 0, 0, 0}, 32, 80, 50, 100, 100, 100, 0, 0, 0, 100},
      {"few names",       95, 90, {40, 10, 5, 25, 10, 9, 0, 1}, 3, 80, 50, 80, 80, 80, 20, 10, 2, 50},
      {"window full",    100, 100, {10, 5, 5, 10, 5, 5, 0, 60}, 32, 80, 50, 5, 90, 90, 10, 2, 0, 90},
      {"all of x",       100, 100, {50, 0, 0, 50, 0, 0, 0, 0}, 32, 100, 0, 4, 100, 90, 2, 0, 0, 90},
      {"all of f",       100, 100, {0, 0, 0, 100, 0, 0, 0, 0}, 32, 100, 100, 4, 100, 90, 2, 0, 0, 90},
      {"queues full",     95, 90, {40, 10, 15, 20, 10, 5, 0, 0}, 32, 80, 50, 80, 10, 90, 10, 5, 2, 30},
      {"store queue",    100, 90, {20, 0, 0, 10, 65, 5, 0, 0}, 32, 80, 50, 90, 90, 5, 10, 5, 2, 50},
      {"head",            90, 90, {10, 5, 5, 30, 10, 38, 2, 0}, 8, 80, 50, 60, 60, 60, 20, 5, 5, 20},
      {"stops",           90, 90, {30, 5, 5, 10, 5, 5, 40, 0}, 32, 80, 50, 70, 70, 60, 20, 5, 50, 50},
      {"wrong branches",  95, 90, {40, 30, 5, 15, 5, 5, 0, 0}, 16, 80, 50, 60, 60, 60, 10, 80, 5, 50},
      {"flush, flush",    95, 90, {40, 10, 5, 20, 10, 10, 5, 0}, 16, 80, 50, 70, 60, 60, 500, 50, 50, 50},
      {"decode is slow",  30, 20, {40, 10, 5, 20, 10, 5, 5, 5}, 32, 80, 50, 90, 90, 90, 10, 10, 5, 90},
  };
  for (const Mix& mix : mixes) {
    Reset();
    const long before = seen.renamed;
    for (int i = 0; i < 25000; i++) Cycle(NextInputs(mix));
    std::printf("  %-15s %.2f per cycle\n", mix.what, double(seen.renamed - before) / 25000);
    if (mix.units[kAlu] == 100) Check("two per cycle at full speed", 0, seen.renamed - before >= 2 * 24950, 1);
    // All registers must still be there: empty the window and take every one.
    for (int fp = 0; fp < 2; fp++) {
      Inputs flush;
      flush.flush = flush.steer = true;
      Cycle(flush);
      while (!unwritten.empty()) unwritten.pop_front();
      while (int(window.size()) < kWindow) {
        program.assign(2, Insn());
        for (Insn& x : program) {
          x.f[dUnit] = kLoad;
          x.f[dValid] = x.f[dWrites] = 1;
          x.f[dFpd] = uint64_t(fp);
          x.f[dRd] = 1 + Rnd(31);
        }
        Inputs in;
        for (const InFlight& x : window) in.leaves[kMemQ] |= x.queue == kMemQ;
        shown = 2;
        Cycle(in);
      }
    }
  }
  Happened("instructions renamed", seen.renamed);
  Happened("cycles with two", seen.pairs);
  Happened("cycles with one of two", seen.one_of_two);
  Happened("sources from the same group", seen.in_group);
  Happened("groups that write a name twice", seen.same_name);
  Happened("commits that write a name twice", seen.com_same);
  Happened("times all x registers were given out", seen.all_x);
  Happened("times all f registers were given out", seen.all_f);
  Happened("second f registers that had to wait", seen.both_f);
  Happened("flushes", seen.flushes);
  Happened("flushes with a commit", seen.with_commit);
  Happened("flushes of a full window", seen.flushed_full);
  Happened("words in the cycle of a flush that do not count", seen.noise);
  Happened("wrong branches", seen.wrong);
  Happened("wrong branches after a younger one", seen.wrong_twice);
  Happened("stop instructions", seen.stops);
  Happened("instructions behind a stop that is still in the window", seen.stop_left);
  Happened("interrupt markers", seen.markers);
  Happened("loads and stores done again at the head", seen.redone);
  Happened("flushes by a wrong branch that say to_head", seen.no_redo);
  Happened("accesses of the head that hold loads, but not here", seen.bars);
  Happened("such accesses over at once", seen.right_away);
  Happened("loads that went in behind one that is not over", seen.behind_bar);
  Happened("accesses over while a stop instruction waits behind them", seen.other_over);
  Happened("instructions for an ALU queue and the head queue", seen.both);
  Happened("such ones that find an ALU queue, but not the head queue", seen.both_full);
  Happened("waits for the window", seen.window_full);
  Happened("waits for the store queue", seen.no_store);
  Happened("waits for the other ALU queue", seen.second_alu);
  const char* queues[] = {"waits for ALU queue 0", "waits for ALU queue 1", "waits for the memory queue",
                          "waits for the slow queue", "waits for the head queue"};
  for (int q = 0; q < kQueues; q++) Happened(queues[q], seen.queue_full[q]);
  Happened("times two left an ALU queue at once", seen.two_leave);
  Happened("cycles with nothing left", seen.empties);
  return Finish(dut, "rename");
}
