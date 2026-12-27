// Testbench of slop_tlb2, the second level of the TLB (#177).
//
// The reference are page tables, not a copy of the circuit: three address
// spaces, with pages of 4 KiB, 64 KiB, 2 MiB and 1 GiB and a half that is
// global. The testbench plays the MMU. It looks for a page, and after a miss
// it walks these tables, sets D for a store and hands the page in. Meanwhile
// pages change, with SFENCE.VMA at once, late or for one address, and
// lookups and walks are stopped, all in any cycle. What must hold:
//   - a hit is what a walk would find now, or what it could have found since
//     the last SFENCE.VMA for this page;
//   - it is the last thing that was handed in for this page;
//   - a store hits only a page with D;
//   - a page that nothing can have pushed out is found;
//   - answers take the cycles that slop_tlb2.sv says.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <random>
#include <tuple>
#include <vector>

#include "Vslop_tlb2.h"
#include "verilated.h"
#include "verilated_cov.h"

namespace {

constexpr uint64_t kR = 2, kW = 4, kX = 8, kU = 16, kG = 32, kA = 64, kD = 128;
constexpr uint64_t kNapot = UINT64_C(1) << 63;
constexpr int kAsids[] = {0x0001, 0x0002, 0x8001};

std::mt19937_64 rng(0x177);
long checks = 0, fails = 0, now = 0;
int Rnd(int n) { return int(rng() % uint64_t(n)); }
bool Percent(int p) { return Rnd(100) < p; }

void Check(bool ok, const char* what) {
  checks++;
  if (!ok && fails++ < 15) std::printf("FAIL cycle %ld: %s\n", now, what);
}

struct Leaf {
  uint64_t pte = 0;
  int level = 0;
  bool operator==(const Leaf& o) const { return pte == o.pte && level == o.level; }
};
// Shift of a page number: 0, 4 for 64 KiB, 9, 18.
int Shift(const Leaf& l) { return l.pte & kNapot ? 4 : 9 * l.level; }

// ---- Page tables ----

using Key = std::tuple<int, int, uint32_t>;  // shift, address space, number
struct Tables {
  std::map<Key, Leaf> pages;
  std::map<Key, std::vector<Leaf>> before;  // since the last SFENCE.VMA
  std::map<std::tuple<int, uint32_t>, int> shape;  // shift of the pages in 2 MiB
};

bool Global(uint32_t vpn) { return vpn >> 26 & 1; }
int Space(int asid, uint32_t vpn) { return Global(vpn) ? -1 : asid; }

Leaf NewLeaf(int shift, bool global) {
  uint64_t ppn = (rng() & ((UINT64_C(1) << 44) - 1)) >> shift << shift;
  if (shift == 4) ppn |= 8;
  uint64_t flags = 1 | kA | (rng() & (kR | kW | kX | kU | kD));
  if (!(flags & kR)) flags = (flags & ~kW) | kX;
  if (global) flags |= kG;
  return {ppn << 10 | flags | (shift == 4 ? kNapot : 0), shift == 4 ? 0 : shift / 9};
}
int ShapeOf(Tables* t, int space, uint32_t vpn) {
  // Some regions of 1 GiB are one page.
  if ((vpn >> 18) % 5 == 3) return 18;
  auto [it, fresh] = t->shape.try_emplace({space, vpn >> 9}, 0);
  if (fresh) it->second = Percent(50) ? 0 : Percent(50) ? 9 : 4;
  // Half of a table with 64 KiB pages has 4 KiB pages.
  return it->second == 4 && (vpn >> 4 & 1) ? 0 : it->second;
}
// The page for this address, and its place in the tables.
std::pair<const Key, Leaf>* Walk(Tables* t, int asid, uint32_t vpn) {
  const int space = Space(asid, vpn), shift = ShapeOf(t, space, vpn);
  auto [it, fresh] = t->pages.try_emplace({shift, space, vpn >> shift});
  if (fresh) it->second = NewLeaf(shift, Global(vpn));
  return &*it;
}

// ---- What the second level can hold ----

struct Second {
  struct Set {
    std::map<Key, Leaf> last;        // handed in since the set was cleared
    int puts = 0;                    // how many
  };
  std::vector<Set> sets;
  long on_from = 0;                  // all sets are clear in this cycle
  long busy_until = 0;               // no lookup starts before
  long one_until = 0;                // the sets of one address are being cleared
};
Second::Set* SetOf(Second* s, uint32_t vpn, int shift) {
  return &s->sets[(vpn >> shift) % s->sets.size()];
}

struct Counts {
  long lookups, hits[3], store_hits, no_d, global_hits, misses, off, puts, big, full, one, one_twice,
      stops, change_now, change_late, old_hits, resets, flush_in[6], after_put;
};

struct Bench {
  Vslop_tlb2* dut;
  Tables tables;
  Second second;
  Counts n = {};
  std::vector<uint32_t> near;  // pages that are used often
  int places = 8;              // how many
  int change = 3, fence = 2, stop = 3, stray = 5;  // percent, new every 3,000 cycles
  // The request: 0 none, 1 looks, 2 walks
  int state = 0, step = 0, wait = 0;
  uint32_t vpn = 0;
  int asid = 0;
  bool write = false, on = false;
  bool store = false;          // looked for a store in the last cycle
};

uint32_t Pick(Bench* b) {
  while (int(b->near.size()) > b->places) b->near.erase(b->near.begin());
  // Half of them have a small number, so that one can be the number of a page
  // of another size, too.
  while (int(b->near.size()) < b->places)
    b->near.push_back(uint32_t(rng() & (Percent(50) ? 0x7ffffff : 0xfff)));
  uint32_t vpn = b->near[size_t(Rnd(int(b->near.size())))];
  // Neighbours that differ in one bit, or only in the place inside a page.
  if (Percent(b->stray)) vpn ^= 1u << Rnd(27);
  if (Percent(b->stray)) vpn ^= uint32_t(Rnd(16));
  if (Percent(b->stray)) vpn ^= uint32_t(Rnd(512));
  return vpn;
}

void Clock(Bench* b) {
  b->dut->clk_i = 1;
  b->dut->eval();
  b->dut->clk_i = 0;
  b->dut->eval();
  now++;
}

// SFENCE.VMA, for all or for one address: from now on nothing older counts.
void Fence(Bench* b, bool one, uint32_t vpn) {
  b->dut->flush_i = 1;
  b->dut->flush_one_i = one;
  b->dut->flush_vpn_i = vpn;
  b->dut->stop_i = 1;
  auto& before = b->tables.before;
  for (auto it = before.begin(); it != before.end();) {
    const auto [shift, space, number] = it->first;
    it = !one || vpn >> shift == number ? before.erase(it) : std::next(it);
  }
  Second* s = &b->second;
  const bool sweeping = now < s->on_from;
  if (one && now >= s->one_until) {
    b->n.one++;
    for (int shift : {0, 9, 4}) *SetOf(s, vpn, shift) = {};
    if (!sweeping) s->busy_until = now + 4, s->one_until = now + 3;
  } else {
    // A second address while the sets of the first are being cleared: all go.
    if (one) b->n.one_twice++;
    else b->n.full++;
    for (Second::Set& set : s->sets) set = {};
    if (!sweeping) s->on_from = now + long(s->sets.size()) + 1;
  }
}

int PickSpace() { return kAsids[Percent(70) ? 0 : Rnd(3)]; }

// Something else gets this address: with a fence at once, or later.
void Change(Bench* b) {
  const uint32_t vpn = Pick(b);
  const int asid = PickSpace(), space = Space(asid, vpn);
  if (Percent(5) && ShapeOf(&b->tables, space, vpn) != 18) {
    // Other page sizes. That changes a PTE above the leaf, so no address.
    b->tables.shape[{space, vpn >> 9}] = Percent(40) ? 0 : Percent(50) ? 9 : 4;
    for (int shift : {0, 4, 9}) {
      auto from = b->tables.pages.lower_bound({shift, space, vpn >> 9 << (9 - shift)});
      auto to = b->tables.pages.lower_bound({shift, space, ((vpn >> 9) + 1) << (9 - shift)});
      b->tables.pages.erase(from, to);
    }
    Fence(b, false, 0);
    return;
  }
  auto& [key, leaf] = *Walk(&b->tables, asid, vpn);
  const int shift = Shift(leaf);
  b->tables.before[key].push_back(leaf);
  leaf = Percent(30) ? Leaf{leaf.pte ^ kD, leaf.level} : NewLeaf(shift, Global(vpn));
  if (Percent(80)) {
    b->n.change_now++;
    Fence(b, Percent(90), vpn ^ uint32_t(Rnd(1 << shift)));  // any address in the page
  } else {
    b->n.change_late++;
  }
}

void CheckAnswer(Bench* b) {
  Vslop_tlb2* d = b->dut;
  const auto& [key, leaf] = *Walk(&b->tables, b->asid, b->vpn);
  Second* s = &b->second;
  // Is it surely there? Up to four pages find room in a set.
  bool there = false;
  int shift_there = 0;
  for (int shift : {0, 9, 4}) {
    for (int space : {b->asid, -1}) {
      const Second::Set* set = SetOf(s, b->vpn, shift);
      const auto it = set->last.find({shift, space, b->vpn >> shift});
      if (it == set->last.end() || set->puts > 4) continue;
      if (!there && (!b->write || (it->second.pte & kD))) there = true, shift_there = shift;
    }
  }
  const int early = there ? (shift_there == 0 ? 2 : shift_there == 9 ? 3 : 4) : 4;
  if (!d->done_o) {
    Check(!d->hit_o, "a hit without an answer");
    Check(b->on && b->step < early, "the answer is late");
    return;
  }
  Check(b->on || !d->hit_o, "a hit while all sets are cleared");
  if (!d->hit_o) {
    Check(!there || !b->on, "a page that must be there was not found");
    Check(b->step == (b->on ? 4 : 1), "cycle of a miss");
    b->n.misses++;
    b->n.off += !b->on;
    b->state = 2;
    b->wait = Rnd(6);
    return;
  }
  const Leaf got = {d->pte_o, d->level_o};
  const int shift = Shift(got), size = shift == 0 ? 0 : shift == 9 ? 1 : 2;
  Check(b->step == 2 + size, "cycle of a hit");
  bool ok = got == leaf;
  if (!ok && b->tables.before.count(key))
    for (const Leaf& l : b->tables.before[key])
      if (got == l && !ok) ok = true, b->n.old_hits++;
  Check(ok, "a hit is not what a walk finds, nor what it found since SFENCE.VMA");
  Check(!b->write || (got.pte & kD), "a store hits a page without D");
  const auto& last = SetOf(s, b->vpn, shift)->last;
  const auto it = last.find({shift, Space(b->asid, b->vpn), b->vpn >> shift});
  Check(it != last.end() && got == it->second, "a hit is not the last page handed in");
  b->n.hits[size]++;
  b->n.store_hits += b->write;
  b->n.global_hits += (got.pte & kG) != 0;
  b->state = 0;
}

void Cycle(Bench* b) {
  Vslop_tlb2* d = b->dut;
  Second* s = &b->second;
  d->look_i = d->put_i = d->flush_i = d->stop_i = 0;
  d->flush_one_i = Rnd(2);
  d->flush_vpn_i = Pick(b);
  d->look_vpn_i = Pick(b);
  d->put_pte_i = rng();
  d->put_level_i = Rnd(3);
  d->eval();
  const bool busy = now >= s->on_from && now < s->busy_until;
  // (A store may drop a page without D. That writes a set, too.)
  Check(d->busy_o == busy || (d->busy_o && b->store), "busy");
  b->store = b->write && b->state == 1;
  const int phase = b->state == 1 ? b->step : b->state == 2 ? 5 : 0;
  if (b->state == 1) CheckAnswer(b);

  if (now % 3000 == 0) {
    b->places = 1 << Rnd(7);
    b->change = Rnd(3) * Rnd(4);
    b->fence = Rnd(2) * Rnd(5);
    b->stop = Rnd(2) * Rnd(5);
    b->stray = Rnd(3) * 10;
  }
  if (Percent(b->change)) {
    Change(b);
  } else if (Percent(b->fence) || (d->busy_o && Percent(b->fence * 5))) {
    Fence(b, Percent(80), Percent(50) ? b->vpn : Pick(b));
  } else if (Percent(b->stop)) {
    d->stop_i = 1;
    b->n.stops++;
  }
  if (d->flush_i) b->n.flush_in[phase]++;

  // A store that finds a page without D drops it, also if it is stopped just
  // then. Only a set that SFENCE.VMA clears goes before.
  if (phase >= 2 && phase <= 4 && b->on && b->write && !d->flush_i) {
    const int shift = phase == 2 ? 0 : phase == 3 ? 9 : 4;
    auto& last = SetOf(s, b->vpn, shift)->last;
    const auto it = last.find({shift, Space(b->asid, b->vpn), b->vpn >> shift});
    if (it != last.end() && !(it->second.pte & kD)) last.erase(it), b->n.no_d++;
  }
  if (d->stop_i) {
    b->state = 0;
  } else if (b->state == 0 && !d->busy_o && phase == 0 && Percent(80)) {
    b->vpn = Pick(b);
    b->asid = PickSpace();
    b->write = Percent(40);
    b->on = now >= s->on_from;
    b->state = 1;
    b->step = 0;
    d->look_i = 1;
    d->look_vpn_i = b->vpn;
    b->n.lookups++;
  } else if (b->state == 2 && phase == 5 && b->wait-- == 0) {
    auto& [key, leaf] = *Walk(&b->tables, b->asid, b->vpn);
    b->state = 0;
    // No permission: a page fault, and nothing comes in.
    if (!b->write || (leaf.pte & kW)) {
      if (b->write && !(leaf.pte & kD)) {
        b->tables.before[key].push_back(leaf);
        leaf.pte |= kD;
      }
      d->put_i = 1;
      d->put_pte_i = leaf.pte | (rng() & 0x300);  // software's bits
      d->put_level_i = leaf.level;
      const int shift = Shift(leaf);
      b->n.puts++;
      if (shift == 18) b->n.big++;
      if (shift != 18 && now >= s->on_from) {
        Second::Set* set = SetOf(s, b->vpn, shift);
        set->last[key] = leaf;
        set->puts++;
        s->busy_until = now + 2;
      }
    }
  }
  d->eval();
  Clock(b);
  if (b->state == 1) {
    b->step++;
    d->vpn_i = b->vpn;
    d->asid_i = uint16_t(b->asid);
    d->write_i = b->write;
  }
}

void Reset(Bench* b) {
  b->dut->rst_ni = 0;
  b->dut->look_i = b->dut->put_i = b->dut->flush_i = b->dut->stop_i = 0;
  Clock(b);
  Clock(b);
  b->dut->rst_ni = 1;
  b->dut->eval();
  b->state = 0;
  for (Second::Set& set : b->second.sets) set = {};
  b->second.busy_until = b->second.one_until = 0;
  b->second.on_from = now + TLB2_SETS;
  b->n.resets++;
}

// Never means the test is worth less than it says, so that fails.
void Happened(const char* what, long times) {
  std::printf("  %9ld %s\n", times, what);
  Check(times > 0, what);
}

}  // namespace

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  long cycles = 2000000;
  if (argc > 1 && argv[1][0] != '+') cycles = std::atol(argv[1]);
  Bench b;
  b.dut = new Vslop_tlb2{&context};
  b.second.sets.resize(TLB2_SETS);
  b.dut->clk_i = 0;
  b.dut->rst_ni = 1;
  b.dut->eval();
  Reset(&b);
  while (now < cycles && fails < 15) {
    if (Rnd(100000) == 0) Reset(&b);
    Cycle(&b);
  }
  std::printf("%d sets, %ld cycles:\n", TLB2_SETS, now);
  Happened("lookups", b.n.lookups);
  Happened("hits, 4 KiB", b.n.hits[0]);
  Happened("hits, 2 MiB", b.n.hits[1]);
  Happened("hits, 64 KiB", b.n.hits[2]);
  Happened("hits of a store", b.n.store_hits);
  Happened("hits of a global page", b.n.global_hits);
  Happened("hits of a page changed without SFENCE.VMA so far", b.n.old_hits);
  Happened("misses", b.n.misses);
  Happened("misses while all sets are cleared", b.n.off);
  Happened("stores that found a page without D", b.n.no_d);
  Happened("pages handed in", b.n.puts);
  Happened("pages of 1 GiB", b.n.big);
  Happened("SFENCE.VMA for all", b.n.full);
  Happened("SFENCE.VMA for one address", b.n.one);
  Happened("... again while its sets are cleared", b.n.one_twice);
  Happened("SFENCE.VMA without a lookup", b.n.flush_in[0]);
  for (int i = 1; i <= 4; i++) Happened("... in the next cycle of a lookup", b.n.flush_in[i]);
  Happened("... during a walk", b.n.flush_in[5]);
  Happened("other stops", b.n.stops);
  Happened("pages changed, with SFENCE.VMA at once", b.n.change_now);
  Happened("pages changed, without", b.n.change_late);
  Happened("resets", b.n.resets);
  b.dut->final();
  if (const char* path = std::getenv("COV_FILE")) context.coveragep()->write(path);
  delete b.dut;
  std::printf("TLB2 TB %s (%ld checks, %ld wrong)\n", fails ? "FAIL" : "PASS", checks, fails);
  return fails != 0;
}
