// Testbench of the reorder buffer (rtl/ooo/slop_ooo_rob.sv). The reference
// is a list of instructions, oldest first. In every cycle it says exactly what
// commit_o, flush_o and progress_o must show. Two promises are also checked in
// their own words: nobody is told that nothing older can fail while something
// can, and a place is free only after the cycle in which its instruction
// retired.
//
// The registers of slop_ooo_rob_top are those of rename and of the units: what
// is driven here is seen by the circuit one cycle later. So the testbench may
// use the same news as they do, and as early.
#include <algorithm>
#include <deque>
#include <vector>

#include "Vslop_ooo_rob_top.h"
#include "ooo_tb.h"

constexpr int kLanes = 2, kReporters = 5, kRobBits = 5;  // slop_ooo_pkg
enum Unit { kAlu, kBranch, kSlow, kLoad, kStore, kHead, kStop, kNone };
enum Reporter { kLane0, kLane1, kPipe, kStores, kFromHead };

struct Report {
  int by;
  bool done, shut, fail;
};
struct Insn {
  int rob = 0;                    // with the lap
  Unit unit = kAlu;
  bool writes = false, fpd = false, safe = false;
  int rd = 0;
  uint64_t pc = 0;
  uint32_t insn = 0;
  bool done = false, open = false, failed = false;
  std::vector<Report> still;      // the reports that are still to come, in this order
  bool Fp() const { return writes && fpd; }
  bool Call() const { return (insn & 127) == 0x6F && (rd == 1 || rd == 5); }
};
struct Inputs {
  std::vector<Insn> group;
  bool said[kReporters] = {};
  int at[kReporters] = {};
  Report report[kReporters] = {};
  bool runs = false, to_head = false;
  int runs_rob = 0;
  uint64_t pc = 0;
};
struct Outputs {
  std::vector<Insn> retired;
  bool flush = false, steer = false, to_head = false;
  uint64_t pc = 0;
  int open = -1, other = -1;      // -1: none
  int oldest = 0;
};

static Vslop_ooo_rob_top* dut;
static std::deque<Insn> window;   // as the circuit's registers have it
static int free_place = 0;        // behind the last one that went in
static long retired = 0, together = 0, fp_alone = 0, branch_alone = 0, wrong = 0, redone = 0,
            by_head = 0, full = 0, one_free = 0, idle = 0, late_groups = 0, late_reports = 0, calls = 0,
            twice = 0, all_five = 0, others = 0, needless = 0;

static int After(int rob) {
  const int lap = rob >> kRobBits, place = rob & ((1 << kRobBits) - 1);
  return place + 1 == PLACES ? (lap ^ 1) << kRobBits : rob + 1;
}
static int Place(int rob) { return rob & ((1 << kRobBits) - 1); }
static int Count(int a, int b) { return Place(b) - Place(a) + (a >> kRobBits != b >> kRobBits ? PLACES : 0); }
// slop_ooo_pkg::certain: nothing older than place p can fail.
static bool Certain(int open, int p) {
  if (open < 0) return true;
  const bool before = open >> kRobBits == p >> kRobBits ? Place(open) < Place(p) : Place(open) >= Place(p);
  return !before;
}

static void Drive(const Inputs& in) {
  for (int l = 0; l < kLanes; l++) {
    const bool v = l < int(in.group.size());
    const Insn x = v ? in.group[size_t(l)] : Insn();
    Put(dut->in_valid_i, l, 1, v);
    Put(dut->in_rob_i, l * (kRobBits + 1), kRobBits + 1, v ? uint64_t(x.rob) : Rnd(64));
    Put(dut->in_unit_i, l * 3, 3, v ? uint64_t(x.unit) : Rnd(8));
    Put(dut->in_safe_i, l, 1, v ? x.safe : Rnd(2));
    Put(dut->in_writes_i, l, 1, v ? x.writes : Rnd(2));
    Put(dut->in_fpd_i, l, 1, v ? x.fpd : Rnd(2));
    Put(dut->in_rd_i, l * 5, 5, v ? uint64_t(x.rd) : Rnd(32));
    Put(dut->in_pc_i, l * 64, 64, x.pc);
    Put(dut->in_insn_i, l * 32, 32, x.insn);
  }
  for (int k = 0; k < kReporters; k++) {
    const bool v = in.said[k];
    Put(dut->rep_valid_i, k, 1, v);
    Put(dut->rep_at_i, k * kRobBits, kRobBits, v ? uint64_t(in.at[k]) : Rnd(32));
    Put(dut->rep_done_i, k, 1, v ? in.report[k].done : Rnd(2));
    Put(dut->rep_shut_i, k, 1, v ? in.report[k].shut : Rnd(2));
    Put(dut->rep_fail_i, k, 1, v ? in.report[k].fail : Rnd(2));
  }
  dut->runs_valid_i = in.runs;
  dut->runs_rob_i = in.runs ? CData(in.runs_rob) : CData(Rnd(64));
  dut->next_to_head_i = in.to_head;
  dut->next_pc_i = in.pc;
}

// One cycle of the reference: what the circuit shows, and what it sees, in this
// cycle. Returns what it must show in the next one.
static Outputs Step(const Outputs& now, const Inputs& in) {
  Outputs next;
  next.oldest = window.empty() ? free_place : window.front().rob;
  if (now.flush) {                // everybody is gone, and nothing that is said now counts
    late_groups += !in.group.empty();
    late_reports += std::count(in.said, in.said + kReporters, true);
    free_place = next.oldest;
    window.clear();
    return next;
  }
  // Who leaves.
  size_t n = 0;
  bool fp = false, branch = false;
  for (; n < window.size() && n < kLanes; n++) {
    const Insn& x = window[n];
    if (n == 0 && x.failed) {
      n += x.done;
      next.flush = true;
      next.steer = x.unit != kBranch;
      const bool head = x.unit == kHead || x.unit == kStop;
      next.pc = head ? in.pc : x.pc;
      next.to_head = head ? in.to_head : true;
      (x.done ? wrong : redone)++;
      by_head += head;
      break;
    }
    if (!x.done || x.open) break;
    if (fp && x.Fp()) { fp_alone++; break; }
    if (branch && x.unit == kBranch) { branch_alone++; break; }
    fp |= x.Fp();
    branch |= x.unit == kBranch;
  }
  next.retired.assign(window.begin(), window.begin() + long(n));
  // Who can still fail, the new ones too.
  std::vector<Insn> all(window.begin(), window.end());
  all.insert(all.end(), in.group.begin(), in.group.end());
  for (const Insn& x : all) {
    if (!x.open) continue;
    if (next.open < 0) next.open = x.rob;
    if (next.other < 0 && !(in.runs && Place(in.runs_rob) == Place(x.rob))) next.other = x.rob;
  }
  others += next.other != next.open;
  // What becomes of them.
  for (int k = 0; k < kReporters; k++) {
    if (!in.said[k]) continue;
    for (Insn& x : window)
      if (Place(x.rob) == in.at[k]) {
        x.done |= in.report[k].done;
        x.open &= !in.report[k].shut;
        x.failed |= in.report[k].fail;
      }
  }
  window.erase(window.begin(), window.begin() + long(n));
  for (const Insn& x : in.group) {
    window.push_back(x);
    free_place = After(x.rob);
  }
  return next;
}

static void Compare(const Outputs& want) {
  for (int l = 0; l < kLanes; l++) {
    const bool v = l < int(want.retired.size());
    Check("retired", l, Get(dut->com_valid_o, l, 1), v);
    if (!v) continue;
    const Insn& x = want.retired[size_t(l)];
    Check("writes", l, Get(dut->com_writes_o, l, 1), x.writes);
    Check("fpd", l, Get(dut->com_fpd_o, l, 1), x.fpd);
    Check("rd", l, Get(dut->com_rd_o, 5 * l, 5), uint64_t(x.rd));
    Check("is_store", l, Get(dut->com_is_store_o, l, 1), x.unit == kStore);
    Check("is_branch", l, Get(dut->com_is_branch_o, l, 1), x.unit == kBranch);
    Check("is_load", l, Get(dut->com_is_load_o, l, 1), x.unit == kLoad);
    Check("is_call", l, Get(dut->com_is_call_o, l, 1), x.Call());
    calls += x.Call();
  }
  retired += long(want.retired.size());
  together += want.retired.size() == kLanes;
  Check("flush", 0, dut->flush_valid_o, want.flush);
  if (want.flush) {
    Check("steer", 0, dut->flush_steer_o, want.steer);
    if (want.steer) {
      Check("pc", 0, dut->flush_pc_o, want.pc);
      Check("to_head", 0, dut->flush_to_head_o, want.to_head);
    }
  }
  Check("any_open", 0, dut->any_open_o, want.open >= 0);
  if (want.open >= 0) Check("open", 0, dut->open_o, uint64_t(want.open));
  Check("any_other", 0, dut->any_other_o, want.other >= 0);
  if (want.other >= 0) Check("other", 0, dut->other_o, uint64_t(want.other));
  Check("oldest", 0, dut->oldest_o, uint64_t(want.oldest));
}

// What everybody who waits may believe: `ran` is the place that was named as
// running at the head when progress_o was found out.
static void Promises(const Outputs& now, int ran) {
  if (now.flush) return;
  const int open = dut->any_open_o ? int(dut->open_o) : -1;
  const int other = dut->any_other_o ? int(dut->other_o) : -1;
  bool older = false, older_other = false;
  for (const Insn& x : window) {
    Check("told too early", x.rob, older && Certain(open, x.rob), 0);
    Check("told too early, behind the head", x.rob, older_other && Certain(other, x.rob), 0);
    older |= x.open;
    older_other |= x.open && Place(x.rob) != ran;
  }
  // Those on commit_o in this cycle still have their places.
  const int here = int(window.size() + now.retired.size());
  Check("free too early", 0, Count(int(dut->oldest_o), free_place) >= here, 1);
}

struct Mix {
  unsigned busy, report, fail, fp;
  unsigned units[8];              // weights: ALU, branch, slow, load, store, head, stop, none
};

static Insn NewInsn(const Mix& mix, int rob) {
  Insn x;
  x.rob = rob;
  unsigned sum = 0;
  for (unsigned w : mix.units) sum += w;
  int u = 0;
  for (uint64_t r = Rnd(sum); r >= mix.units[u]; u++) r -= mix.units[u];
  x.unit = Unit(u);
  x.writes = Rnd(2);
  x.fpd = Percent(mix.fp);
  x.rd = int(Rnd(2) ? Rnd(32) : Rnd(8));
  x.pc = rng();
  x.insn = uint32_t(rng());
  if (Rnd(2)) x.insn = (x.insn & ~127u) | 0x6F;    // JAL
  x.done = x.unit == kNone;
  const bool fails = Percent(mix.fail), wrong_way = Rnd(2);
  switch (x.unit) {
    // These two cannot fail: whether their report says so must not matter.
    case kAlu: x.still = {{int(Rnd(2)), true, bool(Rnd(2)), false}}; break;
    case kSlow: x.still = {{kPipe, true, bool(Rnd(2)), false}}; break;
    case kBranch: x.still = {{kLane0, true, !fails, fails}}; break;
    case kLoad: x.still = {{kPipe, !fails, !fails, fails}}; break;
    case kStore:
      x.still = {{kPipe, false, !fails, fails}};
      if (!fails) x.still.push_back({kStores, true, false, false});
      break;
    case kHead: case kStop:
      if (x.unit == kHead && Rnd(4) == 0) {        // it cannot fail, like the first two
        x.safe = true;
        x.still = {{Rnd(2) ? kFromHead : kPipe, true, bool(Rnd(2)), false}};
        break;
      }
      // The result comes out of the load pipe, or there is none
      if (fails && !wrong_way) x.still = {{kFromHead, false, false, true}};
      else if (Rnd(2)) x.still = {{kFromHead, true, !fails, fails}};
      else x.still = {{kPipe, true, false, false}, {kFromHead, false, !fails, fails}};
      if (!fails && Rnd(2)) std::reverse(x.still.begin(), x.still.end());
      break;
    case kNone: break;
  }
  x.open = x.unit != kNone && x.unit != kAlu && x.unit != kSlow && !x.safe;
  return x;
}

// What rename and the units say after they saw the outputs of this cycle. The
// window is already the one of the next cycle.
static Inputs NextInputs(const Mix& mix, const Outputs& now) {
  Inputs in;
  if (!now.flush && Percent(mix.busy)) {
    const int left = PLACES - Count(int(dut->oldest_o), free_place);
    full += left == 0;
    one_free += left == 1;
    int rob = free_place;
    for (int l = 0; l < std::min(left, Percent(80) ? kLanes : 1); l++) {
      in.group.push_back(NewInsn(mix, rob));
      rob = After(rob);
    }
  }
  int order[kReporters] = {0, 1, 2, 3, 4};
  std::shuffle(order, order + kReporters, rng);
  int count = 0;
  for (int k : order) {
    if (!Percent(mix.report)) continue;
    std::vector<Insn*> may;
    for (Insn& x : window) if (!x.still.empty() && x.still[0].by == k) may.push_back(&x);
    if (may.empty()) continue;
    Insn* x = may[Rnd(2) ? 0 : Rnd(may.size())];
    for (int m = 0; m < kReporters; m++) twice += in.said[m] && in.at[m] == Place(x->rob);
    in.said[k] = true;
    in.at[k] = Place(x->rob);
    in.report[k] = x->still[0];
    needless += in.report[k].shut && !x->open;
    x->still.erase(x->still.begin());
    count++;
  }
  all_five += count == kReporters;
  in.runs = !window.empty() && Rnd(2);
  if (in.runs) in.runs_rob = window[Rnd(2) ? 0 : Rnd(window.size())].rob;
  in.to_head = Rnd(2);
  in.pc = rng();
  return in;
}

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  dut = new Vslop_ooo_rob_top{&context};
  const Mix mixes[] = {
      {90, 80, 5, 20, {40, 15, 5, 20, 10, 5, 1, 4}},    // everything
      {100, 100, 0, 0, {90, 0, 0, 0, 0, 0, 0, 10}},     // full speed
      {100, 25, 1, 20, {40, 10, 5, 20, 10, 10, 1, 4}},  // no place free
      {30, 100, 5, 20, {40, 10, 5, 20, 10, 10, 1, 4}},  // mostly empty
      {100, 100, 100, 20, {5, 30, 0, 30, 10, 20, 5, 0}},  // a flush whenever possible
      {100, 90, 2, 90, {10, 40, 0, 40, 0, 0, 0, 10}},   // f registers and branches
      {100, 60, 10, 20, {0, 0, 0, 0, 30, 60, 10, 0}},   // two reports about one
  };
  for (const Mix& mix : mixes) {
    dut->rst_ni = 0;
    Drive({});
    Clock(dut);
    Clock(dut);
    dut->rst_ni = 1;
    window.clear();
    free_place = 0;
    Inputs in;
    Outputs now;
    int ran = -1;
    for (int i = 0; i < 20000; i++) {
      Compare(now);
      Promises(now, ran);
      idle += window.empty();
      const Outputs next = Step(now, in);
      ran = in.runs ? Place(in.runs_rob) : -1;
      in = NextInputs(mix, now);
      Drive(in);
      Clock(dut);
      now = next;
    }
  }
  Happened("instructions retired", retired);
  Happened("times two together", together);
  Happened("times one had to wait, because both write an f register", fp_alone);
  Happened("times one had to wait, because both are branches", branch_alone);
  Happened("direct calls that retired", calls);
  Happened("flushes behind one that retired", wrong);
  Happened("flushes without a commit", redone);
  Happened("flushes that the head caused", by_head);
  Happened("groups in the cycle of a flush", late_groups);
  Happened("reports in the cycle of a flush", late_reports);
  Happened("cycles without a free place", full);
  Happened("cycles with one free place", one_free);
  Happened("cycles with an empty window", idle);
  Happened("times two reports about one instruction in one cycle", twice);
  Happened("cycles with five reports", all_five);
  Happened("times progress_o.other was not progress_o.open", others);
  Happened("reports that something cannot fail any more that never could", needless);
  return Finish(dut, "reorder buffer");
}
