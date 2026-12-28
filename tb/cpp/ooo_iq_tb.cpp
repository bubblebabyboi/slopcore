// Testbench of the ALU queues (rtl/ooo/slop_ooo_iq.sv) against a plain list
// of waiting instructions. The testbench plays the rest of the core: it
// renames, commits and flushes, and brings the results of loads, slow units
// and the head. In every cycle each ALU must get the instruction that the
// list says, unchanged. What the queues tell the others (wait_t, places_t) is
// used here as they use it: every operand has to become ready in the right
// cycle.
//
// Loads are announced before they have found their data, and half of them have
// to try again. Who has started on such a bet has not started, and neither has
// who started on his result.
#include <algorithm>
#include <deque>
#include <vector>

#include "Vslop_ooo_iq_top.h"
#include "ooo_tb.h"

// As in rtl/ooo/slop_ooo_pkg.sv.
constexpr int kLanes = 2, kPlaces = 6, kWindow = 32, kRegs = 64;
constexpr int kPipe = kLanes;                  // the bank of the load pipe
enum Unit { kAlu, kBranch, kSlow, kLoad, kStore, kHead, kStop, kNone };
constexpr int kBankW = 2, kTagW = 6, kRobW = 6, kRegW = 1 + kBankW + kTagW, kSourceW = kRegW + 2;
constexpr int kSpots = kLanes * kPlaces, kWaitW = kSpots + 1;
// Handed through: {op, use_konst, konst, offset, target, taken, branch}. The
// last 81 bits are for branches, so only lane 0 gets them.
constexpr int kDataW = 153, kBranchData = 81;
constexpr uint64_t kNever = ~uint64_t(0);

struct Reg {
  int fp = 0, bank = 0, tag = 0;
  uint64_t bits() const { return uint64_t((fp << kBankW | bank) << kTagW | tag); }
};
struct Source {
  bool used = false, pair = false;
  Reg from;
};
struct Insn {
  bool valid = false, jalr = false, writes = false;
  bool both = false;                           // for the head, but in an ALU queue, too
  bool alu() const { return unit <= kBranch || both; }
  int unit = kAlu, queue = 0, rob = 0, arch = 0;
  Source src[3];
  Reg dst, old;                                // old: what the name stood for before
  uint64_t data[3] = {};
  uint64_t seq = 0, done_at = kNever;          // from done_at on it may commit
  bool started = false, came = true;           // in the queue: it has started, and its operands will come.
  uint64_t known_at = 0;                       // The queue knows in this cycle
  bool bet[2] = {};                            // has only bet on this operand
};
struct Wake {
  bool valid = false;
  Reg reg;
};
struct Inputs {
  Insn ins[kLanes];
  Wake bet, m2, sure;                          // m2: valid only says that something is there
  bool firm = false, wins = true;              // `bet` cannot be lost; its data will come
  bool flush = false, pause = false, came[kLanes] = {};
};
struct Moves {                                 // what the queues do in one cycle
  Insn go[kLanes];
  std::vector<uint64_t> left[kLanes];          // started for good
};

// ---- Reference ----
struct Bet {
  uint64_t from = 1, to = 0;                   // who starts in these cycles has the register if
  bool wins = false, firm = false;             // `wins`. firm: everybody knows that it does
  bool counts(uint64_t now) const { return from <= now && now <= to; }
};
struct Queues {
  std::vector<Insn> waiting[kLanes];           // oldest first
  uint64_t there[2][kRegs] = {};               // from this cycle on whoever starts finds the register
  Bet bets[2][kRegs];
  // Only because of a bet that cannot be lost. The other queues do not tell it apart.
  bool OnlyFirm(const Source& s, uint64_t now) const { return s.used && there[s.from.fp][s.from.tag] > now; }
  bool ready(const Source& s, uint64_t now) const { return sure(s, now) || Of(s).counts(now); }
  bool sure(const Source& s, uint64_t now) const {
    return !s.used || there[s.from.fp][s.from.tag] <= now || (Of(s).firm && Of(s).counts(now));
  }
  const Bet& Of(const Source& s) const { return bets[s.from.fp][s.from.tag]; }
  // What everybody hears at the start of a cycle.
  void Begin(const Inputs& in, uint64_t now) {
    if (in.sure.valid) there[in.sure.reg.fp][in.sure.reg.tag] = now;
    for (const std::vector<Insn>& list : waiting)
      for (const Insn& x : list)
        if (x.started && x.known_at == now && x.came && x.writes) there[0][x.dst.tag] = now;
  }
};
struct Seen {                                  // how often something happened
  long started = 0, both = 0, flush = 0, full = 0, paused = 0, older_waits = 0, on_bet = 0, firm = 0,
       won = 0, lost = 0, second = 0, hopeless = 0, just_started = 0, just_announced = 0, pair_alu = 0, pair_pipe = 0, fp = 0,
       waits_sure = 0, waits_bet = 0, both_go = 0;
} seen;

static Moves Step(Queues* q, const Inputs& in, uint64_t now) {
  Moves m;
  for (int l = 0; l < kLanes; l++) {
    std::vector<Insn>& list = q->waiting[l];
    seen.full += list.size() == size_t(kPlaces);
    for (Insn& x : list) {
      if (x.started && (x.known_at > now || x.came)) continue;
      if (!q->ready(x.src[0], now) || !q->ready(x.src[1], now)) continue;
      if (in.pause && l == kLanes - 1) {
        seen.paused++;
        break;
      }
      bool open = false;
      x.came = true;
      for (int s = 0; s < 2; s++) {
        const Source& r = x.src[s];
        x.bet[s] = !q->sure(r, now);
        seen.firm += !x.bet[s] && r.used && q->there[r.from.fp][r.from.tag] > now;
        if (!x.bet[s]) continue;
        open = true;
        x.came = x.came && q->Of(r).wins;
        seen.second += r.from.bank != kPipe;
        seen.hopeless += r.from.bank != kPipe && q->Of(r).to == now;
      }
      x.started = true;
      x.known_at = open ? now + 2 : now;
      m.go[l] = x;
      seen.started++;
      seen.on_bet += open;
      seen.older_waits += &x != &list[0];
      break;
    }
    for (size_t i = 0; i < list.size();) {
      Insn& x = list[i];
      const bool known = x.started && x.known_at == now;
      if (known && x.came) {
        seen.won += x.seq != m.go[l].seq;
        m.left[l].push_back(x.seq);
        list.erase(list.begin() + long(i));
        continue;
      }
      if (known) {
        seen.lost++;
        x.started = false;
      }
      i++;
    }
  }
  // From the next cycle on. If a bet is lost, the others hear it one cycle too late.
  for (const Insn& x : m.go) {
    if (!x.valid || !x.writes) continue;
    if (x.known_at == now) q->there[0][x.dst.tag] = now + 1;
    else q->bets[0][x.dst.tag] = {now + 1, now + 2, x.came, false};
  }
  seen.both += m.go[0].valid && m.go[1].valid;
  if (in.bet.valid) q->bets[in.bet.reg.fp][in.bet.reg.tag] = {now + 1, now + 1, in.wins, in.firm};
  for (const Insn& x : in.ins) {
    if (!x.valid) continue;
    if (x.alu()) q->waiting[x.queue].push_back(x);
    if (x.writes) {
      q->there[x.dst.fp][x.dst.tag] = kNever;
      q->bets[x.dst.fp][x.dst.tag] = {};
    }
  }
  if (in.flush) {
    seen.flush++;
    *q = Queues();
    m = Moves();
  }
  return m;
}

// ---- The rest of the core ----
struct Result {                                // on its way through the load pipe
  Reg reg;
  uint64_t seq, m2_at;                         // the cycle M2, one result in each
  bool bet, firm, hit;                         // announced two cycles earlier; as in Inputs; the data is there
};
struct Core {
  Reg map[64];                                 // x0-x31, f0-f31
  std::deque<int> spare[2];
  std::deque<Insn> window;                     // oldest first
  std::vector<Insn> others;                    // not for an ALU, and waiting for operands
  std::vector<Result> pipe;
  std::vector<int> recent;                     // names written lately
  Moves last;
  uint64_t seq = 1;
  int rob = 0;
  Core() {
    for (int a = 0; a < 64; a++) map[a] = {a / 32, a / 32 ? kPipe : 0, a % 32};
    for (std::deque<int>& s : spare)
      for (int r = 32; r < kRegs; r++) s.push_back(r);
  }
};
struct Mix {                                   // percentages
  unsigned busy, branch, other, chain, flush, pause;
  uint64_t slow;                               // longest time until a result comes
  unsigned loads = 0;                          // more loads among the others
};

static Reg RandomReg() { return {int(Rnd(2)), int(Rnd(kLanes + 1)), int(Rnd(kRegs))}; }

// The next instruction, or none if there is no room for it.
static Insn NewInsn(Core* c, const Mix& mix, const Insn& first, const Queues& q, bool entered[kLanes]) {
  Insn x;
  x.unit = Percent(mix.other) ? (Percent(mix.loads) ? int(kLoad) : int(kSlow + Rnd(6))) : Percent(mix.branch) ? kBranch : kAlu;
  x.both = x.unit == kHead && Percent(40);
  if (x.alu()) {
    x.queue = x.unit == kBranch ? 0 : int(Rnd(kLanes));
    if (entered[x.queue] && x.unit != kBranch) x.queue = 1 - x.queue;
    if (entered[x.queue] || q.waiting[x.queue].size() == size_t(kPlaces)) return x;
    entered[x.queue] = true;
  }
  x.valid = true;
  x.seq = c->seq++;
  x.rob = c->rob;
  c->rob = (c->rob + 1) % (2 * kWindow);
  x.jalr = Rnd(2);
  for (uint64_t& d : x.data) d = rng();
  const int sources = x.unit == kNone ? 0 : x.unit == kHead && !x.both ? 3 : 2;
  for (int s = 0; s < sources; s++) {
    const int fp = s == 2 || (x.unit == kHead && !x.both && Rnd(2)) || (x.unit == kStore && s == 1 && Rnd(2));
    int name = int(Rnd(32)) + 32 * fp;
    if (Percent(mix.chain))
      for (size_t back = 1; back <= c->recent.size() && back <= 1 + Rnd(3); back++)
        if (c->recent[c->recent.size() - back] / 32 == fp) name = c->recent[c->recent.size() - back];
    if (name == 0 || Percent(15)) continue;
    x.src[s] = {true, first.valid && first.writes && first.arch == name, c->map[name]};
    if (x.src[s].pair) (first.alu() ? seen.pair_alu : seen.pair_pipe)++;
    seen.fp += fp;
  }
  x.arch = int(Rnd(32)) + 32 * ((x.unit == kLoad || (x.unit == kHead && !x.both)) && Percent(40));
  if (x.unit != kStore && x.unit != kNone && x.arch != 0 && (x.unit != kBranch || x.jalr)) {
    const int fp = x.arch / 32;
    x.writes = true;
    x.old = c->map[x.arch];
    x.dst = {fp, x.alu() ? x.queue : kPipe, c->spare[fp].front()};
    c->spare[fp].pop_front();
    c->map[x.arch] = x.dst;
    c->recent.push_back(x.arch);
    if (c->recent.size() > 8) c->recent.erase(c->recent.begin());
  }
  return x;
}

static Inputs NextInputs(Core* c, const Mix& mix, const Queues& q, uint64_t now) {
  Inputs in;
  in.pause = Percent(mix.pause);
  in.flush = Percent(mix.flush);
  // In G: what started one cycle ago. If nothing did, the answer may be anything.
  for (int l = 0; l < kLanes; l++) in.came[l] = c->last.go[l].valid ? c->last.go[l].came : Rnd(2);
  for (const Result& r : c->pipe) {
    if (r.bet && r.m2_at == now + 2) {
      in.bet = {true, r.reg};
      in.firm = r.firm;
      in.wins = r.hit;
    }
    if (r.m2_at == now) in.m2 = {true, r.reg};
    if (r.hit && r.m2_at + 1 == now) in.sure = {true, r.reg};
  }
  // At most two leave the window, then up to two enter it.
  for (int k = 0; k < kLanes && !c->window.empty() && c->window.front().done_at <= now; k++) {
    const Insn& x = c->window.front();
    if (x.writes) c->spare[x.dst.fp].push_back(x.old.tag);
    c->window.pop_front();
  }
  bool entered[kLanes] = {};
  if (Percent(mix.busy))
    for (int l = 0; l < kLanes; l++) {
      if (Percent(10)) continue;
      if (c->window.size() == size_t(kWindow)) break;
      in.ins[l] = NewInsn(c, mix, in.ins[0], q, entered);
      if (!in.ins[l].valid) break;             // nothing passes it
      c->window.push_back(in.ins[l]);
    }
  return in;
}

// What the other units do in this cycle, after the reference has moved.
static void Others(Core* c, const Mix& mix, const Inputs& in, const Queues& q, const Moves& m, uint64_t now) {
  c->last = m;
  if (in.flush) {
    // All that is left is gone, and the names stand for what they did before.
    for (; !c->window.empty(); c->window.pop_back()) {
      const Insn& x = c->window.back();
      if (!x.writes) continue;
      c->map[x.arch] = x.old;
      c->spare[x.dst.fp].push_front(x.dst.tag);
    }
    c->others.clear();
    c->pipe.clear();
    return;
  }
  auto done = [&](uint64_t seq, uint64_t at) {
    for (Insn& x : c->window)
      if (x.seq == seq) x.done_at = at;
  };
  auto free_at = [&](uint64_t at) {            // the next free M2
    while (std::any_of(c->pipe.begin(), c->pipe.end(), [&](const Result& r) { return r.m2_at == at; })) at++;
    return at;
  };
  for (const std::vector<uint64_t>& left : m.left)
    for (uint64_t seq : left) done(seq, now + 4);
  for (size_t i = 0; i < c->others.size();) {
    const Insn& x = c->others[i];
    bool ready = Percent(70);
    for (const Source& s : x.src) ready = ready && q.sure(s, now);
    if (!ready) {
      i++;
      continue;
    }
    const uint64_t at = free_at(now + 4 + Rnd(mix.slow));
    const bool load = x.unit == kLoad;         // others cannot miss
    if (x.writes) c->pipe.push_back({x.dst, x.seq, at, Percent(90), !load, !load || Rnd(2)});
    else done(x.seq, at + 2);
    c->others.erase(c->others.begin() + long(i));
  }
  for (size_t i = 0; i < c->pipe.size();) {
    Result& r = c->pipe[i];
    if (r.m2_at + 1 != now) {
      i++;
    } else if (r.hit) {
      done(r.seq, now + 1);
      c->pipe.erase(c->pipe.begin() + long(i));
    } else {                                   // tries again
      r.m2_at = free_at(now + 3 + Rnd(mix.slow));
      r.hit = Rnd(2);
    }
  }
  for (const Insn& x : in.ins)
    if (x.valid && !x.alu()) c->others.push_back(x);
}

static void Drive(Vslop_ooo_iq_top* dut, const Inputs& in) {
  for (int l = 0; l < kLanes; l++) {
    // Without a valid instruction the other wires may be anything, and in the
    // cycle of a flush there may be one that does not count.
    Insn x = in.ins[l];
    if (!x.valid) {
      x.unit = l == 0 ? int(Rnd(8)) : kLoad;
      x.valid = in.flush && Rnd(2);
      x.jalr = Rnd(2);
      x.writes = Rnd(2);
      x.rob = int(Rnd(2 * kWindow));
      x.dst = {0, x.unit <= kBranch ? 0 : kPipe, int(Rnd(kRegs))};
      for (Source& s : x.src) s = {bool(Rnd(2)), bool(Rnd(2)), RandomReg()};
      for (uint64_t& d : x.data) d = rng();
    }
    Put(dut->in_valid_i, l, 1, x.valid);
    Put(dut->in_unit_i, l * 3, 3, uint64_t(x.unit));
    Put(dut->in_alu_i, l, 1, x.alu());
    Put(dut->in_jalr_i, l, 1, x.jalr);
    Put(dut->in_lane_i, l * kBankW, kBankW, x.alu() ? uint64_t(x.queue) : Rnd(kLanes));
    Put(dut->in_rob_i, l * kRobW, kRobW, uint64_t(x.rob));
    for (int s = 0; s < 3; s++) {
      const Source& r = x.src[s];
      const uint64_t from = r.used ? uint64_t(r.pair) << kRegW | r.from.bits() : Rnd(1 << (kRegW + 1));
      Put(dut->in_src_i, (3 * l + s) * kSourceW, kSourceW, uint64_t(r.used) << (kRegW + 1) | from);
    }
    Put(dut->in_writes_i, l, 1, x.writes);
    Put(dut->in_dst_i, l * kRegW, kRegW, x.writes ? x.dst.bits() : RandomReg().bits());
    for (int w = 0; w < 3; w++)
      Put(dut->in_data_i, l * kDataW + 64 * w, std::min(64, kDataW - 64 * w), x.data[w]);
    Put(dut->came_i, l, 1, in.came[l]);
  }
  auto name = [](const Wake& w) {
    const Reg r = w.valid ? w.reg : RandomReg();
    return uint64_t(r.fp << kTagW | r.tag);
  };
  // {bet, bet_won, bet_fp, bet_tag, m2_fp, m2_tag, sure, sure_fp, sure_tag}
  constexpr int kNameW = 1 + kTagW;
  Put(dut->wake_i, 0, kNameW + 1, uint64_t(in.sure.valid) << kNameW | name(in.sure));
  Put(dut->wake_i, kNameW + 1, kNameW, name(in.m2));
  Put(dut->wake_i, 2 * kNameW + 1, kNameW + 2,
      uint64_t(in.bet.valid) << (kNameW + 1) | uint64_t(in.bet.valid ? in.firm : Rnd(2)) << kNameW | name(in.bet));
  dut->flush_i = in.flush;
  dut->pause_i = in.pause;
}

static void Compare(Vslop_ooo_iq_top* dut, const Moves& m) {
  for (int l = 0; l < kLanes; l++) {
    const Insn& x = m.go[l];
    Check("valid", l, Get(dut->go_valid_o, l, 1), x.valid);
    if (!x.valid) continue;
    Check("rob", l, Get(dut->go_rob_o, l * kRobW, kRobW), uint64_t(x.rob));
    Check("dst", l, Get(dut->go_dst_o, l * kTagW, kTagW), x.writes ? uint64_t(x.dst.tag) : 0);
    for (int s = 0; s < 2; s++) {
      const uint64_t src = Get(dut->go_src_o, (2 * l + s) * kRegW, kRegW);
      if (x.src[s].used) Check("src", s, src, x.src[s].from.bits());
      else Check("no src", s, src & ((1 << kTagW) - 1), 0);
      Check("a bet", s, Get(dut->go_bet_o, 2 * l + s, 1), x.bet[s]);
    }
    Check("branch", l, Get(dut->go_branch_o, l, 1), x.unit == kBranch);
    Check("both", l, Get(dut->go_both_o, l, 1), x.both);
    seen.both_go += x.both;
    if (x.unit == kBranch) Check("jalr", l, Get(dut->go_jalr_o, l, 1), x.jalr);
    for (int b = l ? kBranchData : 0; b < kDataW; b++)
      Check("data", l, Get(dut->go_data_o, l * kDataW + b, 1), x.data[b / 64] >> (b % 64) & 1);
  }
}

// ---- The other queues: they only know what the ALU queues tell them ----
struct Waiter {                                // as in the memory queue
  Source src;
  uint64_t place, view;                        // what is left of its wait_t, and if all bets are won
  bool load, hold, m2;                         // hold: not in the cycle after the bet. m2: it was there
};
static bool Means(const Wake& w, const Reg& r) { return w.valid && w.reg.fp == r.fp && w.reg.tag == r.tag; }

// An operand must be ready when its register can be read, not one cycle
// earlier or later: for good, and as a bet. `in` and `q` are those of `now`,
// q before anybody starts.
static void Follow(Vslop_ooo_iq_top* dut, std::vector<Waiter>* waiters, const Inputs& in, const Moves& m,
                   const Queues& q, uint64_t now) {
  if (in.flush) {
    waiters->clear();
    return;
  }
  const uint64_t gone = Get(dut->places_o, 0, kSpots), started = Get(dut->places_o, kSpots, kSpots),
                 won = Get(dut->won_o, 0, kSpots);
  Check("won, but not gone", 0, won & ~gone, 0);
  for (int l = 0; l < kLanes; l++) {
    const uint64_t mask = uint64_t((1 << kPlaces) - 1) << (l * kPlaces);
    Check("gone", l, uint64_t(__builtin_popcountll(gone & mask)), m.left[l].size());
  }
  for (size_t i = 0; i < waiters->size();) {
    Waiter& w = (*waiters)[i];
    w.place &= ~won;
    w.load = w.load && !(w.m2 && in.sure.valid);
    const bool sure = !w.place && !w.load;
    seen.waits_sure += sure;
    seen.waits_bet += !sure && !w.view && !(w.hold && w.load);
    Check("an operand", int(i), sure, q.sure({true, false, w.src.from}, now) && !q.OnlyFirm(w.src, now));
    Check("an operand on a bet", int(i), !w.view && !(w.hold && w.load), q.ready(w.src, now));
    if (sure) {
      waiters->erase(waiters->begin() + long(i));
      continue;
    }
    w.place &= ~gone;
    i++;
  }
  for (int l = 0; l < kLanes; l++)
    for (int s = 0; s < 3 && in.ins[l].valid; s++) {
      if (!in.ins[l].src[s].used) {
        Check("nothing to wait for", s, Get(dut->wait_o, (3 * l + s) * kWaitW, kWaitW), 0);
        continue;
      }
      const uint64_t wait = Get(dut->wait_o, (3 * l + s) * kWaitW, kWaitW);
      Check("one thing to wait for", s, __builtin_popcountll(wait) <= 1, 1);
      waiters->push_back({in.ins[l].src[s], wait >> 1, 0, bool(wait & 1), false, false});
    }
  for (Waiter& w : *waiters) {
    w.view = w.place & ~started;
    w.hold = w.load && !Means(in.bet, w.src.from);
    w.m2 = Means(in.m2, w.src.from);
  }
}

static void Reset(Vslop_ooo_iq_top* dut) {
  dut->rst_ni = 0;
  Drive(dut, {});
  Clock(dut);
  Clock(dut);
  dut->rst_ni = 1;
  Clock(dut);
  Clock(dut);
}

// N additions, each of the one before, spread over the queues: one starts per
// cycle. kind 0: all in one queue, 1: in turn, 2: at random.
static void Chain(Vslop_ooo_iq_top* dut, int kind) {
  const int n = 60;
  int sent = 0, done = 0, waiting[kLanes] = {};
  uint64_t first = 0, last = 0;
  Reg before;
  for (int t = 0; done < n && t < 400; t++) {
    Inputs in;
    bool entered[kLanes] = {};
    for (int l = 0; l < kLanes && sent < n; l++) {
      const int queue = kind == 0 ? 0 : kind == 1 ? sent % kLanes : int(Rnd(kLanes));
      if (entered[queue] || waiting[queue] == kPlaces) break;
      entered[queue] = true;
      waiting[queue]++;
      Insn& x = in.ins[l];
      x.valid = x.writes = true;
      x.queue = queue;
      x.rob = sent % (2 * kWindow);
      for (int s = 0; s < 2; s++) x.src[s] = {sent > 0, l > 0, before};
      before = x.dst = {0, queue, 1 + sent++ % 60};
    }
    Drive(dut, in);
    Clock(dut);
    for (int l = 0; l < kLanes; l++) {
      if (!Get(dut->go_valid_o, l, 1)) continue;
      waiting[l]--;
      Check("order of a chain", l, Get(dut->go_rob_o, l * kRobW, kRobW), uint64_t(done % (2 * kWindow)));
      if (!done++) first = cycle;
      last = cycle;
    }
  }
  Check("length of a chain", kind, last - first, n - 1);
}

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  auto* dut = new Vslop_ooo_iq_top{&context};
  const Mix mixes[] = {
      // busy, branch, other, chain, flush, pause, slow, loads
      {100, 15, 30, 60, 1, 10, 6},     // everything
      {100, 0, 0, 100, 0, 0, 1},       // long chains
      {100, 0, 0, 0, 0, 0, 1},         // hardly any dependency: full speed
      {100, 60, 10, 30, 3, 5, 4},      // branches
      {100, 20, 40, 60, 40, 10, 4},    // flush after flush
      {100, 5, 70, 80, 1, 10, 12},     // slow results: the queues fill up
      {100, 10, 30, 60, 1, 70, 4},     // the second ALU mostly lent
      {25, 15, 30, 60, 5, 10, 6},      // almost empty
      {100, 10, 30, 95, 1, 5, 2, 90},  // chains behind loads
      {60, 10, 40, 80, 3, 5, 1, 90},   // the same, not so full
  };
  for (int kind = 0; kind < 3; kind++) {
    Reset(dut);
    Chain(dut, kind);
  }
  for (const Mix& mix : mixes) {
    Reset(dut);
    Queues q, was;                     // was: at the start of the cycle before
    Core core;
    std::vector<Waiter> waiters;
    Moves moves;
    Inputs before;
    for (uint64_t now = 1; now < 20000; now++) {
      const Inputs in = NextInputs(&core, mix, q, now);
      Drive(dut, in);
      Clock(dut);                      // now they are in the input registers,
      if (now > 1) {                   // and the outputs show the cycle before
        Compare(dut, moves);
        Follow(dut, &waiters, before, moves, was, now - 1);
      }
      q.Begin(in, now);
      was = q;
      moves = Step(&q, in, now);
      for (const Insn& x : in.ins)
        for (int s = 0; s < 2 && x.valid && !in.flush; s++) {
          if (!x.src[s].used) continue;
          seen.just_announced += Means(in.sure, x.src[s].from);
          for (const Insn& g : moves.go) seen.just_started += Means({g.valid && g.writes, g.dst}, x.src[s].from);
        }
      Others(&core, mix, in, q, moves, now);
      before = in;
    }
  }
  Happened("instructions started", seen.started);
  Happened("times both queues started one", seen.both);
  Happened("times an older one had to wait", seen.older_waits);
  Happened("flushes", seen.flush);
  Happened("times a queue was full", seen.full);
  Happened("times the second ALU was lent although one was ready", seen.paused);
  Happened("operands announced early for certain", seen.firm);
  Happened("started on a bet", seen.on_bet);
  Happened("of them won it", seen.won);
  Happened("lost it and waited again", seen.lost);
  Happened("operands of one that was still a bet", seen.second);
  Happened("of them two cycles after it, too late to hear that it was lost", seen.hopeless);
  Happened("cycles in which an operand was there for the other queues", seen.waits_sure);
  Happened("cycles in which they could bet on one", seen.waits_bet);
  Happened("operands that started in the cycle their reader came", seen.just_started);
  Happened("operands announced in that cycle", seen.just_announced);
  Happened("operands from the same group, made by an ALU", seen.pair_alu);
  Happened("the same, out of the load pipe", seen.pair_pipe);
  Happened("vset* started for the head", seen.both_go);
  Happened("operands from f registers", seen.fp);
  return Finish(dut, "ALU queues");
}
