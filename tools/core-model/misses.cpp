// How often caches, TLBs and predictors of many sizes miss, all counted in one
// pass over a trace and without any timing (docs/CORE_MODEL.md, "Real
// programs"):
//
//   misses [virtual] [cold] TRACE...
//   misses rows [cold] TRACE...       how often would trusting a row at 2 help?
//   misses l1 [virtual] [cold] TRACE...   8-way cache sizes with both TLBs
//   misses check                      are the tables as large as they say?
//
// prints the sum over all traces, one line `name count` per event. What counts
// in a trace is the same as in the core model: the regions between perf
// markers, or without markers everything after the first quarter, which only
// fills the tables. The caches are looked up with physical addresses as far as
// the trace has them; `virtual` leaves them out, like the core model does.
// `cold` starts every region with empty tables, to compare two traces that
// differ before it.
// l1 counts mapping records across the entire trace. The two without_map
// counters count measured instructions and data accesses outside machine
// mode that lack an explicit page record, even with virtual selected.
#include <array>
#include <cinttypes>
#include <cstdlib>
#include <deque>
#include <memory>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include "cache.h"
#include "model.h"
#include "predictor.h"
#include "trace.h"

namespace {

constexpr uint64_t kNone = ~UINT64_C(0);

bool counting = false;

struct Counter {
  std::string name;
  uint64_t n = 0;
  void Add(bool event = true) { n += event && counting; }
};

// ---- Caches ----

struct L1 {
  Counter misses;
  Cache tags;
};

L1 MakeL1(const std::string& name, int kib, int ways, bool lately = false) {
  return {{name + "." + std::to_string(kib) + "K." + std::to_string(ways) + "way" + (lately ? ".used" : "")},
          MakeCache(kib * 16 / ways, ways, lately)};
}

bool Miss(L1* c, uint64_t line) {
  if (Find(&c->tags, line)) return false;
  Insert(&c->tags, line);
  c->misses.Add();
  return true;
}

// 8 ways, the victim is an empty way or else pseudo-LRU, like
// rtl/fpga/slop_l2cache.sv.
struct L2 {
  static constexpr int kWays = 8;
  struct Set {
    std::array<uint64_t, kWays> tag;
    uint32_t older = 0;  // bit n: the older half below node n is the upper one
    Set() { tag.fill(kNone); }
  };
  Counter misses;
  std::vector<Set> sets;

  void Look(uint64_t line) {
    Set& s = sets[line % sets.size()];
    int way = 0;
    while (way < kWays && s.tag[way] != line) way++;
    if (way == kWays) {
      misses.Add();
      for (way = 0; way < kWays && s.tag[way] != kNone;) way++;
      if (way == kWays) {
        int node = 1;
        while (node < kWays) node = 2 * node + (s.older >> node & 1);
        way = node - kWays;
      }
      s.tag[way] = line;
    }
    for (int node = way + kWays; node > 1; node /= 2) {
      const uint32_t bit = 1u << node / 2;
      s.older = node & 1 ? s.older & ~bit : s.older | bit;
    }
  }
};

// Second-level caches of all sizes behind one pair of L1 caches.
struct Hierarchy {
  L1 icache, dcache;
  std::vector<L2> l2;
  Counter first;  // lines that the trace had not touched before: no size helps,
                  // or the line came before the trace began
  std::unordered_set<uint64_t> seen;

  void Look(L1* l1, uint64_t line) {
    if (!Miss(l1, line)) return;
    first.Add(seen.insert(line).second);
    for (L2& c : l2) c.Look(line);
  }
};

// ---- TLB ----

struct CountedTlb {
  Counter walks;
  Tlb tlb;

  enum Answer { kHit, kFilled, kWalked };
  Answer Look(uint64_t page) {
    if (Find(&tlb.first, page)) return kHit;
    if (FromSecond(&tlb, page)) return kFilled;
    InsertBoth(&tlb, page);
    walks.Add();
    return kWalked;
  }
};

// ---- Targets of taken branches ----

struct Targets {
  Counter misses;
  bool emptied;  // by traps, xRET, fences, satp and the PMP, as today
  bool code;     // finds the code at the target, as today, not the branch
  Cache tags;

  void Look(const Inst& x) {
    const uint64_t key = code ? x.next >> 3 : x.pc >> 1;
    if (Find(&tags, key)) return;
    Insert(&tags, key);
    misses.Add();
  }
};

// ---- Predictors ----

enum Guessed { kDirections, kReturns, kTargets };
struct Guesser {
  Counter wrong;
  Guessed what;
  Predictor p;
};

// Compare the two- and four-table predictors and change one rule of the
// four-table predictor. Each trains on its own mistakes, including in warmup.
struct Rows {
  Predictor two = MakePredictor({"ahead:8192+early", 0, 8});
  Predictor four = MakePredictor({"ahead4:8192+early", 0, 8});
  Predictor weak = four;
  Counter instructions{"instructions"}, branches{"branches"}, skipped{"before_trap"};
  Counter old{"two_wrong"}, today{"four_wrong"}, trial{"weak_taken_wrong"};
  Counter saved{"corrected"}, lost{"regressed"};

  Rows() { weak.ahead.trust_weak_taken = true; }

  void Step(const Inst& x, bool next_trapped) {
    instructions.Add();
    if (x.cls != kBranch) return;
    branches.Add();
    if (next_trapped) {
      skipped.Add();
      return;
    }
    const auto miss = [&x](Predictor* p) {
      const Guess g = Predict(p, x);
      Train(p, x, g);
      return g.wrong;
    };
    old.Add(miss(&two));
    const bool baseline = miss(&four), changed = miss(&weak);
    today.Add(baseline);
    trial.Add(changed);
    saved.Add(baseline && !changed);
    lost.Add(!baseline && changed);
  }
};

enum class Mode { All, Rows, L1 };

struct Machine {
  Mode mode;
  std::unique_ptr<Rows> rows;
  Counter mappings{"map_records"}, no_code{"instructions_without_map"}, no_data{"data_without_map"};
  std::vector<Counter> insts;
  std::vector<L1> icaches, dcaches;
  std::vector<Hierarchy> hierarchies;
  std::vector<CountedTlb> tlbs;
  std::vector<Targets> targets;
  std::vector<Guesser> guessers;
};

enum Kind {
  kInsts, kUser, kSupervisor, kMachine, kBranches, kTaken, kDirectJumps, kIndirectJumps, kCalls,
  kReturnJumps, kLoads, kStores, kAtomics, kMisaligned, kFloats, kVectors, kCsrs, kFences,
  kSatps, kTraps, kGaps, kKinds
};
const char* const kNames[kKinds] = {
    "instructions", "user", "supervisor", "machine", "branches", "taken", "jal", "indirect",
    "calls", "returns", "loads", "stores", "atomics", "misaligned", "fp", "vector", "csr",
    "sfence", "satp", "traps", "gaps"};

Machine MakeMachine(Mode mode = Mode::All) {
  Machine m;
  m.mode = mode;
  if (mode == Mode::Rows) {
    m.rows = std::make_unique<Rows>();
    return m;
  }
  for (const char* name : kNames) m.insts.push_back({name});
  if (mode == Mode::L1) {
    for (int kib : {64, 128}) m.icaches.push_back(MakeL1("icache", kib, 8, true));
    for (int kib : {32, 64, 128}) m.dcaches.push_back(MakeL1("dcache", kib, 8, true));
    m.tlbs.push_back({{"tlbselective.32+2048"}, MakeTlb(32, 2048, true)});
    return m;
  }
  for (int kib : {8, 16, 32, 64})
    for (int ways : {2, 4, 8}) {
      m.icaches.push_back(MakeL1("icache", kib, ways));
      m.dcaches.push_back(MakeL1("dcache", kib, ways));
    }
  // With the replacement of the RTL since #176.
  for (int kib : {32, 64}) m.icaches.push_back(MakeL1("icache", kib, 8, true));
  m.dcaches.push_back(MakeL1("dcache", 32, 8, true));
  // Behind today's L1 caches, and behind the larger ones planned in #176.
  for (int small : {1, 0}) {
    const std::string name = small ? "l2" : "l2behind32K";
    Hierarchy h = {MakeL1(name + ".icache", small ? 8 : 32, small ? 2 : 8),
                   MakeL1(name + ".dcache", small ? 16 : 32, small ? 4 : 8), {}, {name + ".first"},
                   {}};
    for (int kib : {128, 256, 512, 1024, 2048, 4096, 8192}) {
      h.l2.push_back({{name + "." + std::to_string(kib) + "K"}, {}});
      h.l2.back().sets.resize(size_t(kib) * 16 / L2::kWays);
    }
    m.hierarchies.push_back(h);
  }
  for (int entries : {32, 64, 128, 256})
    m.tlbs.push_back({{"tlb." + std::to_string(entries)}, MakeTlb(entries, 0, false)});
  for (bool selective : {false, true})
    for (int entries : {128, 256, 512, 1024, 2048, 4096})
      m.tlbs.push_back({{(selective ? "tlbselective.32+" : "tlb.32+") + std::to_string(entries)},
                        MakeTlb(32, entries, selective)});
  m.targets.push_back({{"btb.today"}, true, true, MakeCache(16, 1)});
  for (bool emptied : {true, false})
    for (int ways : {1, 4})
      for (int entries = 16; entries <= 16384; entries *= 2)
        m.targets.push_back({{std::string("btb") + (emptied ? "emptied." : ".") +
                              std::to_string(entries) + "." + std::to_string(ways) + "way"},
                             emptied, false, MakeCache(entries / ways, ways)});
  for (const char* pred :
       {"counters:64", "counters:4096", "ahead:512", "ahead:1024", "ahead:2048", "ahead:4096",
        "ahead:8192", "ahead:16384", "ahead:65536", "ahead:2048+1024", "ahead:2048+4096",
        "ahead:8192+4096", "ahead:2048+early", "ahead:8192+early", "ahead4:8192+early",
        "tage:1024", "tage:4096", "tagebig:4096", "tagebig:16384"})
    m.guessers.push_back({{std::string("direction.") + pred}, kDirections, MakePredictor({pred, 0, 8})});
  for (int returns : {4, 8, 16, 32, 64})
    m.guessers.push_back({{"return." + std::to_string(returns)}, kReturns,
                          MakePredictor({"counters:1", 0, returns})});
  m.guessers.push_back({{"target.last"}, kTargets, MakePredictor({"counters:1", 1, 8})});
  m.guessers.push_back({{"target.path"}, kTargets, MakePredictor({"counters:1", 2, 8})});
  for (int bits : {8, 9, 10, 11, 12, 13}) {
    m.guessers.push_back({{"target.3x" + std::to_string(1 << bits)}, kTargets,
                          MakePredictor({"counters:1", 3, 8})});
    m.guessers.back().p.jumps = Jpred(8, bits);
  }
  return m;
}

int64_t JumpOffset(uint32_t w) {
  const auto bits = [w](int from, int n, int to) { return (w >> from & ((1u << n) - 1)) << to; };
  if ((w & 3) == 3) {
    const uint32_t v = bits(31, 1, 20) | bits(12, 8, 12) | bits(20, 1, 11) | bits(21, 10, 1);
    return int64_t(int32_t(v << 11)) >> 11;
  }
  const uint32_t v = bits(12, 1, 11) | bits(8, 1, 10) | bits(9, 2, 8) | bits(6, 1, 7) |
                     bits(7, 1, 6) | bits(2, 1, 5) | bits(11, 1, 4) | bits(3, 3, 1);
  return int64_t(int32_t(v << 20)) >> 20;
}

// Whether the code can go on at x.next without a trap.
bool Follows(const Inst& x) {
  if (x.cls == kJal) return x.next == x.pc + uint64_t(JumpOffset(x.insn));
  if (x.next == x.pc + x.len) return true;
  if (x.cls == kBranch) return x.next == x.pc + uint64_t(BranchOffset(x.insn));
  return x.cls == kJalr || (x.cls == kSystem && !IsSfence(x.insn));
}

// One trace on its way through the machine.
struct Replay {
  Machine* m;
  uint64_t asid = 0;
  bool use_pages = true;
  std::unordered_map<uint64_t, uint64_t> pages;  // from page records
  // Looked up last, so certainly there now:
  uint64_t code_line = kNone, data_line = kNone, code_page = kNone, data_page = kNone;

  uint64_t Line(const Inst& x, uint64_t va, bool* missing) const {
    if (x.priv == 3) return va >> kLineShift;
    va = Tagged(va, asid);
    const auto it = pages.find(va & ~UINT64_C(4095));
    // QEMU omits identity maps. An absent record can also mean that
    // physical addresses are unavailable. Count either as a limitation.
    if (it == pages.end()) *missing = true;
    return (!use_pages || it == pages.end() ? va : it->second | (va & 4095)) >> kLineShift;
  }

  void Data(uint64_t line) {
    if (line == data_line) return;
    data_line = line;
    for (L1& c : m->dcaches) Miss(&c, line);
    for (Hierarchy& h : m->hierarchies) h.Look(&h.dcache, line);
  }
  void Translate(const Inst& x, uint64_t va, uint64_t* newest) {
    const uint64_t page = PageOf(va, asid);
    if (x.priv == 3 || page == *newest) return;
    // The page walk of today's core reads through the data cache.
    const auto answer = m->tlbs[0].Look(page);
    if (answer == CountedTlb::kWalked)
      for (int level = 2; level >= LeafLevel(va); level--)
        Data(PteAddress(va, level) >> kLineShift);
    bool changed = m->mode == Mode::L1 && answer != CountedTlb::kHit;
    for (size_t i = 1; i < m->tlbs.size(); i++) changed |= m->tlbs[i].Look(page) != CountedTlb::kHit;
    if (changed) code_page = data_page = kNone;  // code and data share a TLB
    *newest = page;
  }

  void Step(const Inst& x, bool next_trapped) {
    if (m->rows) return m->rows->Step(x, next_trapped);
    const bool mem = x.cls == kLoad || x.cls == kStore || x.cls == kAmo;
    const bool jumps = !next_trapped && Jumps(x);
    const bool events[kKinds] = {
        true, x.priv == 0, x.priv == 1, x.priv == 3, x.cls == kBranch,
        x.cls == kBranch && jumps, x.cls == kJal, x.cls == kJalr && !x.ret, x.call, x.ret,
        x.cls == kLoad, x.cls == kStore, x.cls == kAmo, mem && x.aux % x.size != 0, x.cls == kFp,
        x.cls == kVector, x.cls == kCsr, IsSfence(x.insn), WritesSatp(x),
        x.trap, !next_trapped && !Follows(x)};
    for (int k = 0; k < kKinds; k++) m->insts[k].Add(events[k]);

    bool code_missing = false, data_missing = false;
    for (uint64_t va : {x.pc, x.pc + x.len - 1}) {
      Translate(x, va, &code_page);
      const uint64_t line = Line(x, va, &code_missing);
      if (line == code_line) continue;
      code_line = line;
      for (L1& c : m->icaches) Miss(&c, line);
      for (Hierarchy& h : m->hierarchies) h.Look(&h.icache, line);
    }
    if (mem && !(x.priv == 3 && x.aux < 0x80000000u)) {
      Translate(x, x.aux, &data_page);
      Data(Line(x, x.aux, &data_missing));
    }
    if (m->mode == Mode::L1) {
      m->no_code.Add(code_missing);
      m->no_data.Add(data_missing);
    }

    if (jumps)
      for (Targets& t : m->targets) t.Look(x);
    if (!next_trapped && (jumps || x.cls == kBranch))
      for (Guesser& g : m->guessers) {
        if (g.what == kDirections && x.cls != kBranch) continue;
        if (g.what == kReturns && !x.call && !x.ret) continue;
        const Guess guess = Predict(&g.p, x);
        Train(&g.p, x, guess);
        g.wrong.Add(guess.wrong && (g.what == kDirections ||
                                    (g.what == kReturns ? x.ret : x.cls == kJalr && !x.ret)));
      }

    if (events[kSatps]) asid = x.aux >> 44 & 0xffff;
    if (IsSfence(x.insn))
      for (CountedTlb& t : m->tlbs) Fence(&t.tlb, x, asid);
    if (EmptiesTargets(x)) code_page = data_page = kNone;
    if (EmptiesTargets(x) || next_trapped)
      for (Targets& t : m->targets)
        if (t.emptied) t.tags = MakeCache(t.tags.sets, t.tags.ways);
    if ((x.insn & 0x707f) == 0x100f) {  // FENCE.I
      code_line = kNone;
      for (L1& c : m->icaches) c.tags = MakeCache(c.tags.sets, c.tags.ways, c.tags.lately);
      for (Hierarchy& h : m->hierarchies)
        h.icache.tags = MakeCache(h.icache.tags.sets, h.icache.tags.ways);
    }
  }
};

Inst Expand(const Record& r) {
  Inst x = Decode(r.pc, r.insn);
  x.aux = r.aux;
  x.priv = r.info >> 24 & 3;
  x.trap = r.info & kTrapRecord;
  return x;
}

std::vector<Counter*> Counters(Machine* m) {
  if (m->rows) {
    Rows& r = *m->rows;
    return {&r.instructions, &r.branches, &r.skipped, &r.old, &r.today, &r.trial, &r.saved, &r.lost};
  }
  std::vector<Counter*> all;
  if (m->mode == Mode::L1)
    all = {&m->insts[kInsts], &m->mappings, &m->no_code, &m->no_data};
  else
    for (Counter& c : m->insts) all.push_back(&c);
  for (L1& c : m->icaches) all.push_back(&c.misses);
  for (L1& c : m->dcaches) all.push_back(&c.misses);
  for (Hierarchy& h : m->hierarchies) {
    all.push_back(&h.first);
    for (L2& c : h.l2) all.push_back(&c.misses);
  }
  for (CountedTlb& t : m->tlbs) all.push_back(&t.walks);
  for (Targets& t : m->targets) all.push_back(&t.misses);
  for (Guesser& g : m->guessers) all.push_back(&g.wrong);
  return all;
}

// Empties all tables and keeps the counts.
void Empty(Machine* m) {
  Machine fresh = MakeMachine(m->mode);
  const std::vector<Counter*> from = Counters(m), to = Counters(&fresh);
  for (size_t i = 0; i < from.size(); i++) to[i]->n = from[i]->n;
  *m = std::move(fresh);
}

void RunRecords(TraceFile* file, bool use_pages, bool cold, Machine* m, bool marked, uint64_t total) {
  Replay replay = {};
  replay.m = m;
  replay.use_pages = use_pages;
  counting = false;
  uint64_t n = 0;
  bool have = false;
  Inst x;
  std::vector<Record> pending;
  for (Record r; Read(file, &r);) {
    if (r.info & kPageRecord) {
      if (m->mode == Mode::L1) {
        // The page records precede the instruction they describe.
        // Retire the previous instruction before applying a new map.
        ++m->mappings.n;  // whole trace, including warmup
        pending.push_back(r);
      } else if (use_pages) replay.pages[r.pc] = r.aux;
      continue;
    }
    const Inst next = Expand(r);
    if (have) {
      x.next = next.pc;
      x.taken = x.next != x.pc + x.len;
      replay.Step(x, next.trap);
    }
    for (const Record& page : pending) replay.pages[page.pc] = page.aux;
    pending.clear();
    x = next;
    have = true;
    if (marked) {
      const int mark = PerfMark(r);
      if (mark) counting = mark == 1;
      if (mark == 1 && cold) {
        Empty(m);
        replay.code_line = replay.data_line = kNone;
        if (m->mode == Mode::L1) replay.code_page = replay.data_page = kNone;
      }
    } else {
      counting = n++ >= total / 4;
    }
  }
}

void Run(const std::string& path, bool use_pages, bool cold, Machine* m) {
  uint64_t total = 0;
  bool marked = false;
  TraceFile first = OpenTrace(path);
  for (Record r; Read(&first, &r);) {
    total += !(r.info & kPageRecord);
    marked = marked || PerfMark(r) == 1;
  }
  Close(&first);
  TraceFile file = OpenTrace(path);
  RunRecords(&file, use_pages, cold, m, marked, total);
  Close(&file);
}

// A weakly taken row beats a fast counter saying not taken in the trial
// alone. A confident tagged entry still beats the row.
bool CheckRows() {
  Machine m = MakeMachine(Mode::Rows);
  counting = true;
  Inst x = Decode(0x80000000, 0x00000463);  // beq x0, x0, .+8
  x.taken = true;
  x.next = x.pc + 8;
  for (Predictor* p : {&m.rows->four, &m.rows->weak})
    p->ahead.At(-1).counts.of[0] = 2;
  m.rows->Step(x, true);
  m.rows->Step(x, false);
  Empty(&m);  // counts survive, predictor state does not
  Rows& r = *m.rows;
  if (r.branches.n != 2 || r.skipped.n != 1 || r.today.n != 1 || r.trial.n != 0 ||
      r.saved.n != 1 || r.lost.n != 0 || r.weak.ahead.next != 0) return false;
  Bpred::Block& b = r.weak.ahead.At(-1);
  b.counts.of[0] = 2;
  b.match[0] = true;
  b.read[0].counter = -2;
  return !r.weak.ahead.Guess(x.pc);
}

// An initially unmapped page moves between two loads. The first load
// must still use its original instruction and data lines. Both are in
// one page, so the one walk fetches three more lines in the data cache.
bool CheckL1(bool physical) {
  constexpr Record load{0x4000, 0x4040, 0x3003, 0};
  const Record records[] = {load, {0x4000, 0x8000, 0, kPageRecord}, load, {0x4004, 0, 0x13, 0}};
  TraceFile t{std::tmpfile(), false, ""};
  if (!t.file) return false;
  const bool wrote = std::fwrite(records, sizeof records, 1, t.file) == 1;
  std::rewind(t.file);
  Machine m = MakeMachine(Mode::L1);
  RunRecords(&t, physical, false, &m, false, 3);
  Close(&t);
  if (!wrote || m.insts[kInsts].n != 2 || m.mappings.n != 1 || m.no_code.n != 1 ||
      m.no_data.n != 1 || m.tlbs[0].walks.n != 1) return false;
  for (const L1& c : m.icaches)
    if (c.misses.n != (physical ? 2u : 1u)) return false;
  for (const L1& c : m.dcaches)
    if (c.misses.n != (physical ? 5u : 4u)) return false;
  return true;
}

// Goes through some loops four times. A table that has room for everything in
// the loop misses only in the first round, one of half the size again and again.
int Check() {
  constexpr uint32_t kJump = 0xa009, kRead = 0x3003;  // c.j .+2; ld x0, 0(x0)
  struct Loop {
    uint32_t insn;
    int length, code_step, data_step, priv;
    std::vector<std::pair<std::string, int>> events;  // -n: must be more than n
  };
  const Loop loops[] = {
      {kJump, 8192, 2, 0, 3,
       {{"btb.8192.1way", 8192}, {"btb.8192.4way", 8192}, {"btb.4096.4way", -8192},
        {"icache.16K.2way", 256}, {"icache.8K.8way", -256}}},
      {kRead, 512, 0, 64, 3, {{"dcache.32K.4way", 512}, {"dcache.16K.8way", -512}}},
      // One line and one page more: the code.
      {kRead, 3000, 0, 64, 3, {{"l2.256K", 3001}, {"l2.128K", -3001}}},
      {kRead, 200, 0, 4160, 0, {{"tlb.256", 201}, {"tlb.32+256", 201}, {"tlb.32+128", -201}}}};
  int mistakes = !CheckRows();
  if (!CheckL1(true) || !CheckL1(false)) {
    std::fprintf(stderr, "L1 mapping check failed\n");
    mistakes++;
  }
  for (const Loop& loop : loops) {
    Machine m = MakeMachine();
    Replay replay = {};
    replay.m = &m;
    counting = true;
    for (int i = 0; i < 4 * loop.length; i++) {
      Inst x = Decode(0x80000000 + uint64_t(i % loop.length * loop.code_step), loop.insn);
      x.next = x.pc + x.len;
      x.aux = 0x90000000 + uint64_t(i % loop.length * loop.data_step);
      x.priv = loop.priv;
      replay.Step(x, false);
    }
    for (const auto& [name, want] : loop.events) {
      int64_t n = -1;
      for (const Counter* c : Counters(&m))
        if (c->name == name) n = int64_t(c->n);
      if (want > 0 ? n == want : n > -want) continue;
      std::printf("%s: %" PRId64 " misses instead of %s%d\n", name.c_str(), n,
                  want > 0 ? "" : "more than ", std::abs(want));
      mistakes++;
    }
  }
  std::printf("misses check: %s\n", mistakes ? "FAILED" : "OK");
  return mistakes ? 1 : 0;
}

}  // namespace

int main(int argc, char** argv) {
  bool use_pages = true, cold = false;
  Mode mode = Mode::All;
  std::vector<std::string> traces;
  for (int i = 1; i < argc; i++) {
    const std::string arg = argv[i];
    if (arg == "virtual") use_pages = false;
    else if (arg == "rows" || arg == "l1") {
      if (mode != Mode::All) {
        std::fprintf(stderr, "misses: select only one study mode (rows or l1)\n");
        return 2;
      }
      mode = arg == "rows" ? Mode::Rows : Mode::L1;
    } else if (arg == "cold") cold = true;
    else traces.push_back(arg);
  }
  if (traces == std::vector<std::string>{"check"}) return Check();
  if (traces.empty()) {
    std::fprintf(stderr, "misses [virtual] [cold] TRACE...\nmisses rows [cold] TRACE...\n"
                         "misses l1 [virtual] [cold] TRACE...\nmisses check\n");
    return 2;
  }
  Machine m = MakeMachine(mode);
  for (const std::string& path : traces) {
    Empty(&m);
    Run(path, use_pages && mode != Mode::Rows, cold, &m);
  }
  if (mode == Mode::L1 && use_pages && (m.no_code.n || m.no_data.n))
    std::fprintf(stderr, "misses l1: some accesses lack page records and use tagged virtual addresses. "
                         "QEMU may omit identity mappings.\n");
  for (const Counter* c : Counters(&m)) std::printf("%-26s %12" PRIu64 "\n", c->name.c_str(), c->n);
}
