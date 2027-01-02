// The out-of-order core. Per cycle, in this order: retire, start
// ready instructions, rename, fetch. Only the right path is in the trace:
// after a wrong guess fetch waits for the branch and then for the recovery,
// and what a wrong path would do to the caches is not modelled.
#include <algorithm>
#include <deque>

#include "model.h"

namespace {

constexpr uint64_t kNever = ~UINT64_C(0);
constexpr size_t kNone = ~size_t(0);
constexpr int kHeadPlaces = 4, kFpPlaces = 6;  // queues of `head` and `fp`
constexpr int kPageFill = 8;                      // cycles a page more takes that only the big TLB has
constexpr int kLoadPipe = 3;                      // cycles from a load to its users, at best
constexpr int kTold = 2;                          // cycles until everybody knows that an
                                                  // instruction cannot fail any more

// One instruction between rename and retirement.
struct Entry {
  size_t source[3] = {kNone, kNone, kNone};  // the instructions its operands come from
  uint64_t done = kNever;             // cycle a user of the result may start
  uint64_t closed = 0;                // from then on it cannot fail any more
  bool head = false;                  // starts when nothing older can fail
  bool eliminated = false;            // done while renaming
  int half = 0;                       // ALU half (split: queue) it is sent to
};

// Whose places rename has to wait for.
enum Holder {
  kQueue0, kQueue1, kMemQueue, kSlowQueue, kHeadQueue, kFpuQueue, kReorder, kStores, kHolders
};

struct Fill {
  uint64_t line, ready;
  const Cache* owner;
};

// L1 caches, TLB, optional L2 and memory. A miss is timed as in the RTL:
// request, `lat` cycles, 8 beats, replay.
struct Memory {
  MemoryConfig cfg;
  int misses, victim;
  bool per_l1;
  Cache l1i, l1d, l2;
  TreeL2 tree;
  Tlb tlb;
  std::deque<Fill> fills;
  uint64_t bus_free = 0, walker_free = 0;
  Events seen = {0, 0, 0};
};

// Cycle in which the lookup repeated after the refill answers; kNever if no
// more requests fit. `now` is the cycle of the lookup that missed.
uint64_t Refill(Memory* m, Cache* l1, uint64_t line, uint64_t now) {
  while (!m->fills.empty() && m->fills.front().ready <= now) m->fills.pop_front();
  if (int(m->fills.size()) >= m->misses) return kNever;
  if (m->per_l1)
    for (const Fill& f : m->fills)
      if (f.owner == l1) return kNever;
  int lat = m->cfg.lat;
  if (m->cfg.l2) {
    const bool tree = !m->tree.sets.empty();
    if (tree ? m->tree.Access(line) : Find(&m->l2, line) != nullptr) {
      ++m->seen.l2_hits;
      lat = m->cfg.l2lat;
    } else {
      ++m->seen.l2_misses;
      lat += m->cfg.l2lat;
      if (!tree) Insert(&m->l2, line);
    }
  }
  const bool dirty = Insert(l1, line);
  if (dirty) ++m->seen.dirty_evictions;
  uint64_t request = now + 1;
  if (dirty && m->victim == kVictimFirst)
    request = std::max(request + kBeats + 1, m->bus_free) + lat + kBeats;
  const uint64_t first_beat = std::max(request + lat, m->bus_free);
  const uint64_t ready = first_beat + kBeats + 1;
  m->bus_free = first_beat + kBeats;
  if (dirty && m->victim != kVictimFirst)
    m->bus_free += kBeats + (m->victim != kVictimBehind ? 0 : m->cfg.l2 ? m->cfg.l2lat : lat);
  m->fills.push_back({line, ready, l1});
  return ready;
}

// When a lookup at `now` gets its line: now on a hit.
uint64_t Lookup(Memory* m, Cache* l1, uint64_t line, uint64_t now, uint64_t* counter) {
  if (l1->lines.empty()) return now;  // size 0: never misses
  if (Find(l1, line)) {
    for (const Fill& f : m->fills)
      if (f.line == line && f.ready > now && (!m->per_l1 || f.owner == l1)) return f.ready;
    return now;
  }
  const uint64_t ready = Refill(m, l1, line, now);
  if (ready != kNever) ++*counter;
  return ready;
}

// The same for an access that cannot be repeated: it waits for a request.
uint64_t LookupWait(Memory* m, Cache* l1, uint64_t line, uint64_t now, uint64_t* counter) {
  uint64_t ready = Lookup(m, l1, line, now, counter);
  // Fills finish in bus order. The first one can free a shared slot but
  // leave this L1 busy, so retry until both limits allow the request.
  while (ready == kNever) ready = Lookup(m, l1, line, m->fills.front().ready, counter);
  return ready;
}

void MarkDirty(Memory* m, uint64_t line) {
  if (m->l1d.lines.empty()) return;
  if (Cache::Line* l = Find(&m->l1d, line)) l->dirty = true;
}

// When the translation is there.
uint64_t Translate(Memory* m, const Inst& x, uint64_t va, uint64_t asid, uint64_t now) {
  const uint64_t page = PageOf(va, asid);
  if (x.priv == 3 || !m->cfg.tlb || Find(&m->tlb.first, page)) return now;
  if (FromSecond(&m->tlb, page)) return now + kTlb2Lat;
  uint64_t at = std::max(now, m->walker_free);
  for (int level = 2; level >= LeafLevel(va); level--)
    at = 1 + LookupWait(m, &m->l1d, PteAddress(va, level) >> kLineShift, at + 1, &m->seen.dmiss);
  m->seen.walks++;
  m->walker_free = at;
  InsertBoth(&m->tlb, page);
  return at;
}

// Without the head queue these instructions wait for an empty window
// (#192). FP loads and stores also need special handling because only
// integer registers are renamed.
bool Alone(const Inst& x) {
  return x.cls == kAmo || x.cls >= kFp || x.io || x.rd >= 32 || x.rs2 >= 32;
}

// slop_ooo_decode.open_csr: these CSRs go to the head without closing
// rename. The supervisor and machine addresses differ by bit 9.
bool OpenCsr(uint32_t csr) {
  if (csr == 0xc01) return true;  // time
  const uint32_t s = csr & ~0x200u;
  return s == 0x100 || s == 0x104 || s == 0x105 || (s >= 0x140 && s <= 0x144);
}

// slop_ooo_head compares the old and new status words. The trace gives the
// source register but no old status. Conservatively treat a replacement or
// any set/clear touching the mask as a change. A five-bit immediate cannot
// set or clear these fields. Assume the head sees the mask in time.
bool StatusMayChange(const Inst& x, uint64_t mask) {
  const uint32_t csr = x.insn >> 20;
  if ((csr != 0x100 && csr != 0x300) || !WritesCsr(x)) return false;
  return (x.insn >> 12 & 3) == 1 || (x.rs1 && (x.aux & mask));
}

// Where an instruction waits. The options `head` and `fp` let more than one
// of the instructions above into the window.
enum Place { kWindow, kAtHead, kFpQueue, kAlone };
Place PlaceOf(const Inst& x, const OooConfig& cfg) {
  if (!Alone(x)) return kWindow;
  if (cfg.head && cfg.csr_head && x.cls == kCsr && OpenCsr(x.insn >> 20)) return kAtHead;
  if (!cfg.head || x.cls == kCsr || x.cls == kSystem) return kAlone;
  if (x.cls == kVector || x.cls == kAmo || x.io) return kAtHead;
  if (x.cls == kFp) return cfg.fp < 2 ? kAtHead : kFpQueue;
  if (x.cls != kFence) return cfg.fp ? kWindow : kAtHead;  // FP loads and stores
  // A FENCE only counts between older stores and younger loads.
  const bool order = (x.insn >> 24 & 5) && (x.insn >> 20 & 10);
  return (x.insn & 0x707f) == 0x0f && !order ? kWindow : kAtHead;
}
// At the head: does it have to wait for older loads? Mode changes can
// overlap draining stores. Other memory operations also wait for stores.
bool HeadMemory(const Inst& x) {
  if (x.cls == kCsr) return StatusMayChange(x, 0xe1800);  // SUM, MXR, MPRV, MPP
  return x.cls == kVector ? (x.insn & 127) != 0x57 : x.cls != kFp;
}
bool HoldsLoads(const Inst& x) {
  return HeadMemory(x) && !(x.cls == kVector && (x.insn & 127) == 0x07);
}

// The scalar registers of a vector instruction, which the trace reader leaves out.
struct Scalars {
  int rd, rs1, rs2;
};
Scalars ScalarsOf(const Inst& x) {
  if (x.cls != kVector) return {x.rd, x.rs1, x.rs2};
  const uint32_t w = x.insn;
  const int f3 = w >> 12 & 7, rd = w >> 7 & 31, a = w >> 15 & 31, b = w >> 20 & 31;
  if ((w & 127) != 0x57) return {0, a, (w >> 26 & 3) == 2 ? b : 0};      // load, store
  if (f3 == 7) return {rd, w >> 30 == 3 ? 0 : a, w >> 30 == 2 ? b : 0};  // vset
  if (f3 == 5) return {0, 32 + a, 0};                                    // .vf
  if (w >> 26 == 0x10 && f3 == 1) return {32 + rd, 0, 0};                // vfmv.f.s
  if (w >> 26 == 0x10 && f3 == 2) return {rd, 0, 0};                     // vmv.x.s, vcpop
  return {0, f3 == 4 || f3 == 6 ? a : 0, 0};                             // .vx
}

// Fetch starts again behind it. With `head` a CSR write only does that if it
// changes how code is translated or what it may do.
bool RestartsFetch(const Inst& x, const OooConfig& cfg) {
  if (x.cls != kCsr || !cfg.head) return x.cls == kSystem;
  // Scalar F2 has no vector state. Of the status fields only FS can steer.
  if (cfg.csr_head) return ChangesFetch(x) || StatusMayChange(x, 0x6000);
  const uint32_t csr = x.insn >> 20;
  return ChangesFetch(x) || (WritesCsr(x) && (csr == 0x100 || csr == 0x300));
}

int AloneCycles(const std::vector<Inst>& in, size_t i, const OooConfig& cfg) {
  const Inst& x = in[i];
  if (x.cls == kVector) return int(VectorCycles(in, i));
  if (x.io) return i ? int(std::max<uint64_t>(1, x.rtl - in[i - 1].rtl)) : 1;
  if (x.cls == kFp) return FpCycles(x);
  if (x.cls == kAmo) return cfg.load + 1;
  if (x.cls == kLoad) return cfg.load;
  return 1;
}

bool IsMem(const Inst& x) { return x.cls == kLoad || x.cls == kStore; }
bool IsClmul(const Inst& x) {
  return x.cls == kBext && (x.insn & 0xfe00007f) == 0x0a000033 && (x.insn >> 12 & 7) - 1 < 3;
}
bool IsMul(const Inst& x, const OooConfig& cfg) {
  return x.cls == kMul || x.cls == kMulh || x.cls == kDiv || (cfg.clmul && IsClmul(x));
}
// Branches that can be guessed wrong: a direct jump is checked in decode.
bool CanFail(const Inst& x) { return x.cls == kBranch || x.cls == kJalr; }

// A move or the addition of a small constant (addi, li, lui, mv).
bool SimpleAdd(const Inst& x) {
  if (x.cls != kAlu) return false;
  if (x.len == 4) return (x.insn & 0x707f) == 0x13 || (x.insn & 127) == 0x37;
  const int f3 = x.insn >> 13 & 7;
  if ((x.insn & 3) == 0) return true;
  if ((x.insn & 3) == 1) return f3 == 0 || f3 == 2 || f3 == 3;
  return f3 == 4 && !(x.insn >> 12 & 1);
}

}  // namespace

Result RunOoo(const Trace& t, const OooConfig& cfg) {
  const std::vector<Inst>& in = t.insts;
  const size_t n = in.size();
  Result r;
  r.retire.assign(n, 0);
  r.rename = r.done = r.retire;
  r.guessed_wrong.assign(n, false);
  r.predictions.resize(t.regions.size());

  Predictor pred = MakePredictor(cfg.pred);
  Cache btb = MakeCache(cfg.btb / cfg.btbways, cfg.btbways);
  Memory mem;
  mem.cfg = cfg.mem;
  mem.misses = cfg.misses;
  mem.per_l1 = cfg.per_l1;
  mem.victim = cfg.victim;
  mem.l1i = MakeCache(cfg.mem.icache * 1024 / 64 / cfg.mem.iways, cfg.mem.iways, cfg.mem.used);
  mem.l1d = MakeCache(cfg.mem.dcache * 1024 / 64 / cfg.mem.dways, cfg.mem.dways, cfg.mem.used);
  if (cfg.mem.l2) {
    const int sets = cfg.mem.l2 * 1024 / 64 / cfg.mem.l2ways;
    if (cfg.tree_l2) mem.tree.sets.resize(sets);
    else mem.l2 = MakeCache(sets, cfg.mem.l2ways);
  }
  mem.tlb = MakeTlb(cfg.mem.tlb, cfg.mem.tlb2, cfg.mem.fence);

  // Everything between fetch and retirement, by index.
  size_t ring = 256;
  const int in_front = cfg.fq + cfg.width * cfg.front;
  while (ring < size_t(cfg.window + in_front + 64)) ring *= 2;
  std::vector<Entry> entry(ring);
  std::vector<uint64_t> arrives(ring, 0);  // cycle rename may take it
  std::vector<Guess> guesses(ring);         // from fetch through training at retirement
  auto at = [&](size_t i) -> Entry& { return entry[i & (ring - 1)]; };
  auto guess = [&](size_t i) -> Guess& { return guesses[i & (ring - 1)]; };

  size_t retired = 0, renamed = 0, fetched = 0;  // next instruction of each step
  size_t writer[64];                             // last writer of a register
  std::fill(writer, writer + 64, kNone);
  std::vector<size_t> q_int, q_mem, q_mul;       // not started, oldest first
  std::deque<size_t> written;                    // retired stores not in the D$ yet
  int loads = 0, stores = 0, snaps = 0, regs = 0, halves[2] = {0, 0};
  uint64_t div_free = 0, resume = 1;             // resume: next fetch
  bool have_low = false;                        // first parcel of in[fetched] is here
  size_t waits_for = kNone;                      // wrong guess that stopped fetch
  bool alone = false;                            // the window holds one instruction
  size_t region = 0;
  size_t writing = kNone;                        // store whose line is there at write_at
  uint64_t write_at = 0, asid = 0;
  std::deque<size_t> q_head, holders;            // start at the head; those that hold loads
  int status_holds = 0;                         // mode changes hold younger stores too
  std::vector<size_t> q_fp;
  // Rename needs counts per queue. Scan only the places still held, even
  // when most queues are idle. Refills can release them out of order.
  struct Held { uint64_t until; Holder queue; };
  std::vector<Held> held;
  size_t pending[kHolders] = {};
  std::vector<uint64_t> late;                    // slow: cycles whose slot a result takes
  Cache pages = MakeCache(std::max(1, cfg.utlb), 1);  // small TLB
  Cache blocks = MakeCache(std::max(1, cfg.utlb2m), 1);
  size_t wrong = kNone;                          // wrong branch that has not retired
  uint64_t open_at = 0;                          // flush: rename goes on
  uint64_t clmul_free = 0, fpu_free = 0, line_there = 0, head_free = 0;

  auto ready = [&](size_t source, uint64_t now) {
    return source == kNone || source < retired || at(source).done <= now;
  };
  // Nothing older than instruction i can fail any more, and everybody knows it.
  // What the head has started itself is no question for the head.
  auto certain = [&](size_t i, uint64_t now) {
    for (size_t k = retired; k < i; k++)
      if (!(at(i).head && at(k).head) && (at(k).closed == kNever || at(k).closed + kTold > now))
        return false;
    return true;
  };
  // Small TLB: whether it has the page of a load or store, and when it has.
  // slop_mmu also reports a large mapping when translation is off.
  // As in Translate(), assume M-mode data accesses are bare. The trace
  // has neither effective MPRV state nor precise leaf page sizes.
  auto big = [&](const Inst& x) {
    return cfg.utlb2m && (x.priv == 3 || !cfg.mem.tlb || PageShift(x.aux) == 21);
  };
  auto block_hit = [&](const Inst& x) {
    return cfg.utlb && big(x) && Find(&blocks, x.aux >> 21);
  };
  auto page_here = [&](const Inst& x) {
    return !cfg.utlb || Find(&pages, x.aux >> 12) || block_hit(x);
  };
  auto page_there = [&](const Inst& x, uint64_t when) {
    // big_ok supplies the page even if the shared TLB evicted it.
    if (block_hit(x)) return when;
    if (!cfg.utlb || Find(&pages, x.aux >> 12)) return Translate(&mem, x, x.aux, asid, when);
    Insert(&pages, x.aux >> 12);
    if (big(x)) Insert(&blocks, x.aux >> 21);
    return Translate(&mem, x, x.aux, asid, when + kPageFill);
  };
  // A place is free from cycle `when` on.
  auto leave = [&](Holder h, uint64_t when) {
    if (cfg.turn || cfg.hold) {
      held.push_back({when + cfg.turn, h});
      ++pending[h];
    }
  };
  auto used = [&](Holder h, size_t inside) { return int(inside + pending[h]); };
  // Slots that results of slow units take in this cycle.
  auto taken = [&](uint64_t now) {
    const int slots = int(std::count(late.begin(), late.end(), now));
    late.erase(std::remove(late.begin(), late.end(), now), late.end());
    return slots;
  };
  // Runs an instruction alone or at the head: when it is done.
  auto run = [&](size_t i, uint64_t now, int extra) {
    const Inst& x = in[i];
    uint64_t done = now + extra + AloneCycles(in, i, cfg);
    if (!x.io && (IsMem(x) || x.cls == kAmo)) {
      const uint64_t pa = Translate(&mem, x, x.aux, asid, now);
      const uint64_t line = Tagged(x.aux, asid) >> kLineShift;
      done += LookupWait(&mem, &mem.l1d, line, pa, &mem.seen.dmiss) - now;
      if (x.cls != kLoad) MarkDirty(&mem, line);
    }
    return done;
  };

  for (uint64_t now = 1; retired < n; now++) {
    // With no instructions in the window, no stores to drain and no
    // reserved result slots, only fetch or a rename arrival can make
    // progress. Queue places expiring in between are released below.
    if (retired == renamed && now < resume && written.empty() && late.empty()) {
      const uint64_t arrival = renamed < fetched ? arrives[renamed & (ring - 1)] : kNever;
      now = std::max(now, std::min(resume, arrival));
    }

    // ---- Retire ----
    bool fp_retired = false;                     // one FP register per cycle
    int learned = 0;
    for (int k = 0; k < cfg.width && retired < renamed; k++) {
      const size_t i = retired;
      const Inst& x = in[i];
      const bool single = alone || at(i).head;
      if (at(i).head && k > 0) break;
      const bool store = x.cls == kStore && !single;
      if (at(i).done > now) break;
      if (cfg.lag) {
        // Loads and stores have to pass the load pipe, however soon their users start.
        const int pipe = !single && IsMem(x) ? kLoadPipe - (x.cls == kLoad ? cfg.load : 1) : 0;
        if (at(i).done + cfg.lag + pipe > now) break;
      }
      if (cfg.flush && i == wrong && k > 0) break;
      if (store) {
        // The data goes from the registers to the store queue, like an instruction of its own.
        const size_t s = at(i).source[1];
        if (!ready(s, now)) break;
        if (cfg.lag && s != kNone && s + 64 > i && at(s).done + 1 + cfg.lag > now) break;
      }
      if (cfg.head && x.rd >= 32 && fp_retired) break;
      if (cfg.learn && CanFail(x) && learned++ == cfg.learn) break;
      fp_retired |= x.rd >= 32;
      if (store) written.push_back(i);
      if (x.cls == kLoad && !single) loads--;
      if (at(i).head && HoldsLoads(x)) {
        holders.pop_front();
        if (x.cls == kCsr) status_holds--;
      }
      if (cfg.flush && CanFail(x)) snaps--;
      leave(kReorder, now);
      if (i == wrong) {
        wrong = kNone;
        open_at = now + cfg.flush;
      }
      if (x.rd != 0 && x.rd < 32) regs--;
      if (WritesSatp(x)) asid = x.aux >> 44 & 0xffff;
      if (IsSfence(x.insn)) Fence(&mem.tlb, x, asid);
      const Guess& a = guess(i);
      Train(&pred, x, a);
      r.retire[i] = now;
      r.done[i] = at(i).done;
      r.guessed_wrong[i] = a.wrong;
      CountEvents(t, i, &region, mem.seen, &r);
      // CountEvents advances at the exclusive end, so a shared boundary
      // belongs to the next region. Account for the guess before reusing its slot.
      if (region < t.regions.size() && i >= t.regions[region].first) {
        PredictionCounts& counts = r.predictions[region];
        r.wrong += a.wrong;
        if (a.btb_lookup) counts.btb.Count(a.btb_miss);
        if (CanFail(x)) {
          if (in[i + 1].trap) counts.before_trap.Count(a.wrong);
          else if (x.cls == kBranch) counts.direction.Count(a.wrong);
          else if (x.ret) counts.returns.Count(a.wrong);
          else counts.indirect.Count(a.wrong);
        }
      }
      retired++;
      // The hardware tags small-page entries with the data privilege,
      // SUM and MXR. Invalidate this untagged copy on a possible change.
      if (RestartsFetch(x, cfg) || (i + 1 < n && in[i + 1].trap) ||
          (at(i).head && x.cls == kCsr && HeadMemory(x))) {
        std::fill(pages.lines.begin(), pages.lines.end(), Cache::Line());
        if (cfg.utlb2m) std::fill(blocks.lines.begin(), blocks.lines.end(), Cache::Line());
      }
      if (waits_for == i) {  // xRET and the like, or a trap behind it
        waits_for = kNone;
        resume = now + cfg.recover;
      }
      if (single) {
        if (alone && cfg.flush) open_at = now + cfg.flush;
        alone = false;
        break;
      }
    }

    // ---- Start: oldest ready first ----
    // At the head: nothing older can fail. If it goes to memory, older loads
    // have their data and older stores are written. The next one starts in the
    // last cycle of the one before. Arithmetic cannot fail once it has started.
    if (!q_head.empty() && now >= head_free) {
      const size_t i = q_head.front();
      const Inst& x = in[i];
      Entry& e = at(i);
      // A mode change waits for older loads. Older stores already have
      // their addresses and may finish draining after the change.
      const bool memory = HeadMemory(x);
      const bool drain = memory && x.cls != kCsr;
      bool go = (!drain || written.empty()) && certain(i, now);
      for (size_t s : e.source) go = go && ready(s, now);
      for (size_t k = retired; k < i && go && memory; k++) {
        if (at(k).head) continue;
        if (in[k].cls == kLoad) go = at(k).done <= now;
        if (in[k].cls == kStore && drain) go = false;
      }
      if (go) {
        q_head.pop_front();
        leave(kHeadQueue, now);
        e.done = run(i, now, cfg.head);
        e.closed = memory ? e.done : now;
        head_free = e.done - 1;
        if (cfg.slow == 2 && e.done > now + kLoadPipe && ScalarsOf(x).rd && x.cls != kLoad)
          late.push_back(e.done - kLoadPipe);
      }
    }
    for (size_t k = 0; k < q_fp.size() && now >= fpu_free; k++) {
      const size_t i = q_fp[k];
      Entry& e = at(i);
      if (!ready(e.source[0], now) || !ready(e.source[1], now) || !ready(e.source[2], now)) continue;
      const int cycles = FpCycles(in[i]);
      e.done = now + cfg.head + cycles;
      fpu_free = now + (cfg.fp == 3 && cycles < 17 ? 1 : cycles);
      q_fp.erase(q_fp.begin() + long(k));
      leave(kFpuQueue, now);
      break;
    }
    int alus = cfg.alus, branches = cfg.branches;
    int half_free[2] = {(cfg.alus + 1) / 2, cfg.alus / 2};
    if (cfg.slow == 1) {
      const int slots = taken(now);
      alus -= slots;
      half_free[1] -= slots;
    }
    auto start_slow = [&] {
      for (size_t k = 0; k < q_mul.size(); k++) {
        const size_t i = q_mul[k];
        const Inst& x = in[i];
        if (!ready(at(i).source[0], now) || !ready(at(i).source[1], now)) continue;
        if (now < (x.cls == kDiv ? div_free : IsClmul(x) ? clmul_free : 0)) continue;
        const uint64_t done = now + (x.cls == kDiv ? x.aux + 1 : IsClmul(x) ? cfg.clmul : cfg.mul);
        at(i).done = done;
        if (x.cls == kDiv) div_free = now + x.aux;
        if (IsClmul(x)) clmul_free = now + cfg.clmulbusy;
        q_mul.erase(q_mul.begin() + long(k));
        leave(kSlowQueue, now);
        if (cfg.slow) {
          alus--;
          half_free[1]--;
        }
        if (cfg.slow) late.push_back(std::max(now, done - (cfg.slow == 1 ? 1 : kLoadPipe)));
        break;
      }
    };
    if (cfg.slow && (half_free[1] > 0 || cfg.alus < 2)) start_slow();
    for (size_t k = 0; k < q_int.size() && alus > 0;) {
      const size_t i = q_int[k];
      const Inst& x = in[i];
      Entry& e = at(i);
      bool go = !CanFail(x) || branches > 0;
      for (size_t s : e.source) {
        // A result reaches the other half one cycle later.
        const bool other = cfg.halves && s != kNone && s >= retired && !IsMem(in[s]) &&
                           !IsMul(in[s], cfg) && at(s).half != e.half;
        go = go && ready(s, now - other);
      }
      if ((cfg.halves || cfg.split) && half_free[e.half] <= 0) go = false;
      if (!go) {
        k++;
        continue;
      }
      alus--;
      if (cfg.halves || cfg.split) {
        half_free[e.half]--;
        halves[e.half]--;
      }
      e.done = now + cfg.alu;
      if (CanFail(x)) {
        e.closed = now + 3;
        branches--;
        if (!cfg.flush) snaps--;
        if (waits_for == i && guess(i).wrong) {
          waits_for = kNone;
          resume = now + cfg.recover;
          if (cfg.flush) wrong = i;
        }
      }
      leave(cfg.split ? Holder(e.half) : kQueue0, now + cfg.hold);
      q_int.erase(q_int.begin() + long(k));
    }
    int mems = cfg.slow == 2 && taken(now) ? 0 : cfg.mems;
    int ports = cfg.blocking && now < line_there ? 0 : cfg.mems;
    bool unknown_store = false;
    for (size_t k = 0; k < q_mem.size() && mems > 0;) {
      const size_t i = q_mem[k];
      const Inst& x = in[i];
      Entry& e = at(i);
      bool go = ready(e.source[0], now);
      uint64_t done = now + 1, closed = now + 5;
      if (x.cls == kStore) {
        // Its address goes to the store queue; the data follows on its own.
        if (!go) unknown_store = true;
        else if (cfg.sure && !page_here(x) && !certain(i, now)) go = false;
        else closed = page_there(x, now) + 5;
      } else if (go) {
        const size_t s = x.store ? i - x.store : kNone;
        const bool queued =
            s != kNone && (s >= retired || (!written.empty() && s >= written.front()));
        const bool blind = unknown_store && !cfg.guessstores;
        // The first try finds the page. From then on the load cannot fail,
        // even if its data comes later.
        if (!blind && page_here(x)) e.closed = std::min(e.closed, closed);
        if (blind) {
          go = false;
        } else if (queued) {
          // The store queue has the data. A store with only a part of it
          // has to reach the cache first.
          go = x.covered &&
               (s < retired || (at(s).done <= now + 1 && ready(at(s).source[1], now)));
          done = now + cfg.load;
        } else if (((cfg.sure && !page_here(x)) ||
                    (cfg.sure > 1 && !Find(&mem.l1d, Tagged(x.aux, asid) >> kLineShift))) &&
                   !certain(i, now)) {
          go = false;
        } else if (ports > 0) {
          const uint64_t pa = page_there(x, now + cfg.load - 1);
          const uint64_t data =
              Lookup(&mem, &mem.l1d, Tagged(x.aux, asid) >> kLineShift, pa, &mem.seen.dmiss);
          go = data != kNever;
          done = data + 1;
          closed = pa + 6 - cfg.load;
          if (go && data > now + cfg.load - 1) line_there = std::max(line_there, data);
          ports--;
        } else {
          go = false;
        }
      }
      if (!go) {
        k++;
        continue;
      }
      mems--;
      e.done = done;
      e.closed = std::min(e.closed, closed);
      q_mem.erase(q_mem.begin() + long(k));
      if (cfg.turn) leave(kMemQueue, (x.cls == kLoad ? done - cfg.load : now) + kLoadPipe + 2);
    }
    if (!cfg.slow) start_slow();
    // A retired store is written in a cycle in which no load needs the port.
    if (ports > 0 && !written.empty()) {
      const Inst& x = in[written.front()];
      const uint64_t line = Tagged(x.aux, asid) >> kLineShift;
      if (writing != written.front()) {
        const uint64_t pa = Translate(&mem, x, x.aux, asid, now);
        write_at = Lookup(&mem, &mem.l1d, line, pa, &mem.seen.dmiss);
        if (write_at != kNever) {
          writing = written.front();
          if (write_at > now) line_there = std::max(line_there, write_at);
        }
      }
      if (writing == written.front() && now >= write_at) {
        MarkDirty(&mem, line);
        written.pop_front();
        stores--;
        leave(kStores, now);
      }
    }

    // ---- Rename ----
    for (size_t k = 0; k < held.size();) {
      if (held[k].until > now) {
        ++k;
      } else {
        --pending[held[k].queue];
        held[k] = held.back();
        held.pop_back();
      }
    }
    bool entered[2] = {false, false};
    auto queue_of = [&](const Inst& x) {  // split: the emptier queue, -1: no room
      int best = -1, least = cfg.iqint / 2;
      for (int q = CanFail(x) || cfg.alus < 2 ? 0 : 1; q >= 0; q--) {
        const int places = used(Holder(q), size_t(halves[q]));
        if (entered[q] || places >= least) continue;
        best = q;
        least = places;
      }
      return best;
    };
    auto fits = [&](size_t i) {
      const Inst& x = in[i];
      const Place place = PlaceOf(x, cfg);
      if (place == kAlone) return i == retired && written.empty();
      if (used(kReorder, i - retired) >= cfg.window) return false;
      if (x.rd != 0 && x.rd < 32 && regs + 32 >= cfg.pregs) return false;
      if (place == kAtHead) return used(kHeadQueue, q_head.size()) < kHeadPlaces;
      if (place == kFpQueue) return used(kFpuQueue, q_fp.size()) < kFpPlaces;
      if (x.cls == kLoad && !holders.empty()) return false;
      if (x.cls == kStore && status_holds) return false;
      if (IsMem(x))
        return used(kMemQueue, q_mem.size()) < cfg.iqmem &&
               (x.cls == kLoad ? loads < cfg.lq : used(kStores, size_t(stores)) < cfg.sq);
      if (IsMul(x, cfg)) return used(kSlowQueue, q_mul.size()) < cfg.iqmul;
      if (CanFail(x) && snaps >= cfg.snaps) return false;
      if (cfg.early && SimpleAdd(x)) return true;
      if (cfg.split) return queue_of(x) >= 0;
      return used(kQueue0, q_int.size()) < cfg.iqint;
    };
    auto arrived = [&](size_t i) { return i < fetched && arrives[i & (ring - 1)] <= now; };
    bool branch_seen = false, fp_renamed = false;
    const bool open = wrong == kNone && now >= open_at;
    for (int k = 0; k < cfg.width && open && !alone && arrived(renamed) && fits(renamed); k++) {
      const size_t i = renamed;
      const Inst& x = in[i];
      const Place place = PlaceOf(x, cfg);
      if (cfg.wholegroup && k == 0 && arrived(i + 1) && !Alone(in[i + 1]) && !fits(i + 1)) break;
      if (CanFail(x)) {
        if (branch_seen && !cfg.pairbranch) break;
        branch_seen = true;
      }
      if (cfg.head && x.rd >= 32) {
        if (fp_renamed) break;
        fp_renamed = true;
      }
      Entry& e = at(i);
      e = Entry();
      r.rename[i] = now;
      const Scalars regs_of = ScalarsOf(x);
      const int reads[3] = {regs_of.rs1, regs_of.rs2, x.rs3};
      for (int s = 0; s < 3; s++) {
        size_t from = reads[s] ? writer[reads[s]] : kNone;
        // Behind an eliminated instruction: wait for what it waited for.
        if (from != kNone && from >= retired && at(from).eliminated) from = at(from).source[0];
        e.source[s] = from;
      }
      renamed++;
      if (regs_of.rd != 0) writer[regs_of.rd] = i;
      if (x.rd != 0 && x.rd < 32) regs++;
      if (IsMem(x) || CanFail(x) || place == kAtHead) e.closed = kNever;
      if (place == kAlone) {
        alone = true;
        e.done = run(i, now, 1);
        break;
      }
      if (place == kAtHead) {
        e.head = true;
        q_head.push_back(i);
        // As for the other barriers, approximate the hold at rename until
        // retirement. In hardware it gates the memory pipe during execution.
        if (HoldsLoads(x)) {
          holders.push_back(i);
          if (x.cls == kCsr) status_holds++;
        }
      } else if (place == kFpQueue) {
        q_fp.push_back(i);
      } else if (cfg.early && SimpleAdd(x)) {
        // Done, but it still takes its place in the window.
        e.eliminated = true;
        if (e.source[0] == kNone) e.source[0] = e.source[1];
        e.done = now + 1;
      } else if (IsMem(x)) {
        q_mem.push_back(i);
        (x.cls == kLoad ? loads : stores)++;
      } else if (IsMul(x, cfg)) {
        q_mul.push_back(i);
      } else {
        if (cfg.halves) {
          // To the half an unfinished operand comes from, unless that one
          // has much more to do.
          int half = -1;
          for (size_t s : e.source)
            if (!ready(s, now) && !IsMem(in[s]) && !IsMul(in[s], cfg)) half = at(s).half;
          if (half < 0 || halves[half] > halves[1 - half] + 6) half = halves[0] > halves[1];
          e.half = half;
          halves[half]++;
        } else if (cfg.split) {
          e.half = queue_of(x);
          entered[e.half] = true;
          halves[e.half]++;
        }
        q_int.push_back(i);
        if (CanFail(x)) snaps++;
      }
    }

    // ---- Fetch: one aligned block per cycle ----
    if (waits_for != kNone || now < resume || fetched == n) continue;
    if (int(fetched - renamed) >= in_front) continue;
    const Inst& first = in[fetched];
    const uint64_t fetch_pc = first.pc + (have_low ? 2 : 0);
    const uint64_t pa = Translate(&mem, first, fetch_pc, asid, now);
    const uint64_t there =
        Lookup(&mem, &mem.l1i, Tagged(fetch_pc, asid) >> kLineShift, pa, &mem.seen.imiss);
    if (there > now) {
      resume = there == kNever ? now + 1 : there;
      continue;
    }
    uint64_t block = fetch_pc / cfg.fetch;
    for (int jumps = 0; fetched < n && int(fetched - renamed) < in_front;) {
      const size_t i = fetched;
      const Inst& x = in[i];
      if (!have_low && x.pc / cfg.fetch != block) break;
      // A second predicted jump or a wide block may reach a different
      // line without going back through the lookup above.
      if (cfg.cross_line && !have_low && (x.pc >> kLineShift) != (fetch_pc >> kLineShift)) break;
      const uint64_t last = x.pc + x.len - 1;
      // A taken branch can go elsewhere without ever executing another
      // instruction on its second line. Fetch that parcel (and translate
      // its page) before the instruction can arrive or make a prediction.
      if (cfg.cross_line && !have_low && (x.pc >> kLineShift) != (last >> kLineShift)) {
        have_low = true;
        break;
      }
      have_low = false;
      // The end of an instruction that crosses comes with the next block.
      const bool crosses = last / cfg.fetch != block;
      arrives[i & (ring - 1)] = now + cfg.front + crosses;
      Guess& a = guess(i);
      a = Predict(&pred, x);
      fetched++;
      // The mistake of an early version: a branch that crosses two blocks
      // was never looked at. The self-check has to notice it.
      if (cfg.plantbug && crosses) break;
      if (a.wrong || RestartsFetch(x, cfg) || (fetched < n && in[fetched].trap)) {
        waits_for = i;
        break;
      }
      if (x.taken) {
        const bool found = Find(&btb, x.pc >> 1);
        a.btb_lookup = true;
        a.btb_miss = !found;
        const bool known = found || pred.kind == Predictor::kPerfect;
        if (!found) Insert(&btb, x.pc >> 1);
        if (!known) resume = now + cfg.btbmiss + crosses;
        else if (crosses) resume = now + 2;
        if (!known || crosses || ++jumps == cfg.jumps || fetched == n) break;
        block = in[fetched].pc / cfg.fetch;
      } else if (crosses) {
        break;
      }
    }
  }

  for (const Region& g : t.regions) {
    r.cycles.push_back(r.retire[g.last] - r.retire[g.first]);
    r.rtl.push_back(in[g.last].rtl - in[g.first].rtl);
    r.insts.push_back(g.last - g.first);
  }
  return r;
}
