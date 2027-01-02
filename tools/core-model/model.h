// The two core models: the in-order core and the out-of-order
// one (docs/CORE_MODEL.md). Both replay a trace and count cycles.
#ifndef SLOP_CORE_MODEL_MODEL_H_
#define SLOP_CORE_MODEL_MODEL_H_

#include <algorithm>
#include <cstdint>
#include <vector>

#include "cache.h"
#include "predictor.h"
#include "trace.h"

// Caches, TLB and memory, the same for both models.
struct MemoryConfig {
  int icache = 8, iways = 2;   // KiB; out of order also 0: never misses
  int dcache = 16, dways = 4;
  int used = 0;                // 1: they replace what was not used lately, like the RTL
                               // since #176, 0: what a counter for all sets says
  int lat = 1;                 // cycles to the first word from memory
  int tlb = 32;                // entries, 0: every translation is free
  int tlb2 = 0;                // entries of a second level, 4 ways, 0: none
  int fence = 0;               // SFENCE.VMA: 0 empties both levels, 1 drops only what it
                               // names (traces from QEMU). The RTL empties the first and
                               // drops the sets of the address in the second
  int l2 = 0, l2ways = 8;      // KiB, 0: none
  int l2lat = 12;              // cycles to the first word from the L2
};

// What happens to a dirty line that has to make room for a new one.
enum Victim {
  kVictimBeats,   // its 8 beats follow the new line on the bus
  kVictimBehind,  // a memory write of its own follows the new line
  kVictimFirst,   // it is written before the new line is asked for
};

struct InOrderConfig {
  PredictorConfig pred;
  MemoryConfig mem;
  int lanes = 2;
  int btb = 16, btbways = 1;  // target buffer entries (they hold the code at the target)
  int btbkeep = 0;    // 1: nothing empties it, as if it held only addresses
  int queue = 2;      // instructions waiting in ID
  int front = 0;      // extra stages between fetch and ID
  int load = 2;       // cycles from a load to an instruction that uses it
  int mul = 2, mulh = 3;
  int victim = kVictimBehind;
};

// The queues hold an instruction from rename until it starts, the load
// queue until it retires, the store queue until it is in the cache.
struct OooConfig {
  PredictorConfig pred = {"tage:1024", 2, 8};
  MemoryConfig mem;
  int width = 2;        // instructions renamed and retired per cycle
  int fetch = 8;        // bytes per cycle, one aligned block
  int jumps = 1;        // taken branches fetch gets through per cycle
  int btb = 256, btbways = 1;  // branches whose target fetch knows in time
  int btbmiss = 3;      // cycles until decode has the target otherwise
  int front = 5;        // cycles from fetch to rename
  int fq = 16;          // instructions waiting for rename
  int window = 32;      // reorder buffer
  int iqint = 12, iqmem = 8, iqmul = 2;
  int lq = 8, sq = 8;
  int snaps = 8;        // copies of the register map, one per open branch
  int pregs = 64;       // physical integer registers
  int alus = 2, branches = 1, mems = 1;  // started per cycle
  int alu = 1, load = 3, mul = 4;        // cycles until a user may start
  int recover = 3;      // cycles from a wrong branch's start to the next fetch
  int misses = 2;       // requests to memory at once
  bool tree_l2 = false; // first invalid, then per-set 8-way tree PLRU
  int victim = kVictimBeats;
  // Yes or no:
  int per_l1 = 0;       // each L1 can fill only one line at a time, within misses
  int cross_line = 0;   // fetch the second half of an instruction on the next line
  int pairbranch = 1;   // two branches may be renamed in one cycle
  int wholegroup = 0;   // rename waits until the second one has a place too
  int guessstores = 0;  // loads pass stores with unknown addresses unless they
                        // need them (a perfect guess: an upper limit)
  int halves = 0;       // ALUs in two halves, one cycle between them
  int early = 0;        // moves and small additions done while renaming
  int plantbug = 0;     // for the self-check: some wrong guesses cost nothing
  // The rules of docs/OOO_DESIGN.md. 0: the simpler core of the tables in
  // docs/CORE_MODEL.md.
  int lag = 0;          // cycles from a result to the earliest retirement
  int flush = 0;        // no snapshots: rename goes on this many cycles after a
                        // wrong branch has retired; snaps then limits the
                        // branches in the window
  int split = 0;        // a queue of iqint/2 for each ALU: one instruction enters
                        // and one starts per cycle, branches only in the first
  int hold = 0;         // cycles an instruction keeps its place in it after the start
  int turn = 0;         // cycles until rename can fill a free place again, in the
                        // window and in all queues. A load or store then keeps its
                        // place in the memory queue until the cache has answered
  int slow = 0;         // slow units start through the second ALU's slot. Their
                        // results take the same slot (1) or the load's (2)
  int csr_head = 0;     // with head: common trap and status CSRs may share the window
  int head = 0;         // vector, atomic, FP and device instructions start when
                        // nothing older can fail any more, one after the other,
                        // and younger ones go on. Their results come `head`
                        // cycles later than alone. 0: alone
  int fp = 0;           // with head: 0 all FP there, 1 not its loads and stores,
                        // 2 a queue for the FPU, 3 and an FPU with a new
                        // instruction in every cycle
  int utlb = 0;         // entries of a small TLB in front of the TLB, direct-mapped
  int utlb2m = 0;       // entries beside it for 2 MiB blocks, direct-mapped
  int clmul = 0;        // carry-less multiply: cycles until a user may start, and
  int clmulbusy = 1;    // until the next one may; 0: like an addition
  int blocking = 0;     // the data cache answers nothing while a line comes
  int sure = 0;         // until nothing older can fail any more, a load or store
                        // does not ask for a missing page (1) or a missing line (2)
  int learn = 0;        // branches that retire per cycle: the predictor learns one
                        // at a time. 0: no limit
};

// One trace region of the out-of-order model. A trap hides the actual
// destination of the preceding instruction, so keep those guesses apart.
struct PredictionCounts {
  struct Events {
    uint64_t total = 0, misses = 0;
    void Count(bool miss) { ++total; misses += miss; }
  };
  Events direction, indirect, returns, before_trap, btb;
};

struct Result {
  std::vector<uint64_t> cycles;  // per region of the trace
  std::vector<uint64_t> rtl;     // the same from the trace
  std::vector<uint64_t> insts;
  std::vector<PredictionCounts> predictions;
  uint64_t wrong = 0, imiss = 0, dmiss = 0, walks = 0;  // inside the regions
  uint64_t l2_hits = 0, l2_misses = 0, dirty_evictions = 0;  // accepted L1 fills
  // Per instruction, the cycle; all but `retire` only out of order:
  std::vector<uint64_t> retire;
  std::vector<uint64_t> rename, done;  // done: a store's address is known
  std::vector<bool> guessed_wrong;
};

Result RunInOrder(const Trace& t, const InOrderConfig& cfg);
Result RunOoo(const Trace& t, const OooConfig& cfg);

// ---- shared by both models ----

constexpr int kLineShift = 6;
constexpr int kBeats = 8;  // 64-bit bus beats of a line

int FpCycles(const Inst& x);  // cycles in EX, docs/CORE.md

// Cycles the RTL spent on vector instruction i. An instruction stays in WB
// while the next one keeps MEM busy, so the time of a vector load or store is
// found at the instruction before it. Behind a vector operation, which has a
// time of its own, both stay with that one. A vset takes one cycle.
inline uint64_t VectorCycles(const std::vector<Inst>& in, size_t i) {
  const auto memory = [](const Inst& x) { return (x.insn & 127) != 0x57; };
  const auto works = [&](const Inst& x) {
    return x.cls == kVector && !memory(x) && (x.insn >> 12 & 7) != 7;
  };
  const auto delta = [&](size_t k) { return std::max<uint64_t>(1, in[k].rtl - in[k - 1].rtl); };
  if (i < 2) return 1;
  if (!memory(in[i])) return works(in[i]) ? delta(i) : 1;
  // Two that retired together: the first one has the time.
  const size_t k = i > 2 && in[i - 1].rtl == in[i - 2].rtl ? i - 2 : i - 1;
  return works(in[k]) ? 1 : delta(k);
}

struct Events {
  uint64_t imiss, dmiss, walks;
  uint64_t l2_hits = 0, l2_misses = 0, dirty_evictions = 0;
};
// Called as instruction i retires, with the events so far: adds those of a
// region at its end.
inline void CountEvents(const Trace& t, size_t i, size_t* region, Events now, Result* r) {
  if (*region == t.regions.size()) return;
  const Region& g = t.regions[*region];
  if (i != g.first && i != g.last) return;
  const bool end = i == g.last;
  if (end) {
    ++*region;
    // The same sample would be added for the old region and subtracted
    // for the new one. Their contributions cancel at a shared boundary.
    if (*region < t.regions.size() && t.regions[*region].first == i) return;
  }
  const uint64_t sign = end ? 1 : -1;
  r->imiss += sign * now.imiss;
  r->dmiss += sign * now.dmiss;
  r->walks += sign * now.walks;
  r->l2_hits += sign * now.l2_hits;
  r->l2_misses += sign * now.l2_misses;
  r->dirty_evictions += sign * now.dirty_evictions;
}

// Address space tag: user addresses of different processes are different
// memory. Kernel addresses (upper half) are shared.
inline uint64_t Tagged(uint64_t va, uint64_t asid) {
  return int64_t(va) < 0 ? va : va | asid << 40;
}
// Page of an address: the trace has no page sizes, so kernel text and the
// linear map count as 2 MiB pages, everything else as 4 KiB.
inline int PageShift(uint64_t va) { return va >= UINT64_C(0xffffffd600000000) ? 21 : 12; }
inline int LeafLevel(uint64_t va) { return PageShift(va) == 21 ? 1 : 0; }
// Where a page walk reads. Page tables are taken as dense: neighbours in the
// address space share a line.
inline uint64_t PteAddress(uint64_t va, int level) {
  const uint64_t offset = va >> (12 + 9 * level) << 3 & ((UINT64_C(1) << 56) - 1);
  return UINT64_C(1) << 62 | uint64_t(level) << 56 | offset;
}

// The TLB: all entries of the first level are compared, a second one has 4 ways.
struct Tlb {
  Cache first, second;  // second: without lines if there is none
  bool selective;       // SFENCE.VMA drops only what it names, not everything
};
constexpr int kTlb2Lat = 4;  // cycles until an entry of the second level is there

inline Tlb MakeTlb(int entries, int second, bool selective) {
  return {MakeCache(1, entries ? entries : 1), MakeCache(second / 4, 4), selective};
}
// Number of a page. User pages have their address space above bit 28.
inline uint64_t PageOf(uint64_t va, uint64_t asid) { return Tagged(va, asid) >> PageShift(va); }
// After a miss in the first level: whether the second one had the page.
inline bool FromSecond(Tlb* t, uint64_t page) {
  if (t->second.lines.empty() || !Find(&t->second, page)) return false;
  Insert(&t->first, page);
  return true;
}
inline void InsertBoth(Tlb* t, uint64_t page) {
  Insert(&t->first, page);
  if (!t->second.lines.empty()) Insert(&t->second, page);
}
// x is an SFENCE.VMA. Which pages are global is not in the trace: kernel pages
// stay when x names an address space.
inline void Fence(Tlb* t, const Inst& x, uint64_t asid) {
  const bool one = x.insn >> 15 & 31, space = x.insn >> 20 & 31;
  const uint64_t va = uint64_t(int64_t(x.aux << 37) >> 25), of = space ? x.aux >> 32 : asid;
  for (Cache* c : {&t->first, &t->second})
    for (Cache::Line& l : c->lines)
      if (!t->selective || (one ? l.tag == PageOf(va, of) : !space || l.tag >> 28 == of)) l = {};
}
// A write to satp or the PMP: code is translated or allowed in a new way.
inline bool ChangesFetch(const Inst& x) {
  const uint32_t csr = x.insn >> 20;
  return WritesSatp(x) || (WritesCsr(x) && csr >= 0x3a0 && csr < 0x3f0);
}
// The target buffer holds code, so these empty it, with xRET, SFENCE.VMA and
// FENCE.I among them. Every trap does, too.
inline bool EmptiesTargets(const Inst& x) { return x.cls == kSystem || ChangesFetch(x); }

#endif  // SLOP_CORE_MODEL_MODEL_H_
