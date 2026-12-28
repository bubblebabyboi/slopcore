// Random test of the whole MMU: the 32 entries, the second level and the
// walker (#177).
//
// Page tables of three address spaces lie in the testbench's memory, with
// pages of all sizes and a half that is global. Fetch and data ask at random.
// Meanwhile the program changes leaf PTEs, runs SFENCE.VMA for all or for one
// address, traps, and changes satp, SUM, MXR and the privilege, all in any
// cycle; the port of the walker answers late or refuses. For every leaf PTE
// the testbench keeps each value it has had since the last SFENCE.VMA that
// names its page. In every cycle
//   - a translation is what one of these values gives and allows, with A set,
//     and D for a store. With it a load or store hears if only SUM or MXR
//     allows it;
//   - a page fault is what one of these values gives;
//   - an access fault comes only after the port refused;
//   - a translation stays while the access that uses it is on its way.
// Some loads and stores may only look (d_look_i), as if they were on a wrong path. They
// get an answer from the TLB, or soon "none". For them the walker reads and writes no
// PTE. Meanwhile they may go away, or be allowed to walk after all. Or one of the other
// kind asks for the same page and may walk: a load after the look of a store sets no D bit.
// A quarter of the page tables is not cached. The port reads them for no walk that says it
// may be for a wrong guess (walk_guess_o): it has to come again. A walk is certain only if a
// load or store needs it, or the fetch that asks now, and that one is certain itself. From
// then on a fetch stays until its answer.
// So nothing old can stay after SFENCE.VMA, in no order of events, and no D
// bit can be used that is not in memory.
//
// In some regions the pages also change their size: 4 KiB, 64 KiB, 2 MiB or 1 GiB, with no
// SFENCE.VMA at that time. Until one comes, each access may use a page that is there or
// one that was, but all of its answer has to come from the same one.
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <unordered_map>
#include <utility>
#include <vector>

#include "Vslop_mmu.h"
#include "verilated.h"
#include "verilated_cov.h"

namespace {

constexpr uint64_t kV = 1, kR = 2, kW = 4, kX = 8, kU = 16, kG = 32, kA = 64, kD = 128;
constexpr uint64_t kNapot = UINT64_C(1) << 63;
constexpr int kSpaces = 3;
constexpr int kAsids[kSpaces] = {1, 2, 0x8001};
constexpr uint64_t kGlobalHalf = UINT64_C(0xffffffc000000000);

std::mt19937_64 rng(0x1770);
int Rnd(int n) { return int(rng() % uint64_t(n)); }
bool Percent(int p) { return Rnd(100) < p; }

// One page: its PTE (16 equal ones for 64 KiB), and what it was. Pages with the same
// region are at the same addresses, and only those of one size are mapped at a time.
struct Page {
  uint64_t va = 0;               // the first address that is used
  int shift = 12;
  int span = 12;                 // 2^span bytes are used
  int level = 0;
  bool global = false;
  int region = 0;
  bool mapped = true;
  std::vector<uint64_t> ptes;    // addresses
  std::vector<std::pair<uint64_t, uint64_t>> path;  // the pointers to its table, and where they are
  std::vector<uint64_t> values;  // since the last SFENCE.VMA. None: it was not mapped
};

struct Access {
  uint64_t va = 0;
  int priv = 1;
  bool write = false, fetch = false, look = false;
  const Page* page = nullptr;
};

struct Counts {
  long ok[2], needs[2], fault[2], refused[2], sizes[4], global, stores, reads, updates, quiet, changes, all, one,
      satp, traps, old, calm, looks, none, allowed, other_kind, resized, old_size, later, far;
};

struct Bench {
  Vslop_mmu* d;
  std::unordered_map<uint64_t, uint64_t> mem;
  std::vector<Page> pages[kSpaces];  // the global ones are in the first list
  std::vector<long> fetched;         // for each region the last cycle in which fetch asked for it
  uint64_t root[kSpaces];
  uint64_t next_table = 0x100000;
  int space = 0;
  bool sum = false, mxr = false;
  Access fetch, data;
  int data_state = 0;     // 0 none, 1 comes next, 2 waits, 3 its access is on its way
  bool walk_out = false;  // a read or write of the walker is on its way
  bool walk_later = false;  // it has to come again
  bool first = false;     // the fetch is certain
  int waited = 0;         // cycles
  bool walked = false;    // the port was used while it waited
  int early = 0;          // cycles in which it may not begin a walk yet
  int calm = 0;           // cycles in which nobody had a reason to begin one
  bool was_walking = false;
  int fetch_waited = 0;
  long refused_at = -1000;
  // Percent, new every 4,096 cycles
  int grant = 80, change = 2, fence = 2, trap = 2, refuse = 0, context = 1, move = 5, places = 20;
  long now = 0, checks = 0, fails = 0;
  Counts n = {};
};

void Check(Bench* b, bool ok, const char* what) {
  b->checks++;
  if (!ok && b->fails++ < 15) std::printf("FAIL cycle %ld: %s\n", b->now, what);
}

// ---- Page tables ----

uint64_t NewTable(Bench* b) { return b->next_table += 0x1000; }
uint64_t Pointer(uint64_t table) { return table >> 2 | kV; }

uint64_t NewLeaf(const Page& p) {
  const int zero = p.shift - 12;
  uint64_t ppn = (rng() & ((UINT64_C(1) << 44) - 1)) >> zero << zero;
  if (p.shift == 16) ppn |= 8;
  uint64_t flags = kV | (rng() & (kW | kX | kU | kA | kD)) | (Percent(80) ? kR | kA : 0);
  if (!(flags & kR)) flags = (flags & ~kW) | kX;
  if (p.global) flags |= kG;
  if (Percent(5)) flags &= ~kV;
  if (Percent(3)) flags = (flags & ~kR) | kW;             // reserved
  if (Percent(3) && p.shift != 12) ppn ^= 1;              // misaligned
  return ppn << 10 | (rng() & 0x300) | flags | (p.shift == 16 ? kNapot : 0);
}

void SetPage(Bench* b, Page* p, uint64_t value) {
  for (uint64_t at : p->ptes) b->mem[at] = value;
  p->values.push_back(value);
}

Page& AddPage(Bench* b, int space, uint64_t table, uint64_t va, int shift, bool global) {
  Page p;
  p.va = va;
  p.shift = p.span = shift;
  p.level = shift == 30 ? 2 : shift == 21 ? 1 : 0;
  p.global = global;
  p.region = int(b->fetched.size());
  b->fetched.push_back(-1000);
  const int first = int(va >> (12 + 9 * p.level)) & (shift == 16 ? 0x1f0 : 511);
  for (int i = 0; i < (shift == 16 ? 16 : 1); i++) p.ptes.push_back(table + 8 * uint64_t(first + i));
  SetPage(b, &p, NewLeaf(p));
  b->pages[space].push_back(p);
  return b->pages[space].back();
}

// From now on its region has pages of this size.
void Map(Bench* b, Page* page) {
  SetPage(b, page, NewLeaf(*page));
  for (const auto& [at, pointer] : page->path) b->mem[at] = pointer;
  for (auto& list : b->pages)
    for (Page& p : list) {
      if (p.region != page->region) continue;
      p.mapped = p.shift == page->shift;
      if (p.mapped)
        for (uint64_t pte : p.ptes) p.values.push_back(b->mem[pte]);
    }
}

// 16 KiB in four pages, or in one that is larger. The tables for 4 KiB and 64 KiB are two
// different ones, so a new size is one new PTE above them, or two.
void AddRegion(Bench* b, int space, uint64_t va, bool global) {
  const uint64_t l1 = NewTable(b), slot = l1 + 8 * (va >> 21 & 511), l0[2] = {NewTable(b), NewTable(b)};
  const int region = int(b->fetched.size());
  std::vector<uint64_t> tops;
  for (int s = 0; s < kSpaces; s++)
    if (global || s == space) tops.push_back(b->root[s] + 8 * (va >> 30 & 511));
  for (int i = 0; i < 7; i++) {
    const int shift = i < 4 ? 12 : i == 4 ? 16 : i == 5 ? 21 : 30;
    const uint64_t table = shift < 21 ? l0[shift == 16] : shift == 21 ? l1 : b->root[space];
    Page& p = AddPage(b, space, table, va + (i < 4 ? uint64_t(i) << 12 : 0), shift, global);
    p.region = region;
    p.span = std::min(shift, 14);
    if (shift == 30) p.ptes = tops;
    if (shift < 21) p.path.push_back({slot, Pointer(table)});
    if (shift < 30)
      for (uint64_t top : tops) p.path.push_back({top, Pointer(l1)});
    p.values.clear();
  }
  Map(b, &b->pages[space].back() - 6);
}

// A gigabyte with pages of every size. Many have the same low bits in their
// page numbers, so they want the same set.
void AddGigabyte(Bench* b, int space, uint64_t va, bool global) {
  const uint64_t top = b->root[space] + 8 * (va >> 30 & 511), l1 = NewTable(b);
  b->mem[top] = Pointer(l1);
  for (uint64_t i : {0, 1, 256}) {
    const uint64_t l0 = NewTable(b), base = va + (i << 21);
    b->mem[l1 + 8 * i] = Pointer(l0);
    for (uint64_t k : {0, 1, 2, 16, 17, 32, 48, 256, 511}) AddPage(b, space, l0, base + (k << 12), 12, global);
    for (uint64_t k : {64, 80, 128, 320}) AddPage(b, space, l0, base + (k << 12), 16, global);
  }
  for (uint64_t i : {2, 3, 18, 34, 258}) AddPage(b, space, l1, va + (i << 21), 21, global);
}

void BuildTables(Bench* b) {
  for (int s = 0; s < kSpaces; s++) {
    b->root[s] = NewTable(b);
    AddGigabyte(b, s, 0, false);
    AddPage(b, s, b->root[s], UINT64_C(1) << 30, 30, false);
    AddPage(b, s, b->root[s], UINT64_C(2) << 30, 30, false);
    AddRegion(b, s, UINT64_C(0xc0b34000), false);
  }
  AddGigabyte(b, 0, kGlobalHalf, true);
  const uint64_t slot = 8 * (kGlobalHalf >> 30 & 511);
  for (int s = 1; s < kSpaces; s++) b->mem[b->root[s] + slot] = b->mem[b->root[0] + slot];
  AddRegion(b, 0, kGlobalHalf + UINT64_C(0x40b34000), true);
}

// ---- What a leaf PTE gives ----

enum Result { kOk, kPageFault, kNotYet };  // kNotYet: A or D is missing
Result Translate(const Bench& b, const Access& a, const Page& p, uint64_t pte, uint64_t* pa) {
  const uint64_t ppn = pte >> 10 & ((UINT64_C(1) << 44) - 1), in = (UINT64_C(1) << (p.shift - 12)) - 1;
  if (!(pte & kV) || (!(pte & kR) && (pte & kW))) return kPageFault;
  if ((ppn & in) != (p.shift == 16 ? 8 : 0)) return kPageFault;
  if (pte & kU ? a.priv == 1 && (a.fetch || !b.sum) : a.priv == 0) return kPageFault;
  if (a.fetch ? !(pte & kX) : a.write ? !(pte & kW) : !(pte & kR) && !(b.mxr && (pte & kX)))
    return kPageFault;
  if (!(pte & kA) || (a.write && !(pte & kD))) return kNotYet;
  const uint64_t offset = (UINT64_C(1) << p.shift) - 1;
  *pa = ((ppn & ~in) << 12) | (a.va & offset);
  return kOk;
}

// Can this access use this page? In a region there is one of each size.
bool Covers(const Page& p, const Access& a) {
  return p.region == a.page->region && !((p.va ^ a.va) >> p.shift);
}

// What the MMU says of the page of a load or store: it needs SUM (1), MXR (2), it is one of
// at least 2 MiB (4).
int Says(const Vslop_mmu* d) { return d->d_needs_sum_o | d->d_needs_mxr_o << 1 | d->d_big_o << 2; }
void CheckResult(Bench* b, const Access& a, bool ok, uint64_t pa, bool page_fault, int says = 0) {
  const int port = a.fetch;
  if (!ok && !page_fault) {
    Check(b, b->now - b->refused_at < 40, "an access fault, but the port did not refuse");
    b->n.refused[port]++;
    return;
  }
  const Page* found = nullptr;
  for (const auto& list : b->pages)
    for (const Page& p : list) {
      if (found || !Covers(p, a)) continue;
      for (size_t i = p.values.size(); i-- > 0 && !found;) {
        uint64_t want = 0;
        const uint64_t pte = p.values[i];
        const Result r = Translate(*b, a, p, pte, &want);
        const int right = a.fetch ? 0 : (a.priv == 1 && (pte & kU) ? 1 : 0) | (pte & kR ? 0 : 2) |
                                         (p.shift >= 21 ? 4 : 0);
        if (ok ? r == kOk && want == pa && says == right : r == kPageFault) found = &p;
        if (found && ok && i + 1 < p.values.size()) b->n.old++;
      }
    }
  Check(b, found, ok ? a.fetch ? "wrong or old translation of a fetch"
                              : a.write ? "wrong or old translation of a store"
                                        : "wrong or old translation of a load"
                     : "a page fault that no PTE gives");
  if (!ok) {
    b->n.fault[port]++;
    return;
  }
  b->n.ok[port]++;
  b->n.needs[0] += says & 1;
  b->n.needs[1] += says >> 1 & 1;
  if (!found) return;
  b->n.old_size += !found->mapped;
  b->n.sizes[found->shift == 12 ? 0 : found->shift == 16 ? 1 : found->shift == 21 ? 2 : 3]++;
  b->n.global += a.page->global;
  b->n.stores += a.write;
}

// ---- One cycle ----

Access NewAccess(Bench* b, bool fetch) {
  auto& list = b->pages[Percent(25) ? 0 : b->space];
  // The first places are used most. Only global pages from another space.
  const Page* page = nullptr;
  do {
    page = &list[size_t(Percent(70) ? Rnd(std::min(b->places, int(list.size()))) : Rnd(int(list.size())))];
  } while (&list != &b->pages[b->space] && !page->global && Percent(98));
  if (&list != &b->pages[b->space] && !page->global) page = &b->pages[b->space][0];
  Access a;
  a.page = page;
  a.va = page->va + (rng() & ((UINT64_C(1) << page->span) - 1));
  a.priv = Percent(70);
  a.fetch = fetch;
  a.write = !fetch && Percent(40);
  a.look = !fetch && Percent(40);
  return a;
}

void NewRates(Bench* b) {
  b->grant = 20 + 20 * Rnd(5);
  b->change = Rnd(3) * Rnd(4);
  b->fence = Rnd(3) * Rnd(4);
  b->trap = Rnd(2) * Rnd(6);
  b->refuse = Rnd(3) == 0 ? 5 : 0;
  b->context = Rnd(4);
  b->move = 1 + Rnd(3) * 10;
  b->places = 1 << Rnd(7);
  // Other pages come first.
  for (auto& list : b->pages) std::shuffle(list.begin(), list.end(), rng);
}

void Cycle(Bench* b) {
  Vslop_mmu* d = b->d;
  if (b->now % 4096 == 0) {
    // (Nothing may point into the lists while they are shuffled.)
    NewRates(b);
    b->fetch = NewAccess(b, true);
    b->first = false;
    b->data_state = 0;
    d->abort_i = 1;
  }
  if (b->data_state == 0 && Percent(70)) {
    b->data = NewAccess(b, false);
    b->data_state = 1;
  }
  // The data lookup of the registered form reads its address one cycle ahead.
  d->if_va_i = b->fetch.va;
  d->if_priv_i = uint8_t(b->fetch.priv);
  d->if_first_i = b->first;
  d->d_va_i = d->dl_va_i = b->data.va;
  d->d_write_i = d->dl_write_i = b->data.write;
  d->d_priv_i = uint8_t(b->data.priv);
  d->d_valid_i = d->dl_mem_i = b->data_state >= 2;
  d->d_walk_i = b->data_state >= 2 ? b->early == 0 : Rnd(2);
  d->dl_ld_i = 1;
  d->dl_vld_i = b->data_state != 0;
  d->d_look_i = b->data.look;
  d->d_must_i = d->d_valid_i && !b->data.look;
  d->d_done_i = 0;
  d->satp_i = UINT64_C(8) << 60 | uint64_t(kAsids[b->space]) << 44 | b->root[b->space] >> 12;
  d->sum_i = b->sum;
  d->mxr_i = b->mxr;

  // What else the program does.
  const Page* named = nullptr;
  bool new_context = false;
  if (Percent(b->fence)) {
    d->flush_i = 1;
    d->flush_one_i = Percent(70);
    const auto& list = b->pages[b->space];
    named = Percent(50) ? b->data.page : Percent(50) ? b->fetch.page : nullptr;
    if (!named) named = &list[size_t(Rnd(int(list.size())))];
    d->flush_va_i = named->va + (rng() & ((UINT64_C(1) << named->span) - 1));
  } else {
    d->flush_one_i = Rnd(2);
    d->flush_va_i = rng();
  }
  if (Percent(b->trap)) d->abort_i = 1, b->n.traps++;
  if (Percent(b->context) && b->data_state < 2) d->abort_i = 1, new_context = true;

  // The data port, as slop_core shares it: one access at a time, that of a load
  // or store first, but nothing comes between the read and the write of a PTE.
  // What the walker sees without a grant means nothing.
  d->walk_grant_i = 0;
  d->walk_pmp_allow_i = !Percent(b->refuse);
  d->eval();
  const bool goes = b->data_state == 2 && !b->data.look && d->d_ok_o && !b->walk_out && !d->walk_lock_o;
  const bool walk_goes = d->walk_req_o && !goes && b->data_state != 3;
  const bool far = (d->walk_addr_o >> 12 & 3) == 1;
  if (walk_goes && !b->walk_out) b->walk_later = far && d->walk_guess_o;
  const bool answer = d->walk_req_o ? (b->walk_out || walk_goes) && Percent(b->grant) : Rnd(2);
  d->walk_later_i = d->walk_req_o && answer && b->walk_later && d->walk_pmp_allow_i;
  d->walk_grant_i = answer && !d->walk_later_i;
  d->eval();
  const bool allowed = d->walk_grant_i && d->walk_pmp_allow_i;
  d->walk_rdata_i = allowed ? b->mem[d->walk_addr_o & ~UINT64_C(7)] : rng() | kV | kR | kX | kA | kD;
  d->eval();
  const bool update = d->walk_req_o && d->walk_we_o && allowed;
  const uint64_t at = d->walk_addr_o & ~UINT64_C(7), value = d->walk_wdata_o;
  if (d->walk_req_o && d->walk_grant_i && !allowed) b->refused_at = b->now;
  if (d->walk_req_o && d->walk_grant_i && !d->walk_we_o) b->n.reads++;

  // No walk without a reason. The second-level TLB looks for a few cycles first.
  b->calm = (d->if_ok_o || d->if_fault_o) && !(d->d_valid_i && d->d_walk_i) ? b->calm + 1 : 0;
  Check(b, b->calm < 8 || b->was_walking || !d->walk_req_o, "a walk for an access that may not begin one");
  b->n.calm += b->calm >= 8 && d->d_valid_i && !d->d_ok_o && !d->d_fault_o;
  b->was_walking = d->walk_req_o;

  // Who may have caused this walk? A fetch may have moved on meanwhile.
  b->fetched[size_t(b->fetch.page->region)] = b->now;
  if (d->walk_req_o && d->walk_grant_i && b->now % 4096)       // in that cycle all is new
    for (const auto& list : b->pages)
      for (const Page& p : list) {
        if (std::find(p.ptes.begin(), p.ptes.end(), at) == p.ptes.end()) continue;
        const bool by_data = b->data_state == 2 && !b->data.look && d->d_walk_i && Covers(p, b->data);
        Check(b, by_data || b->now - b->fetched[size_t(p.region)] < 300,
              "a walk for an access that may only look");
        Check(b, d->walk_guess_o || by_data || (b->first && Covers(p, b->fetch)),
              "a walk counts as certain, but nobody needs it for sure");
        if (update && (value & ~b->mem[at] & kD)) Check(b, by_data && b->data.write, "a D bit without a store");
      }

  // Answers
  if (b->data_state == 2 && b->early > 0) b->early--;
  const bool ok = goes || (b->data.look && d->d_ok_o);
  Check(b, !d->d_none_o || (b->data_state == 2 && b->data.look && !d->d_ok_o && !d->d_fault_o), "none, and an answer");
  if (b->data_state == 2) {
    b->waited++;
    b->walked |= d->walk_req_o;
    if (d->flush_i || d->abort_i) b->waited = 0;
    Check(b, b->waited < (b->data.look ? 12 : 1000), "a load or store never gets an answer");
    if (ok || d->d_fault_o) {
      CheckResult(b, b->data, d->d_ok_o, d->d_pa_o, d->d_fault_page_o, Says(d));
      if (d->d_ok_o && !b->walked && b->waited > 3) b->n.quiet++;
      b->n.looks += b->data.look && d->d_ok_o;
      b->data_state = goes && !d->flush_i && Percent(30) ? 3 : 0;
      if (d->d_fault_o && !b->data.look && Percent(70)) d->abort_i = 1;
    } else if (b->data.look && (d->d_none_o || Percent(15))) {
      // It is certain now, or goes away.
      b->n.none += d->d_none_o;
      b->waited = 0;
      const int what = Rnd(5);
      b->data_state = what == 0 ? 0 : what == 1 ? 1 : 2;
      b->data.look = false;
      b->data.write ^= what == 1;                // another one comes
      b->n.other_kind += what == 1;
      b->n.allowed += what > 1;
    }
  } else if (b->data_state == 3) {
    // Its translation has to stay, or slop_core would forget the access.
    Check(b, d->d_ok_o, "a translation goes away while its access is on its way");
    if (d->d_ok_o)
      CheckResult(b, b->data, true, d->d_pa_o, false, Says(d));
    if (d->flush_i || d->abort_i || Percent(20)) b->data_state = 0;
  } else if (b->data_state == 1) {
    b->data_state = 2;
    b->early = b->data.look || Percent(80) ? 0 : 1 + Rnd(40);
    b->waited = 0;
    b->walked = false;
  }
  d->d_done_i = b->data_state == 0;
  b->n.later += d->walk_later_i;
  b->n.far += allowed && far && d->walk_req_o;
  Check(b, !(d->walk_later_i && d->walk_we_o) || d->abort_i, "what a walk has read, it may write");
  bool new_fetch = !b->first && Percent(b->move);
  if (d->if_ok_o || d->if_fault_o) {
    CheckResult(b, b->fetch, d->if_ok_o, d->if_pa_o, d->if_fault_page_o);
    if (d->if_fault_o && Percent(50)) d->abort_i = 1;
    new_fetch |= Percent(50);
    b->fetch_waited = 0;
  } else if (d->flush_i || d->abort_i || b->data_state >= 2 || (d->walk_later_i && !b->first)) {
    b->fetch_waited = 0;
  }
  Check(b, b->fetch_waited++ < 1000, "a fetch never gets an answer");
  if (d->abort_i) b->data_state = 0;
  b->walk_out = (b->walk_out || walk_goes) && !d->walk_grant_i && !d->walk_later_i && !d->flush_i && !d->abort_i &&
                !d->walk_abandon_o;
  d->eval();

  // The clock edge, then what it does to the memory.
  d->clk_i = 1;
  d->eval();
  d->clk_i = 0;
  if (update) {
    b->n.updates++;
    b->mem[at] = value;
    for (auto& list : b->pages)
      for (Page& p : list)
        if (std::find(p.ptes.begin(), p.ptes.end(), at) != p.ptes.end()) p.values.push_back(value);
  }
  if (d->flush_i) {
    (d->flush_one_i ? b->n.one : b->n.all)++;
    for (auto& list : b->pages)
      for (Page& p : list) {
        if (d->flush_one_i && (p.va ^ d->flush_va_i) >> p.shift) continue;
        p.values.clear();
        if (p.mapped)
          for (uint64_t pte : p.ptes) p.values.push_back(b->mem[pte]);
      }
  }
  d->flush_i = d->abort_i = 0;
  b->first |= Percent(3);
  if (new_context) {
    b->n.satp++;
    b->space = Rnd(kSpaces);
    b->sum = Rnd(2);
    b->mxr = Rnd(2);
    b->data_state = 0;
    new_fetch = true;
  }
  if (new_fetch) b->fetch = NewAccess(b, true), b->first = false;
  // A store of the program to a leaf PTE. The walker keeps the port between
  // its read and its write of a PTE.
  d->eval();
  if (Percent(b->change) && !d->walk_lock_o) {
    b->n.changes++;
    auto& list = b->pages[b->space];
    Page* p = &list[size_t(Rnd(std::min(b->places, int(list.size()))))];
    const uint64_t old = b->mem[p->ptes[0]];
    if (!p->mapped) Map(b, p), b->n.resized++;
    else SetPage(b, p, Percent(30) ? old & ~(Percent(50) ? kD : kA | kD) : NewLeaf(*p));
  }
  b->now++;
}

void Happened(Bench* b, const char* what, long times) {
  std::printf("  %9ld %s\n", times, what);
  Check(b, times > 0, what);
}

}  // namespace

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  long cycles = 1000000;
  if (argc > 1 && argv[1][0] != '+') cycles = std::atol(argv[1]);
  Bench b;
  Vslop_mmu dut{&context};
  b.d = &dut;
  BuildTables(&b);
  b.fetch = NewAccess(&b, true);
  b.data = NewAccess(&b, false);
  dut.clk_i = 0;
  dut.flush_i = dut.abort_i = dut.d_valid_i = dut.d_must_i = dut.d_walk_i = dut.walk_grant_i = 0;
  dut.if_va_i = dut.d_va_i = dut.dl_va_i = dut.satp_i = dut.if_first_i = dut.walk_later_i = 0;
  dut.if_priv_i = dut.d_priv_i = 3;
  dut.rst_ni = 0;
  for (int i = 0; i < 4; i++) {
    dut.clk_i = !dut.clk_i;
    dut.eval();
  }
  dut.rst_ni = 1;
  while (b.now < cycles && b.fails < 15) Cycle(&b);
  std::printf("%d sets, %ld cycles:\n", TLB2_SETS, b.now);
  Happened(&b, "translations of loads and stores", b.n.ok[0]);
  Happened(&b, "translations of fetches", b.n.ok[1]);
  const char* names[] = {"... in pages of 4 KiB", "... 64 KiB", "... 2 MiB", "... 1 GiB"};
  for (int i = 0; i < 4; i++) Happened(&b, names[i], b.n.sizes[i]);
  Happened(&b, "... in global pages", b.n.global);
  Happened(&b, "... of stores", b.n.stores);
  Happened(&b, "... only because of SUM", b.n.needs[0]);
  Happened(&b, "... only because of MXR", b.n.needs[1]);
  Happened(&b, "... from a PTE that has changed since", b.n.old);
  Happened(&b, "... from a page of a size that is not there any more", b.n.old_size);
  if (TLB2_SETS) Happened(&b, "... after a wait, but without the page tables", b.n.quiet);
  Happened(&b, "page faults of loads and stores", b.n.fault[0]);
  Happened(&b, "page faults of fetches", b.n.fault[1]);
  Happened(&b, "access faults of loads and stores", b.n.refused[0]);
  Happened(&b, "access faults of fetches", b.n.refused[1]);
  Happened(&b, "translations for loads and stores that may only look", b.n.looks);
  Happened(&b, "... that are not there without a walk", b.n.none);
  Happened(&b, "... that may walk after all", b.n.allowed);
  Happened(&b, "... that make room for the other kind of access to the same page", b.n.other_kind);
  Happened(&b, "PTEs read", b.n.reads);
  Happened(&b, "... that are not cached", b.n.far);
  Happened(&b, "walks for a guess that have to come again", b.n.later);
  Happened(&b, "A and D bits set", b.n.updates);
  Happened(&b, "PTEs changed", b.n.changes);
  Happened(&b, "... that give pages another size", b.n.resized);
  Happened(&b, "SFENCE.VMA for all", b.n.all);
  Happened(&b, "SFENCE.VMA for one address", b.n.one);
  Happened(&b, "changes of satp, SUM and MXR", b.n.satp);
  Happened(&b, "traps", b.n.traps);
  Happened(&b, "cycles without a walk that may not begin yet", b.n.calm);
  dut.final();
  if (const char* path = std::getenv("COV_FILE")) context.coveragep()->write(path);
  std::printf("MMU RANDOM TB %s (%ld checks, %ld wrong)\n", b.fails ? "FAIL" : "PASS", b.checks, b.fails);
  return b.fails != 0;
}
