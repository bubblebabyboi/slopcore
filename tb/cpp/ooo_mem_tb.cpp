// Testbench of the memory queue, the small TLB and the load pipe
// (rtl/ooo/slop_ooo_mem.sv). It plays everything around them: a random program,
// rename, the ALU queues, registers, data cache, store queue, MMU, slow units,
// head and reorder buffer. All of them take random times, and what they promise
// only as a hint is sometimes forgotten, sometimes said for nothing.
// ooo_pair_tb.cpp uses the real store queue instead.
//
// The reference knows the program. Every load must get each byte from the
// youngest older store that writes it, else from memory. The answer to every
// try, every report, every announced result and every question to the MMU must
// come in exactly one cycle, and nothing may start before its operands are
// there, or later than it could. The head also books slots for results of which it
// is not sure, and some of them do not come.
//
// Operands may also be bets, on the results of ALUs or on earlier loads. Who
// starts on one that is lost must not be seen in the load pipe or the store
// queue, and has to start again.
#include <array>
#include <deque>
#include <map>
#include <vector>

#ifdef STORE_QUEUE
#include "Vslop_ooo_pair.h"
using Dut = Vslop_ooo_pair;
constexpr const char* kName = "memory queue, load pipe and store queue";
#else
#include "Vslop_ooo_mem.h"
using Dut = Vslop_ooo_mem;
constexpr const char* kName = "memory queue and load pipe";
#endif
#include "ooo_tb.h"

// ---- The structs of slop_ooo_pkg: the widths of their fields, in order ----
template <int... W>
struct Packed {
  static constexpr int kWidths[] = {W...};
  static constexpr int kBits = (W + ...);
  static constexpr int Lsb(int field) {
    int lsb = kBits;
    for (int f = 0; f <= field; f++) lsb -= kWidths[f];
    return lsb;
  }
};
template <class Struct, class Port>
static uint64_t Read(const Port& port, int field, int element = 0) {
  return Get(port, element * Struct::kBits + Struct::Lsb(field), Struct::kWidths[field]);
}
template <class Struct, class Port>
static void Set(Port& port, int field, uint64_t v, int element = 0) {
  Put(port, element * Struct::kBits + Struct::Lsb(field), Struct::kWidths[field], v);
}
template <class Port>
static void Randomize(Port& port, int bits) {
  for (int at = 0; at < bits; at += 32) Put(port, at, std::min(32, bits - at), rng());
}

namespace uop {
enum { valid, unit, op, bars, safe, uses1, uses2, uses3, fp1, fp2, writes, fpd, rs1, rs2, rs3, rd,
       use_konst, konst, offset, target, taken, branch, pc, half, insn, lane, rob, store,
       used2, pair2, src2, used1, pair1, src1, used0, pair0, src0, dst };
using T = Packed<1, 3, 7, 1, 1, 1, 1, 1, 1, 1, 1, 1, 5, 5, 5, 5, 1, 64, 12, 64, 1, 4, 64, 1, 32, 2, 6, 4,
                 1, 1, 9, 1, 1, 9, 1, 1, 9, 9>;
}
namespace waits { enum { place, load }; using T = Packed<12, 1>; }
namespace places { enum { started, gone }; using T = Packed<12, 12>; }
namespace pauses { enum { alu, mem }; using T = Packed<1, 1>; }
namespace hold { enum { valid, stores, rob }; using T = Packed<1, 1, 6>; }
namespace lock { enum { valid, rob, offset }; using T = Packed<1, 6, 9>; }
namespace progress { enum { any_open, open, any_other, other, oldest }; using T = Packed<1, 6, 1, 6, 6>; }
namespace flush { enum { valid, steer, pc, to_head }; using T = Packed<1, 1, 64, 1>; }
namespace book { enum { valid, rob, dst }; using T = Packed<1, 6, 9>; }
namespace go { enum { valid, rob, at, is_store, store, base, bet, offset, funct3, dst, known, page };
               using T = Packed<1, 6, 3, 1, 4, 9, 1, 12, 3, 9, 1, 44>; }
namespace data_go { enum { valid, store, src, bet }; using T = Packed<1, 4, 9, 1>; }
namespace ask { enum { valid, offset, funct3, ones }; using T = Packed<1, 12, 3, 1>; }
namespace search { enum { valid, is_store, store, rob, offset, bytes }; using T = Packed<1, 1, 4, 6, 12, 8>; }
namespace found { enum { overlap, covers, page, data }; using T = Packed<1, 1, 44, 64>; }
namespace cache_page { enum { ok, fetch, page, other, data }; using T = Packed<1, 1, 44, 1, 64>; }
namespace tell { enum { hit, data, again, comes, again_own, idle }; using T = Packed<1, 64, 1, 1, 1, 1>; }
namespace leave { enum { valid, at, answer, known, page }; using T = Packed<1, 3, 2, 1, 44>; }
namespace wake { enum { bet, bet_won, bet_fp, bet_tag, m2_fp, m2_tag, sure, sure_fp, sure_tag };
                 using T = Packed<1, 1, 1, 6, 1, 6, 1, 1, 6>; }
namespace writes_ { enum { valid, fp, tag, data }; using T = Packed<1, 1, 6, 64>; }
namespace report { enum { valid, at, done, shut, fail }; using T = Packed<1, 5, 1, 1, 1>; }
namespace page_ask { enum { valid, walk, is_store, ahead, walk_ahead, vpage }; using T = Packed<1, 1, 1, 1, 1, 52>; }
namespace page_ahead { enum { waits, is_store, vpage }; using T = Packed<1, 1, 52>; }
namespace page_end { enum { done, none, wrote }; using T = Packed<1, 1, 1>; }
namespace page { enum { valid, vpage, page, load_ok, store_ok, store_no, any_sum, any_mxr, big };
                 using T = Packed<1, 52, 44, 1, 1, 1, 1, 1, 1>; }
namespace commit { enum { valid, writes, fpd, rd, is_store, is_branch, is_load, is_call }; using T = Packed<1, 1, 1, 5, 1, 1, 1, 1>; }
namespace put { enum { valid, addr, bytes, data }; using T = Packed<1, 53, 8, 64>; }
namespace left { enum { load, load_rob, store }; using T = Packed<1, 6, 4>; }

enum Unit { kAlu, kBranch, kSlow, kLoad, kStore, kHead, kStop };   // unit_e
enum Answer { kData, kLater, kRedo };                              // answer_e
enum Bar { kNone, kHolds, kLocks, kOver };   // an instruction of the head keeps loads from starting, or from 8 bytes

constexpr int kLanes = 2, kAluq = 6, kMemq = 8, kStores = 8, kWindow = 32, kPages = 128, kBig = 32;
constexpr long kNever = -1000;       // so long ago that it does not matter
constexpr long kNotYet = 1L << 60;

struct Inst {
  long id = 0;                       // in program order, never used twice
  uint64_t rob = 0, store = 0;       // numbers of its places, without the wrap
  int x_before = 0, f_before = 0;    // the next registers when it came
  Unit unit = kAlu;
  int src[2] = {-1, -1};             // registers of the address and of the data; -1: x0
  int dst = -1;                      // register that it writes
  long entered = 0;                  // cycle of its Q
  long act = 0;                      // from then on an ALU starts, a branch ends, a unit has its result
  int place = 0;                     // in the ALU queues
  long alu_at = kNotYet;             // S in an ALU,
  bool bets = false, wins = false;   // on a bet
  // In the reorder buffer
  bool open = false, done = false, failed = false;
  long closed_at = kNotYet;          // since then it says that this one cannot fail any more
  // Loads and stores
  uint64_t base = 0, address = 0, paddr = 0, data = 0;
  int offset = 0, funct3 = 0;
  bool redo = false;                 // only the head can do it: misaligned, not allowed, ...
  long first = kNotYet;              // S of the first try, if that did not lose a bet; S of a booked result
  long tried = kNotYet;              // the memory queue knows of it in the next cycle
  long data_sent = kNotYet;          // S of the data of a store
  long lost = kNever, data_lost = kNever;  // S of the last tries that lost their bet
  bool away = false, left = false, page_found = false;
  long left_at = kNotYet;
  bool rests = false, tried_certain = false;
  long rests_since = 0, helped = kNotYet;
  int helps = 0, happened = 0;       // events: 1 page, 2 cache, 4 store queue, 8 the hint for its line
  long held = kNever;                // the last cycle in which hold_i kept it
  // At the head: what it keeps loads from; whether it will tell its address, then
  // since when lock_i has it, and which entry.
  Bar bar = kNone;
  bool bars_stores = false;          // kHolds: stores, too
  bool holding = false;              // a store that came in behind such a one
  bool atomic = false;
  long lock_from = 0;
  int lock = 0;
  uint64_t locked = 0;
};
// x: 0 to 63, f: 64 to 127.
struct Reg {
  int bank = 0;
  long owner = -1;                   // the instruction that writes it
  long there = kNever;               // who starts then or later finds it
  long bet_from = kNever, bet_to = kNever;  // who starts then has bet,
  bool wins = false;                 // and wins; for the load pipe see m2_ok_o
};
struct PageEntry {
  uint64_t page;
  bool load_ok, store_ok;
  unsigned any;                      // 2: the same with the other value of SUM, 1: of MXR
  bool big;                          // so are all pages of its 2 MiB
};
struct SmallEntry { bool valid; unsigned mode; uint64_t vpage; PageEntry e; bool for_store; };   // also of the table
                                                                                                 // for 2 MiB
struct Question {                    // for a page
  bool valid = false, waits = false, certain = false;
  bool behind = false;               // some older load has no data yet
  bool first = false;                // a store: all older ones were written in the last cycle
  long id = 0;                       // who asked
  bool is_store = false;
  uint64_t vpage = 0;
};
struct Queued {                      // a store in the store queue
  uint64_t number;
  uint32_t bytes = 0;
  uint64_t offset = 0, page = 0, data = 0;
  bool has_offset = false, has_page = false, has_data = false, final = false;
  long since = 0;                    // the cycle in which the last of them came
  bool gone = false;                 // written in the last cycle, and still found
};
struct Slot {                        // of the load pipe
  bool valid = false, booked = false;
  int which = 0;
  long id = 0;
  bool bets = false, comes = false;  // booked for a result that may not come, and whether it does
};
struct Look {                        // what a load or store finds in M1
  bool known = false, redo = false, was_known = false, certain = false;
  bool overlap = false, covers = false;
  uint32_t bytes = 0;                // those that the store writes
  uint64_t page = 0, data = 0;
};
struct Report { bool valid = false, done = false, shut = false, fail = false; };

struct Mix {
  const char* name;
  int memory, slow, head, branch, stop;   // percent of the instructions, the rest runs in the ALUs
  int wrong;                         // percent of the branches that were guessed wrong
  int waits;                         // percent of the operands that were made shortly before
  int pause;                         // percent of the cycles
  int hit;                           // percent of the lines that are in the cache at first
  int slowness;                      // most cycles for a line, a page, a result, ...
  int forget, invent;                // percent of the hints of the cache
  int odd;                           // percent of the accesses that the head has to do for their address
  int pages, words;                  // how many different ones
  int beside = 0;                    // percent of the loads beside which the cache writes a store all the same
};
struct Counts {
  long retired, loads, forwarded, pages_later, lines_later, stores_later, by_head, again, timer, questions,
      walks, ptes_written, nothing, held_up, taken_over, in_vain, kept_out, blind, evicted, other_mode, any_mode, flushes, clears, kept, thrown, booked, both, paused, two, full,
      result_won, result_lost, big, big_both, big_evicted, big_kept, written, after_write, at_once, bets_won, bets_lost, alu_lost, data_won, data_lost, load_lost, quiet,
      held, held_stores, locked, beside_lock, own, not_own;
};
static Counts seen;

static uint64_t Spread(uint64_t x) {
  x = (x ^ x >> 31) * 0x9E3779B97F4A7C15ULL;
  return x ^ x >> 29;
}
static int Size(const Inst& i) { return 1 << (i.funct3 & 3); }
static uint32_t Bytes(const Inst& i) { return ((1u << Size(i)) - 1) << (i.address & 7) & 255; }
static bool Memory(const Inst& i) { return i.unit == kLoad || i.unit == kStore; }
static uint64_t Extend(uint64_t v, int funct3, bool fp) {
  const int bits = 8 << (funct3 & 3);
  if (bits == 64) return v;
  v &= (1ULL << bits) - 1;
  if (fp) return v | ~0ULL << 32;
  return !(funct3 & 4) && (v >> (bits - 1) & 1) ? v | ~0ULL << bits : v;
}

struct World {
  Dut* dut;
  const Mix mix;
  long now = 0, last_retired = 0;
  // Program, reorder buffer, registers, ALU queues
  std::deque<Inst> window;
  std::array<Reg, 128> regs{};
  long next_id = 0;
  uint64_t next_rob = 0, next_store = 0;
  int next_x = 0, next_f = 0;
  uint32_t alu_places = 0;           // taken
  int in_queue = 0;                  // places taken in the memory queue
  long flush_at = kNotYet;
  bool flush_steer = false, flush_to_head = false, flush_forget = false, flushed = false;
  // Pages, cache, memory, store queue
  std::vector<uint64_t> vpages, words;
  const uint64_t physical = rng() >> 20;
  // Two modes that differ in one bit (8, 4: the privilege, 2: SUM, 1: MXR), each with
  // its own pages, as machine and supervisor mode have them. If they differ in SUM or
  // MXR, that does not matter for half of the pages, and the MMU says so.
  unsigned mode = 0, other_mode = 0;
  std::map<std::pair<unsigned, uint64_t>, PageEntry> table;
  std::array<SmallEntry, kPages> small{};
  std::array<SmallEntry, kBig> big{};
  // The question for a page, as the block keeps it, and what goes with it
  Question ask;
  bool keeps = false, blocks = false, soon = false, page_event = false, came_1 = false, came_2 = false;
  bool ahead_m1 = false, ahead_ask = false;
  long keeps_for = 0;                // this one has to find its page in the small TLB, in
  uint64_t keeps_place = 0;          // this place
  bool asks = false, passes = false, mine = false, page_missed = false;    // what M2 does in this cycle
  // The MMU
  uint64_t asked = 0, told = 0;      // the question of the last cycle and what was told ahead, 0: none
  long answer_at = 0;
  bool has_it = false;               // the TLB has the page: an answer without a walk
  bool done = false, none = false, writes = false;    // page_end_t
  bool wrote = false;                // the walk wrote an A or D bit, and there was no flush since:
  long wrote_for = 0;                // the head has to do this one, and nothing behind it counts
  bool page_comes = false, page_store = false, page_sure = false;    // of one that may walk
  uint64_t page_vpage = 0;
  std::map<uint64_t, uint8_t> memory;
  std::map<uint64_t, bool> lines;    // those that were asked for: whether they are there
  uint64_t line_wanted = 0;
  long line_at = kNotYet;
  bool written = false;              // a store, in the last cycle
  bool hinted = false;               // by the cache, in the last cycle
  bool line_comes = false;           // it says so of the load in M2
  bool cache_idle = false;           // it forgets the hints for loads of a line that comes
  std::deque<Queued> stores;
  std::vector<bool> retired;         // in the last cycle, in order: whether it was a store
  // The pipe: what is in each stage, and what comes out behind it
  Slot g, x, m1, m2, after;
  Look look;                         // of the one in M2
  std::map<long, uint64_t> results;  // of slow units and head
  Report report_due;
  bool write_due = false;
  uint64_t write_data = 0;
  long data_in_g = -1, data_in_x = -1;    // stores whose data is there
  bool came = false, data_came = false;   // what the registers say about those in G
  bool blocked = false, paused = false;   // in the last cycle: no slot, no read ports
  int last_event = 0;
  bool data_bet = false, data_won = false;  // those in G have bet; those one cycle before have, and won
  bool left_due = false;
  uint64_t left_rob = 0;

  World(Dut* d, const Mix& m) : dut(d), mix(m) {
    for (int i = 0; i < m.words; i++) words.push_back(i == 0 ? 0xff8 : uint64_t(i) * 8);
    // Always two pages share a place in the small TLB and differ in one of the
    // other 20 bits, each bit in turn. The highest one, bit 38 of the address, is
    // extended. From bit 14 on such a bit is above the place in the table for 2 MiB, so
    // they share that, too. Others are in the same 2 MiB as the one before.
    uint64_t vpage = 0;
    for (int i = 0; i < m.pages; i++) {
      if (i % 2) vpage ^= 1ULL << (7 + (m.pages > 40 ? i / 2 : int(Rnd(20))) % 20);
      else if (i && Percent(30)) vpage ^= 1 + Rnd(511);
      else vpage = Rnd(1 << 20) << 7 | Rnd(m.pages > 16 ? 128 : 3);
      vpages.push_back(vpage | (vpage >> 26 ? 0xffffff8000000ULL : 0));
    }
    NewTable();
  }
  // Half of them stand for the same memory, the others for a page that differs in
  // one bit. Other modes, too.
  // Some blocks of 2 MiB are mapped as a whole, in both modes.
  void NewTable() {
    mode = unsigned(Rnd(16)), other_mode = mode ^ 1u << Rnd(4);
    std::map<uint64_t, bool> whole;
    for (uint64_t v : vpages) if (!whole.count(v >> 9)) whole[v >> 9] = Percent(50);
    for (unsigned m : {mode, other_mode}) {
      std::map<uint64_t, PageEntry> blocks;
      for (uint64_t v : vpages) {
        const PageEntry e = {physical ^ (Percent(50) ? 1ULL << Rnd(44) : 0), !mix.odd || Percent(92),
                             !mix.odd || Percent(88), unsigned(Rnd(4)), false};
        table[{m, v}] = e;
        if (!whole[v >> 9]) continue;
        PageEntry block = blocks.insert({v >> 9, e}).first->second;
        block.page = (block.page & ~511ULL) | (v & 511);
        block.load_ok = block.big = true;
        table[{m, v}] = block;
      }
    }
    Same();
  }
  // Where the bit in which the modes differ does not matter.
  void Same() {
    for (uint64_t v : vpages) {
      const PageEntry& e = table[{mode, v}];
      PageEntry& o = table[{other_mode, v}];
      if (e.any & (mode ^ other_mode)) o = e;
      else o.any &= ~(mode ^ other_mode);
    }
  }
  // A trap handler may allow what was refused, without telling anybody.
  void Allow() {
    std::map<std::pair<unsigned, uint64_t>, bool> blocks;
    for (auto& [at, e] : table) {
      if (!e.load_ok)
        e = {physical ^ (Percent(50) ? 1ULL << Rnd(44) : 0), bool(Percent(50)), bool(Percent(50)), e.any, false};
      else if (!e.store_ok && e.big) e.store_ok = blocks.insert({{at.first, at.second >> 9}, Percent(50)}).first->second;
      else if (!e.store_ok) e.store_ok = Percent(50);
    }
    Same();
  }
  Inst* Find(long id) {
    for (Inst& i : window) if (i.id == id) return &i;
    return nullptr;
  }
  Inst* In(const Slot& s) { return s.valid ? Find(s.id) : nullptr; }
  Queued* StoreAt(uint64_t number) {
    for (Queued& s : stores) if (s.number == number) return &s;
    return nullptr;
  }
  uint8_t Byte(uint64_t paddr) {
    const auto it = memory.find(paddr);
    return it != memory.end() ? it->second : uint8_t(Spread(paddr));
  }
  static uint64_t Bits(int reg, int bank) {      // as reg_t
    return reg < 0 ? 0 : uint64_t(reg >> 6) << 8 | uint64_t(bank) << 6 | uint64_t(reg & 63);
  }
  uint64_t Bits(int reg) { return reg < 0 ? 0 : Bits(reg, regs[size_t(reg)].bank); }

  // Nothing older can fail any more: really, and as far as progress_i says.
  bool Certain(const Inst& i) {
    for (const Inst& o : window) {
      if (o.id >= i.id) break;
      if (o.open) return false;
    }
    return true;
  }
  bool ToldCertain(const Inst& i) {
    for (const Inst& o : window) {
      if (o.id >= i.id) break;
      if (o.open || o.closed_at > now) return false;
    }
    return true;
  }
  // The register can be read by one that starts in cycle s.
  bool Usable(int reg, long s) {
    if (Sure(reg, s)) return true;
    const Reg& r = regs[size_t(reg)];
    return r.bet_from <= s && s <= r.bet_to;
  }
  bool Sure(int reg, long s) { return reg < 0 || regs[size_t(reg)].there <= s; }
  // It has started in the last cycle, and in this one it reads the register.
  bool Came(int reg) {
    if (Sure(reg, now - 1)) return true;
    const Reg& r = regs[size_t(reg)];
    return r.bank == kLanes ? bool(dut->m2_ok_o) : r.wins;
  }
  static void Close(Inst* i, long cycle) {
    i->open = false;
    i->closed_at = cycle + 1 + long(Rnd(4));
  }

  // ---- A new instruction ----
  // The registers are given out in turn, so the last 30 are not given out again
  // while somebody in the window reads them.
  int NewRegister(bool fp) {
    int& next = fp ? next_f : next_x;
    const int r = fp ? 64 + next : 1 + next;
    next = (next + 1) % (fp ? 64 : 63);
    return r;
  }
  int OldRegister(bool fp) {
    const int n = fp ? 64 : 63;
    auto back = [&](uint64_t k) { return (fp ? 64 : 1) + ((fp ? next_f : next_x) + n - 1 - int(k)) % n; };
    if (Percent(unsigned(mix.waits))) return back(Rnd(4));
    if (!fp && Percent(20)) return -1;
    for (int tries = 0; tries < 10; tries++) {
      const int r = back(Rnd(30));
      if (Usable(r, now + 1)) return r;
    }
    return back(Rnd(30));
  }
  Inst Make() {
    Inst i;
    i.id = next_id++;
    i.rob = next_rob++;
    i.store = next_store;
    i.x_before = next_x;
    i.f_before = next_f;
    i.entered = now;
    i.act = now + 1 + long(Rnd(uint64_t(mix.slowness)));
    int p = int(Rnd(100));
    if ((p -= mix.memory) < 0) i.unit = Percent(60) ? kLoad : kStore;
    else if ((p -= mix.slow) < 0) i.unit = kSlow;
    else if ((p -= mix.head) < 0) i.unit = kHead;
    else if ((p -= mix.branch) < 0) i.unit = kBranch;
    else if ((p -= mix.stop) < 0) i.unit = kStop;
    i.open = i.unit != kAlu && i.unit != kSlow;
    if (!i.open) i.closed_at = 0;
    if (i.unit == kHead && Percent(60)) {
      i.bar = kHolds;
      i.atomic = Percent(70);
      i.bars_stores = !i.atomic && Percent(60);
      i.locked = words[Rnd(words.size())];
    }
    if (Memory(i)) {
      i.funct3 = int(i.unit == kStore ? Rnd(4) : Rnd(7));
      i.src[0] = OldRegister(false);
      const uint64_t vpage = vpages[Rnd(vpages.size())];
      i.address = vpage << 12 | words[Rnd(words.size())] | (Rnd(8) & ~uint64_t(Size(i) - 1));
      const uint64_t good = i.address;
      if (Percent(unsigned(mix.odd))) {
        if (Percent(50)) i.address |= Rnd(uint64_t(Size(i)));
        else i.address ^= 1ULL << (38 + Rnd(26));
      }
      i.offset = int(Rnd(4096)) - 2048;
      i.base = i.address - uint64_t(int64_t(i.offset));
      const PageEntry& e = table[{mode, vpage}];
      i.redo = i.address != good || !(i.unit == kLoad ? e.load_ok : e.store_ok);
      i.paddr = e.page << 12 | (i.address & 4095);
      if (i.unit == kStore) {
        i.src[1] = OldRegister(Percent(30));
        i.data = rng();
        next_store++;
      }
    }
    // FLW and FLD write an f register, slow units and head either kind.
    const bool can_fp = i.unit == kSlow || i.unit == kHead || (i.unit == kLoad && (i.funct3 & 6) == 2);
    if (i.unit == kAlu || ((i.unit == kLoad || i.unit == kSlow || i.unit == kHead) && Percent(92)))
      i.dst = NewRegister(can_fp && Percent(40));
    if (i.unit == kAlu) {
      do i.place = int(Rnd(kLanes * kAluq)); while (alu_places >> i.place & 1);
      alu_places |= 1u << i.place;
    }
    if (i.dst >= 0) {
      Reg& r = regs[size_t(i.dst)];
      r = Reg{};
      r.owner = i.id;
      r.bank = i.unit == kAlu ? i.place / kAluq : kLanes;
      r.there = kNotYet;
    }
    return i;
  }
  bool Room(size_t more) {           // for one more behind `more` others of any kind
    const bool queue = in_queue + int(more) < kMemq;
    const size_t waiting = stores.size() - (!stores.empty() && stores.front().gone);
    seen.full += !queue;
    return queue && window.size() + more < size_t(kWindow) && waiting + more < size_t(kStores) &&
           __builtin_popcount(alu_places) < kLanes * kAluq;
  }

  // What a load has to get: each byte from the youngest older store that
  // writes it, else from memory.
  uint64_t Expected(const Inst& load) {
    uint64_t v = 0;
    for (int b = 0; b < Size(load); b++) {
      const uint64_t at = load.paddr + uint64_t(b);
      const int lane = int(at & 7);
      uint64_t byte = Byte(at);
      for (const Queued& s : stores)
        if (s.final && (s.page << 12 | s.offset) == (at & ~7ULL) && (s.bytes >> lane & 1)) byte = s.data >> (8 * lane);
      for (const Inst& i : window) {
        if (i.id >= load.id) break;
        if (i.unit == kStore && !i.redo && i.paddr >> 3 == at >> 3 && (Bytes(i) >> lane & 1)) byte = i.data >> (8 * lane);
      }
      v |= (byte & 255) << (8 * b);
    }
    return Extend(v, load.funct3, load.dst >= 64);
  }

  // ---- One cycle: inputs, outputs, state ----
  void Cycle() {
    cycle = uint64_t(++now);
    const bool flushing = now == flush_at;

    // Results that want a slot, and the head that borrows the read ports.
    Inst* booker[2] = {nullptr, nullptr};
    for (Inst& i : window) {
      const int k = i.unit == kHead;
      if ((i.unit == kSlow || (k && Certain(i) && (i.bar == kNone || i.bar == kOver))) && i.act <= now &&
          i.first == kNotYet && !booker[k]) booker[k] = &i;
    }
    Inst* const over = Bars();
    const bool booked = booker[0] || booker[1], pausing = Percent(unsigned(mix.pause));
    Randomize(dut->book_i, 2 * book::T::kBits);
    for (int k = 0; k < 2; k++) {
      Set<book::T>(dut->book_i, book::valid, booker[k] != nullptr, k);
      if (!booker[k]) continue;
      Set<book::T>(dut->book_i, book::rob, booker[k]->rob, k);
      Set<book::T>(dut->book_i, book::dst, Bits(booker[k]->dst), k);
    }
    const bool unsure = Percent(40);   // the result of the head may come too late
    dut->book_bet_i = booker[1] ? unsure : Rnd(2);
    dut->book_ok_i = m2.valid && m2.booked && m2.bets ? m2.comes : Rnd(2);
    Set<pauses::T>(dut->pause_i, pauses::alu, Rnd(2));
    Set<pauses::T>(dut->pause_i, pauses::mem, pausing);
    uint32_t started = 0, won = 0, gone = 0;
    for (Inst& i : window) {
      if (i.unit != kAlu || i.done) continue;
      if (i.alu_at == kNotYet && i.act <= now) {
        i.alu_at = now;
        i.bets = Percent(40);
        i.wins = !i.bets || Percent(50);
      }
      const long age = now - i.alu_at;
      const uint32_t place = 1u << i.place;
      if (age == 0 || (age == 1 && i.bets)) started |= place;
      if (age == 2 && i.wins) won |= place;
      if (age == (i.bets ? 2 : 0) && i.wins) gone |= place;
      if (age == 2 && !i.wins) {
        i.alu_at = kNotYet;
        i.act = now + 1 + long(Rnd(3));
      }
    }
    dut->won_i = SData(won);
    Set<places::T>(dut->places_i, places::started, started);
    Set<places::T>(dut->places_i, places::gone, gone);
    const bool no_bets = Percent(5);
    dut->no_bets_i = no_bets;

    Randomize(dut->progress_i, progress::T::kBits);
    Set<progress::T>(dut->progress_i, progress::any_open, 0);
    for (const Inst& i : window)
      if (i.open || i.closed_at > now) {
        Set<progress::T>(dut->progress_i, progress::any_open, 1);
        Set<progress::T>(dut->progress_i, progress::open, i.rob);
        break;
      }
    Randomize(dut->flush_i, flush::T::kBits);
    Set<flush::T>(dut->flush_i, flush::valid, flushing);
    dut->forget_i = flushing ? flush_forget : Rnd(2);     // means nothing without a flush
    dut->mode_i = CData(mode);
    if (flushing) {
      Set<flush::T>(dut->flush_i, flush::steer, flush_steer);
      Set<flush::T>(dut->flush_i, flush::to_head, flush_to_head);
    }

    if (flushed) page_comes = false;
    Randomize(dut->page_i, page::T::kBits);
    Set<page::T>(dut->page_i, page::valid, page_comes);
    if (page_comes) {
      const PageEntry& e = table[{mode, page_vpage}];
      Set<page::T>(dut->page_i, page::vpage, page_vpage);
      Set<page::T>(dut->page_i, page::page, e.page);
      Set<page::T>(dut->page_i, page::load_ok, e.load_ok);
      Set<page::T>(dut->page_i, page::store_ok, page_store && e.store_ok);
      Set<page::T>(dut->page_i, page::store_no, page_store && !e.store_ok);
      Set<page::T>(dut->page_i, page::any_sum, e.any >> 1);
      Set<page::T>(dut->page_i, page::any_mxr, e.any & 1);
      Set<page::T>(dut->page_i, page::big, e.load_ok ? e.big : Rnd(2));
    }

    // Q. What comes in the cycle of a flush is thrown away with the rest.
    std::vector<Inst> group;
    Randomize(dut->uop_i, kLanes * uop::T::kBits);
    while (int(group.size()) < kLanes && Percent(85) && Room(group.size())) group.push_back(Make());
    for (int l = 0; l < kLanes; l++) {
      if (l < int(group.size())) PutUop(l, group[size_t(l)]);
      else Set<uop::T>(dut->uop_i, uop::valid, 0, l);
    }
    for (size_t l = 0; l < group.size(); l++) {
      const bool beside = l > 0 && group[0].bar;
      if (group[l].unit == kStore)
        group[l].holding = (holder && holds_stores) || (beside && group[0].bars_stores);
      if (group[l].holding || (group[l].unit == kLoad && (holder || beside))) group[l].held = now;
    }
    seen.two += group.size() == 2 && Memory(group[0]) && Memory(group[1]);
    seen.thrown += flushing && !group.empty();

    // X: the operand. M2: what the store queue found, and booked results.
    const Inst* in_x = x.booked ? nullptr : In(x);
    const Inst* in_m2 = m2.booked ? nullptr : In(m2);
    const bool load_in_m2 = in_m2 && in_m2->unit == kLoad;
    Put(dut->base_i, 0, 64, in_x ? in_x->base : rng());
    Randomize(dut->book_data_i, 128);
    if (m2.valid && m2.booked) Put(dut->book_data_i, 64 * m2.which, 64, results[m2.id]);
    StoreQueueInputs(load_in_m2);
    retired.clear();

    // The data cache: a line has come, or a store was written.
    bool hint = Percent(unsigned(mix.invent));
    if (now == line_at) {
      lines[line_wanted] = true;
      line_at = kNotYet;
      written = true;
    }
    if (written && !Percent(unsigned(mix.forget))) hint = true;
    written = false;
    // Hints for the loads that were told that their line comes, and for no others.
    const bool own = Percent(line_at == kNotYet ? 1 : 10);
    const bool comes = Rnd(2);
    cache_idle = Percent(20);
    Randomize(dut->cache_tell_i, tell::T::kBits);
    Set<tell::T>(dut->cache_tell_i, tell::again, hint);
    Set<tell::T>(dut->cache_tell_i, tell::comes, comes);
    Set<tell::T>(dut->cache_tell_i, tell::again_own, own);
    Set<tell::T>(dut->cache_tell_i, tell::idle, cache_idle);
#ifndef STORE_QUEUE
    dut->store_left_i = CData(in_cache % (2 * kStores));
#endif
    dut->eval();
    AnswerQuestion();
    // The oldest store that has retired is written, in cycles without a load.
    const bool cache_free = Percent(Read<ask::T>(dut->ask_o, ask::valid) ? unsigned(mix.beside) : 60);
    const uint64_t page = Read<cache_page::T>(dut->cache_page_o, cache_page::page);
    const bool page_ok = Read<cache_page::T>(dut->cache_page_o, cache_page::ok);
    const bool fetch = Read<cache_page::T>(dut->cache_page_o, cache_page::fetch);
    const bool other = Read<cache_page::T>(dut->cache_page_o, cache_page::other);
    bool hit = Rnd(2);                 // means nothing without a page, or for another result
    uint64_t result = rng();
    if (m2.valid && (m2.booked || load_in_m2)) {
      const uint64_t at = m2.booked ? 0 : page << 12 | (in_m2->address & 4095);
      const int funct3 = m2.booked ? 3 : in_m2->funct3;
      uint64_t word = Read<cache_page::T>(dut->cache_page_o, cache_page::data);
      if (!other && page_ok) {
        const uint64_t line = at >> 6;
        if (!lines.count(line)) lines[line] = Percent(unsigned(mix.hit));
        hit = lines[line] && line_at == kNotYet;    // no hits during a miss, as in slop_dcache
        if (!hit && fetch && line_at == kNotYet) {
          line_wanted = line;
          line_at = now + 1 + long(Rnd(uint64_t(mix.slowness) * 2));
        }
        word = 0;
        for (int b = 0; b < 8; b++) word |= uint64_t(Byte((at & ~7ULL) + uint64_t(b))) << (8 * b);
      }
      if (other || (page_ok && hit)) result = Extend(word >> (8 * (at & 7)), funct3, in_m2 && in_m2->dst >= 64);
    }
    Set<tell::T>(dut->cache_tell_i, tell::hit, hit);
    Set<tell::T>(dut->cache_tell_i, tell::data, result);
    dut->eval();

    // G: what the registers say. If nobody is there, that means nothing.
    came = data_came = Rnd(2);
    if (Read<go::T>(dut->go_o, go::valid))
      if (const Inst* i = AtRob(Read<go::T>(dut->go_o, go::rob))) came = Came(i->src[0]);
    if (Read<data_go::T>(dut->data_go_o, data_go::valid))
      if (const Inst* i = NextData()) data_came = Came(i->src[1]);
    dut->came_i = came;
    dut->data_came_i = data_came;
    dut->eval();

    // What the new ones wait for, as the ALU queues say it: without what is there for good.
    const bool sure = Read<wake::T>(dut->wake_o, wake::sure), bet = Read<wake::T>(dut->wake_o, wake::bet);
    const int sure_reg = int(Read<wake::T>(dut->wake_o, wake::sure_fp) << 6 | Read<wake::T>(dut->wake_o, wake::sure_tag));
    const int bet_reg = int(Read<wake::T>(dut->wake_o, wake::bet_fp) << 6 | Read<wake::T>(dut->wake_o, wake::bet_tag));
    Randomize(dut->wait_i, 2 * kLanes * waits::T::kBits);
    for (size_t l = 0; l < group.size(); l++)
      for (int s = 0; s < 2; s++) {
        const int r = group[l].src[s];
        uint32_t place = 0;
        bool load = false;
        if (r >= 0) {
          const Reg& reg = regs[size_t(r)];
          const Inst* maker = reg.owner == group[0].id ? &group[0] : Find(reg.owner);
          if (maker && maker->unit == kAlu && !maker->done) place = 1u << maker->place & ~gone;
          load = reg.bank == kLanes && reg.there == kNotYet && !(sure && sure_reg == r);
        }
        Set<waits::T>(dut->wait_i, waits::place, place, int(l) * 2 + s);
        Set<waits::T>(dut->wait_i, waits::load, load, int(l) * 2 + s);
      }
    dut->eval();

    // ---- Check. What is said in the cycle of a flush does not count ----
    CheckLeft();
    CheckQuestion();
    if (flushed) CheckEmpty();
    int event = (page_comes || page_event) | (hint && !hinted) << 1 | own << 3;
    hinted = hint;
    bool leaves = false;
    Slot into_x = g;
    Look next_look;
    if (!flushing) {
      const Inst* go = CheckStart();
      if (go && came) into_x = {true, false, 0, go->id};
      CheckData();
      CheckX(bet, bet_reg, no_bets);
      CheckM1();
      if (load_in_m2) CheckFound();
      CheckM2(page_ok, fetch, other, page, hit, result);
      line_comes = comes;
      CheckAfter(sure, sure_reg);
      leaves = dut->gone_o;
      // Data that have not come help nobody.
      if (data_won || (data_in_g >= 0 && !data_bet)) event |= 4;
      data_won = data_in_g >= 0 && data_bet;
      if (in_m2 && in_m2->unit == kStore && look.known) event |= 4;
      if (unlocks) event |= 4;
      CheckRest(event);

      // ---- What happens at the end of the cycle ----
      if (after.valid && report_due.valid) {
        Inst* i = Find(after.id);
        i->done |= report_due.done;
        i->failed |= report_due.fail;
        if (report_due.shut) Close(i, now);
      }
      if (sure) regs[size_t(sure_reg)].there = now;
      if (bet) regs[size_t(bet_reg)].bet_from = regs[size_t(bet_reg)].bet_to = now + 1;
      EndOfM2(result);
      EndOfStores();
      if (const Inst* i = m1.booked ? nullptr : In(m1)) next_look = LookUp(*i);
      for (Inst& i : window) {
        if (i.unit == kAlu && i.alu_at == now) {
          Reg& r = regs[size_t(i.dst)];
          r.there = !i.bets ? now + 1 : i.wins ? now + 2 : kNotYet;
          r.bet_from = now + 1;
          r.bet_to = now + 2;
          r.wins = i.wins;
        }
        if (i.unit == kAlu && !i.done && (gone >> i.place & 1)) {
          alu_places &= ~(1u << i.place);
          i.done = true;
        }
        if (i.unit == kBranch && !i.done && i.act <= now) {
          i.done = true;
          i.failed = Percent(unsigned(mix.wrong));
          if (!i.failed) Close(&i, now);
        }
      }
    }
    if (page_comes && table[{mode, page_vpage}].big && !wrote) {
      SmallEntry& e = big[(page_vpage >> 9) % kBig];
      seen.big_evicted += e.valid && e.vpage >> 9 != page_vpage >> 9;
      e = {!(flushing && flush_steer && !flush_to_head) || e.valid, mode, page_vpage, table[{mode, page_vpage}],
           page_store};
    }
    if (page_comes) {
      SmallEntry& e = small[page_vpage % kPages];
      seen.evicted += e.valid && e.vpage != page_vpage;
      seen.other_mode += e.valid && e.vpage == page_vpage && e.mode != mode;
      // In the cycle of a flush that takes pages out only the bits of the old one count.
      const bool there = !(flushing && flush_steer && (!flush_to_head || wrote)) || (e.valid && Good(e));
      e = {there, mode, page_vpage, table[{mode, page_vpage}], page_store};
      if (wrote && page_sure) e.e.load_ok = e.e.store_ok = false, e.for_store = true;
    }
    EndOfQuestion(flushing);
    // A load beside it may have read the cache just before, so the store is found
    // for one cycle more.
    if (!stores.empty() && stores.front().gone) stores.pop_front();
    if (StoreForCache(cache_free) && cache_free) {
      Queued& s = stores.front();
      for (int b = 0; b < 8; b++)
        if (s.bytes >> b & 1) memory[s.page << 12 | s.offset | uint64_t(b)] = uint8_t(s.data >> (8 * b));
      s.gone = true;
      in_cache++;
      written = true;
      seen.written++;
    }
    if (Percent(2) && !lines.empty()) std::next(lines.begin(), long(Rnd(lines.size())))->second = false;

    if (over) over->bar = kOver;
    left_due = false;
    for (const Inst& i : window)
      if (!left_due && i.unit == kLoad && (!i.left || i.left_at == now)) left_due = true, left_rob = i.rob;
    for (const Inst& i : group) {
      if (!left_due && i.unit == kLoad) left_due = true, left_rob = i.rob;
      in_queue += Memory(i);
      if (i.unit == kStore) stores.push_back({i.store});
      window.push_back(i);
    }
    in_queue -= leaves;
    after = m2;
    m2 = m1;
    look = next_look;
    m1 = x;
    x = into_x;
    g = {};
    if (Inst* i = booker[booker[0] ? 0 : 1]) {
      g = {true, true, booker[0] ? 0 : 1, i->id, !booker[0] && unsure, bool(Percent(60))};
      i->first = now;
      results[i->id] = rng();
      if (i->open && !g.bets) Close(i, now);
      seen.booked++;
      seen.both += booker[0] && booker[1];
    }
    blocked = pausing || booked;
    paused = pausing;
    seen.paused += pausing;
    last_event = cache_idle ? event & ~8 : event;
    flushed = flushing;
    if (flushing) Flush();
    else Retire();
    Clock(dut);
  }

  // The instructions of the head that loads wait for. Each keeps all younger loads
  // from starting until it is over; an atomic only until it has read its address. From
  // then on, but not at once, lock_i names 8 bytes. Some keep younger stores, too: a store
  // that comes in while there is one waits until the oldest of all is over, and so on.
  // Returns the one that is over.
  bool holder = false, holds_stores = false, unlocks = false;
  Inst* Bars() {
    Inst* over = nullptr;
    const Inst* first = nullptr;
    int used = 0;
    holds_stores = false;
    for (const Inst& i : window) if (i.bar == kLocks) used |= 1 << i.lock;
    for (Inst& i : window) {
      if (i.bar == kNone || i.bar == kOver) continue;
      if (!over && Certain(i) && i.act <= now) {
        over = &i;
      } else if (i.bar == kHolds && i.atomic && used != 3 && Percent(30)) {
        i.bar = kLocks;
        i.lock = used == 1 || (used == 0 && Rnd(2));
        i.lock_from = now + long(Rnd(5));
        used |= 1 << i.lock;
      }
      if (i.bar == kHolds && !first) first = &i;
      holds_stores |= i.bar == kHolds && i.bars_stores;
    }
    holder = first != nullptr;
    unlocks = over || Percent(2);
    dut->unlock_i = unlocks;
    Randomize(dut->hold_i, hold::T::kBits);
    Set<hold::T>(dut->hold_i, hold::valid, holder);
    if (holder) Set<hold::T>(dut->hold_i, hold::rob, first->rob);
    if (holder) Set<hold::T>(dut->hold_i, hold::stores, holds_stores);
    for (Inst& i : window) {
      i.holding &= holder && i.id > first->id;
      if (i.holding || (holder && i.unit == kLoad && i.id > first->id)) i.held = now;
    }
#ifdef STORE_QUEUE
    Randomize(dut->lock_i, 2 * lock::T::kBits);
    for (int k = 0; k < 2; k++) Set<lock::T>(dut->lock_i, lock::valid, 0, k);
    for (const Inst& i : window) {
      if (i.bar != kLocks || now < i.lock_from) continue;
      Set<lock::T>(dut->lock_i, lock::valid, 1, i.lock);
      Set<lock::T>(dut->lock_i, lock::rob, i.rob, i.lock);
      Set<lock::T>(dut->lock_i, lock::offset, i.locked >> 3, i.lock);
    }
#endif
    return over;
  }

  void PutUop(int lane, const Inst& i) {
    using U = uop::T;
    auto& port = dut->uop_i;
    Set<U>(port, uop::valid, 1, lane);
    Set<U>(port, uop::unit, uint64_t(i.unit), lane);
    if (Memory(i)) Set<U>(port, uop::op, uint64_t(i.funct3), lane);
    Set<U>(port, uop::bars, i.bar != kNone, lane);
    if (i.bar != kNone) Set<U>(port, uop::insn, uint64_t(i.bars_stores) << 6 | (rng() & 0xffffffbf), lane);
    Set<U>(port, uop::writes, i.dst >= 0, lane);
    Set<U>(port, uop::offset, uint64_t(i.offset), lane);
    Set<U>(port, uop::rob, i.rob, lane);
    Set<U>(port, uop::store, i.store, lane);
    Set<U>(port, uop::used0, i.src[0] >= 0, lane);
    if (i.src[0] >= 0) Set<U>(port, uop::src0, Bits(i.src[0]), lane);
    Set<U>(port, uop::used1, i.src[1] >= 0, lane);
    if (i.src[1] >= 0) Set<U>(port, uop::src1, Bits(i.src[1]), lane);
    if (i.dst >= 0) Set<U>(port, uop::dst, Bits(i.dst), lane);
  }

  // ---- G: what S picked in the last cycle ----
  Inst* AtRob(uint64_t rob) {
    for (Inst& i : window) if (i.rob % (2 * kWindow) == rob) return &i;
    return nullptr;
  }
  Inst* NextData() {                   // the next store whose data has to start
    for (Inst& i : window) if (i.unit == kStore && i.data_sent == kNotYet) return &i;
    return nullptr;
  }
  const Inst* CheckStart() {
    using T = go::T;
    const long s = now - 1;
    const bool valid = Read<T>(dut->go_o, go::valid);
    const Inst* could = nullptr;       // the oldest one that could start for the first time
    bool stores_tried = true;
    for (const Inst& i : window) {
      if (Memory(i) && !could && i.first == kNotYet && i.entered < s && i.lost + 1 < s && Usable(i.src[0], s) &&
          i.held + 1 < s && (i.unit == kStore || stores_tried)) could = &i;
      if (i.unit == kStore && i.tried >= s) stores_tried = false;
    }
    if (blocked) Check("start: the slot is taken", 0, valid, 0);
    else if (could) Check("start: nobody, but one could", 0, valid, 1);
    if (!valid) return nullptr;
    Inst* i = AtRob(Read<T>(dut->go_o, go::rob));
    const bool waits = i && Memory(*i) && i->entered < s && i->lost + 1 < s && !i->left && !i->away;
    Check("start: one that waits", 0, waits, 1);
    if (!waits) return nullptr;
    // Loads that come back for nothing can keep the store from the cache that they wait for.
    if (i->rests) Check("again: not without a reason", 0, i->helped < s, 1);
    if (could) Check("start: the oldest one", 0, i->rob <= could->rob, 1);
    Check("start: its operand is there", 0, Usable(i->src[0], s), 1);
    Check("start: the head does not hold it", 0, i->held + 1 < s, 1);
    seen.held += i->held != kNever && i->first == kNotYet && i->unit == kLoad;
    seen.held_stores += i->held != kNever && i->first == kNotYet && i->unit == kStore;
    for (const Inst& o : window)
      if (o.id < i->id && o.unit == kStore && i->unit == kLoad) Check("start: older stores first", 0, o.tried < s, 1);
    Check("go: store", 0, Read<T>(dut->go_o, go::store), i->store % (2 * kStores));
    Check("go: is_store", 0, Read<T>(dut->go_o, go::is_store), i->unit == kStore);
    if (i->src[0] >= 0) Check("go: base", 0, Read<T>(dut->go_o, go::base), Bits(i->src[0]));
    else Check("go: x0", 0, Read<T>(dut->go_o, go::base) & 0x13f, 0);
    Check("go: offset", 0, Read<T>(dut->go_o, go::offset), uint64_t(i->offset) & 4095);
    Check("go: funct3", 0, Read<T>(dut->go_o, go::funct3), uint64_t(i->funct3));
    Check("go: dst", 0, Read<T>(dut->go_o, go::dst) & 0x13f, Bits(i->dst, 0));
    Check("go: known", 0, Read<T>(dut->go_o, go::known), i->page_found);
    if (i->page_found) Check("go: page", 0, Read<T>(dut->go_o, go::page), i->paddr >> 12);
    const bool bets = !Sure(i->src[0], s);
    Check("go: bet", 0, Read<T>(dut->go_o, go::bet), bets);
    if (!came) {
      seen.bets_lost++;
      seen.alu_lost += regs[size_t(i->src[0])].bank != kLanes;
      i->lost = s;
      return i;
    }
    seen.bets_won += bets;
    seen.again += i->first != kNotYet;
    if (i->first == kNotYet) {
      i->first = s;
      i->tried = s + bets;
    }
    i->away = true;
    i->rests = false;
    i->happened = last_event;
    return i;
  }

  // The data of the stores, in order, each as soon as it is there.
  void CheckData() {
    using T = data_go::T;
    const long s = now - 1;
    // A lost bet stops the start behind it, too.
    Inst* next = NextData();
    const bool can = next && next->entered < s && next->data_lost + 1 < s && Usable(next->src[1], s) && !paused;
    const bool sent = Read<T>(dut->data_go_o, data_go::valid);
    Check("data of the next store", 0, sent, can);
    data_in_x = data_in_g;
    data_in_g = -1;
    if (!sent || !can) return;
    Check("data: store", 0, Read<T>(dut->data_go_o, data_go::store), next->store % (2 * kStores));
    if (next->src[1] >= 0) Check("data: register", 0, Read<T>(dut->data_go_o, data_go::src), Bits(next->src[1]));
    else Check("data: x0", 0, Read<T>(dut->data_go_o, data_go::src) & 0x13f, 0);
    const bool bets = data_bet = !Sure(next->src[1], s);
    Check("data: bet", 0, Read<T>(dut->data_go_o, data_go::bet), bets);
    if (!data_came) {
      seen.data_lost++;
      next->data_lost = s;
      return;
    }
    seen.data_won += bets;
    next->data_sent = s;
    data_in_g = next->id;
  }

  void CheckX(bool bet, int bet_reg, bool no_bets) {
    using T = ask::T;
    const Inst* i = In(x);
    // The cache aligns a booked result, too, but it reads nothing for it.
    const bool asks = i && !x.booked && i->unit == kLoad;
    Check("cache: asked", 0, Read<T>(dut->ask_o, ask::valid), asks);
    if (asks || (i && x.booked)) {
      Check("cache: offset", 0, Read<T>(dut->ask_o, ask::offset), x.booked ? 0 : i->address & 4095);
      Check("cache: funct3", 0, Read<T>(dut->ask_o, ask::funct3), x.booked ? 3 : uint64_t(i->funct3));
      Check("cache: ones", 0, Read<T>(dut->ask_o, ask::ones), !x.booked && i->dst >= 64 && i->funct3 == 2);
    }
    const bool sure = x.booked && !x.bets;
    const bool bets = i && i->dst >= 0 && (sure || !no_bets);
    seen.quiet += i && i->dst >= 0 && !bets;
    Check("bet", 0, bet, bets);
    if (bets) Check("bet: cannot be lost", 0, Read<wake::T>(dut->wake_o, wake::bet_won), sure);
    if (bets) Check("bet: register", 0, uint64_t(bet_reg), uint64_t(i->dst));
  }

  void CheckM1() {
    using T = search::T;
    const Inst* i = m1.booked ? nullptr : In(m1);
    Check("search", 0, Read<T>(dut->search_o, search::valid), i != nullptr);
    if (!i) return;
    Check("search: is_store", 0, Read<T>(dut->search_o, search::is_store), i->unit == kStore);
    Check("search: store", 0, Read<T>(dut->search_o, search::store), i->store % (2 * kStores));
    Check("search: rob", 0, Read<T>(dut->search_o, search::rob), i->rob % (2 * kWindow));
    Check("search: offset", 0, Read<T>(dut->search_o, search::offset), i->address & 4095);
    Check("search: bytes", 0, Read<T>(dut->search_o, search::bytes), Bytes(*i));
  }
  Look LookUp(const Inst& i) {
    Look l;
    const uint64_t vpage = i.address >> 12;
    const SmallEntry& e = small[vpage % kPages];
    const SmallEntry& b = big[(vpage >> 9) % kBig];
    const bool here = e.valid && !((e.mode ^ mode) & ~e.e.any) && e.vpage == vpage;
    const bool in_big = b.valid && !((b.mode ^ mode) & ~b.e.any) && b.vpage >> 9 == vpage >> 9 &&
                        (i.unit == kLoad || (b.for_store && b.e.store_ok));
    seen.any_mode += here && e.mode != mode;
    seen.big += in_big && !here;
    seen.big_both += in_big && here && !(e.e.load_ok && e.e.store_ok);
    l.was_known = l.known = i.page_found;
    l.certain = ToldCertain(i);
    if (!l.known) {
      if (i.address % uint64_t(Size(i)) || uint64_t(int64_t(i.address << 25) >> 25) != i.address) l.redo = true;
      else if (in_big) l.known = true;
      else if (here && i.unit == kLoad) (e.e.load_ok ? l.known : l.redo) = true;
      else if (here && e.for_store) (e.e.store_ok ? l.known : l.redo) = true;
    }
    if (i.unit != kLoad) return l;
    for (const Queued& s : stores) {
      if (s.number >= i.store) break;
      Check("search: older stores have left their offset", 0, s.has_offset, 1);
      if (s.offset != (i.address & 4088) || !(s.bytes & Bytes(i))) continue;
      l.overlap = true;
      l.covers = !(Bytes(i) & ~s.bytes) && s.has_page && s.has_data;
      l.page = s.page;
      l.data = s.data;
      l.bytes = s.bytes;
      seen.after_write += s.gone;
      seen.at_once += l.covers && s.since == now;
    }
    for (const Inst& o : window) {
      if (o.bar != kLocks || now < o.lock_from) continue;
      if (o.id < i.id && o.locked == (i.address & 4088)) {
        l.overlap = true;
        l.covers = false;
        seen.locked++;
      } else {
        seen.beside_lock++;
      }
    }
    return l;
  }

  void CheckM2(bool page_ok, bool fetch, bool other, uint64_t page, bool hit, uint64_t result) {
    using T = leave::T;
    const Inst* i = In(m2);
    const bool asked = i && !m2.booked, load = asked && i->unit == kLoad;
    const bool data = load && look.known && (look.overlap ? look.covers && look.page == i->paddr >> 12 : hit);
    const bool got = asked && (load ? data : look.known);
    Check("answer", 0, Read<T>(dut->leave_o, leave::valid), asked);
    Check("a place is free", 0, dut->gone_o, asked && (got || look.redo));
    const bool result_comes = m2.booked && (!m2.bets || m2.comes);
    if (i) Check("a bet is won", 0, dut->m2_ok_o, result_comes || data);
    if (i && i->dst >= 0)
      Check("in M2: register", 0, Read<wake::T>(dut->wake_o, wake::m2_fp) << 6 | Read<wake::T>(dut->wake_o, wake::m2_tag),
            uint64_t(i->dst));
    seen.load_lost += load && !data;
    Check("cache: page allowed", 0, page_ok, load && look.known);
    Check("cache: fetch", 0, fetch, load && look.known && !look.overlap && (EARLY || look.certain));
    if (fetch && !EARLY && i) Check("cache: fetch for a certain one", 0, Certain(*i), 1);
    if (load || (i && m2.booked)) Check("cache: other", 0, other, m2.booked || look.overlap);
    if (i && result_comes) Check("booked result", 0, result, results[i->id]);
    if (!asked) return;
    Check("answer: which", 0, Read<T>(dut->leave_o, leave::answer), look.redo ? kRedo : got ? kData : kLater);
    Check("answer: known", 0, Read<T>(dut->leave_o, leave::known), look.known);
    if (look.known) Check("answer: page", 0, Read<T>(dut->leave_o, leave::page), i->paddr >> 12);
    if (load && look.known) Check("cache: page", 0, page, i->paddr >> 12);
    // Done again if it has to be, and only then. The data is right, unless an
    // older store will be done again: then this load will be, too.
    const bool in_vain = wrote && i->id > wrote_for;
    if ((look.redo || got) && !(in_vain && look.redo)) Check("answer: the head has to do it", 0, look.redo, i->redo);
    if (data) {
      bool wrong_path = false;
      for (const Inst& o : window) wrong_path |= o.id < i->id && o.unit == kStore && o.redo;
      if (!wrong_path) Check("data of a load", 0, result, Expected(*i));
      seen.loads++;
      seen.forwarded += look.overlap;
    }
    seen.by_head += look.redo;
    if (!look.redo && !got) (!look.known ? seen.pages_later : look.overlap ? seen.stores_later : seen.lines_later)++;
  }
  void EndOfM2(uint64_t result) {
    write_due = m2.valid && Find(m2.id)->dst >= 0 && dut->m2_ok_o;
    write_data = result;
    report_due = {};
    if (!m2.valid) return;
    Inst& i = *Find(m2.id);
    if (m2.booked && m2.bets) (m2.comes ? seen.result_won : seen.result_lost)++;
    if (m2.booked && m2.bets && !m2.comes) {
      i.first = kNotYet;               // it books again
      i.act = now + 1 + long(Rnd(uint64_t(mix.slowness)));
      return;
    }
    if (m2.booked) {
      if (i.open) Close(&i, now);
      report_due = {true, true, false, false};
      return;
    }
    const uint64_t answer = Read<leave::T>(dut->leave_o, leave::answer);
    report_due.done = i.unit == kLoad && answer == kData;
    report_due.shut = look.known && !look.was_known;
    report_due.fail = answer == kRedo;
    report_due.valid = report_due.done || report_due.shut || report_due.fail;
    i.page_found = look.known;
    i.away = false;
    if (answer == kLater) {
      i.rests = true;
      i.rests_since = now;
      i.helped = kNotYet;
      i.helps = !look.known ? 1 : look.overlap ? 6 : line_comes ? 8 : 2;
      i.tried_certain = look.certain || (page_missed && (asks || mine));    // its question is as good as a new try
      return;
    }
    i.left = true;
    i.left_at = now;
    if (Queued* s = i.unit == kStore && answer == kData ? StoreAt(i.store) : nullptr) {
      s->has_page = true;
      s->since = now;
      s->page = i.paddr >> 12;
    }
  }

  void CheckAfter(bool sure, int sure_reg) {
    const Inst* i = In(after);
    const bool writes = i && write_due, reports = i && report_due.valid;
    Check("write", 0, Read<writes_::T>(dut->write_o, writes_::valid), writes);
    Check("sure", 0, sure, writes);
    if (writes) Check("sure: register", 0, uint64_t(sure_reg), uint64_t(i->dst));
    if (writes) {
      Check("write: register", 0, Read<writes_::T>(dut->write_o, writes_::fp) << 6 | Read<writes_::T>(dut->write_o, writes_::tag),
            uint64_t(i->dst));
      Check("write: data", 0, Read<writes_::T>(dut->write_o, writes_::data), write_data);
    }
    Check("report", 0, Read<report::T>(dut->report_o, report::valid), reports);
    if (reports) {
      Check("report: place", 0, Read<report::T>(dut->report_o, report::at), i->rob % kWindow);
      Check("report: done", 0, Read<report::T>(dut->report_o, report::done), report_due.done);
      Check("report: shut", 0, Read<report::T>(dut->report_o, report::shut), report_due.shut);
      Check("report: fail", 0, Read<report::T>(dut->report_o, report::fail), report_due.fail);
    }
  }

  // Who was told to come again does so in the cycle after an event that may help,
  // also one since its last start, and after 16 cycles in any case. This is
  // exact for the oldest one in the queue, for no other goes before it. Nobody
  // comes earlier (CheckStart).
  void CheckRest(int event) {
    bool oldest = true;
    for (Inst& i : window) {
      if (!Memory(i) || i.left) continue;
      if (i.away) i.happened |= event;
      if (i.away && cache_idle) i.happened &= ~8;
      if (i.rests) {
        if (oldest && i.helped < now - 1 && !blocked) Check("again: it could have started", 0, 0, 1);
        const bool timer = now % 16 == 0;     // the same for all, counted from the reset
        if (i.helped == kNotYet && now > i.rests_since &&
            (((event | i.happened) & i.helps) || (ToldCertain(i) && !i.tried_certain) || timer)) {
          i.helped = now;
          seen.timer += timer;
          seen.own += ((event | i.happened) & i.helps) == 8;
        } else {
          seen.not_own += i.helped == kNotYet && event == 8;
        }
      }
      oldest = false;
    }
  }

  // ---- The question for a page ----
  // The MMU looks into its TLB, for one that may walk also into the page tables. In half
  // of the time it wants to know the question one cycle ahead, as with FPGA_TIMING. Now
  // and then it is busy with the head.
  void AnswerQuestion() {
    using T = page_ask::T;
    const bool walk = Read<T>(dut->page_ask_o, page_ask::walk), is_store = Read<T>(dut->page_ask_o, page_ask::is_store);
    const uint64_t vpage = Read<T>(dut->page_ask_o, page_ask::vpage);
    done = none = writes = false;
    Randomize(dut->page_end_i, page_end::T::kBits);
    if (Read<T>(dut->page_ask_o, page_ask::valid)) {
      const PageEntry& e = table[{mode, vpage}];
      const uint64_t question = vpage << 3 | uint64_t(is_store) << 2 | uint64_t(walk) << 1 | 1;
      // What the small TLB allows has its A and D bits: for that no walk writes one.
      const SmallEntry& in_tlb = small[vpage % kPages];
      auto allows = [&](const SmallEntry& t) { return t.valid && (is_store ? t.for_store && t.e.store_ok : t.e.load_ok); };
      const SmallEntry& in_big = big[(vpage >> 9) % kBig];
      const bool found = (in_tlb.vpage == vpage && allows(in_tlb)) || (in_big.vpage >> 9 == vpage >> 9 && allows(in_big));
      const bool passing = m2.valid && !m2.booked && ask.valid && ask.id == m2.id && look.known;
      writes = question == asked && !page_comes && walk && !wrote && !found && !passing && Percent(10);
      if (question != asked) {
        answer_at = now + (Percent(60) ? 0 : long(Rnd(uint64_t(mix.slowness) * 2)));
        has_it = Percent(70) && e.load_ok && (e.store_ok || !is_store);
      }
      asked = question;
      const bool ahead = Read<T>(dut->page_ask_o, page_ask::ahead);
      if (ahead) Check("question: told one cycle ahead", 0, told, vpage << 1 | uint64_t(is_store));
      seen.blind += !ahead;
      if (writes) answer_at = std::max(answer_at, now + 1);
      if (now >= answer_at && (ahead || now / 1000 % 2) && Percent(90)) (walk || has_it ? done : none) = true;
    } else {
      asked = 0;
    }
    Set<page_end::T>(dut->page_end_i, page_end::done, done);
    Set<page_end::T>(dut->page_end_i, page_end::none, none);
    Set<page_end::T>(dut->page_end_i, page_end::wrote, writes);
    told = Read<page_ahead::T>(dut->page_ahead_o, page_ahead::vpage) << 1 |
           Read<page_ahead::T>(dut->page_ahead_o, page_ahead::is_store);
  }
  // A store: only when all older stores are written, and all older loads have their data.
  bool MayWalk(const Inst& i) { return ask.certain && (i.unit != kStore || (ask.first && !ask.behind)); }
  void CheckQuestion() {
    using T = page_ask::T;
    const Inst* i = m2.booked ? nullptr : In(m2);
    const Inst* const old = ask.valid ? Find(ask.id) : nullptr;
    if (ask.valid) Check("question: who asked is still there", 0, old != nullptr, 1);
    const bool old_walks = old && MayWalk(*old);
    const bool busy = old && (old_walks || !ask.waits);
    page_missed = i && !look.known && !look.redo;
    passes = i && !page_missed;
    mine = i && ask.valid && ask.id == i->id;
    const uint64_t vpage = i ? i->address >> 12 : 0;
    const bool coming = i && ask.vpage == vpage && ask.is_store == (i->unit == kStore) && (ask.valid || came_1 || came_2);
    const bool kept = keeps && keeps_place == vpage % kPages;
    asks = page_missed && !mine && (look.certain || (!busy && !kept && !coming));
    seen.taken_over += asks && look.certain && busy;
    seen.kept_out += page_missed && kept;
    const Inst* const who = asks ? i : busy ? old : nullptr;
    Check("question", 0, Read<T>(dut->page_ask_o, page_ask::valid), who != nullptr);
    if (who) {
      const bool walk = !asks && old_walks;    // from M2 it only looks
      Check("question: page", 0, Read<T>(dut->page_ask_o, page_ask::vpage), who->address >> 12);
      Check("question: is_store", 0, Read<T>(dut->page_ask_o, page_ask::is_store), who->unit == kStore);
      Check("question: may walk", 0, Read<T>(dut->page_ask_o, page_ask::walk), walk);
      Check("question: ahead", 0, Read<T>(dut->page_ask_o, page_ask::ahead), asks ? ahead_m1 : ahead_ask);
      if (Read<T>(dut->page_ask_o, page_ask::walk)) {
        Check("question: a walk, ahead", 0, Read<T>(dut->page_ask_o, page_ask::walk_ahead), ahead_ask);
        Check("question: no walk for one that can be removed", 0, Certain(*who), 1);
        Check("question: no flush before the end of a walk", 0, now == flush_at, 0);
        if (who->unit == kStore) {
          Check("question: no walk before older stores are written", 0, who->store, in_cache);
          for (const Inst& load : window)
            if (load.unit == kLoad && load.rob < who->rob)
              Check("question: no walk before older loads have their data", 0, load.left, 1);
        }
      }
      seen.questions += asks;
      seen.walks += walk && done;
      seen.nothing += none;
      seen.held_up += !asks && ask.certain && ask.behind && who->unit == kStore && who->store == in_cache;
    }
    Check("question of the next cycle: waits", 0, Read<page_ahead::T>(dut->page_ahead_o, page_ahead::waits), busy);
    ahead_m1 = !busy;
    ahead_ask = busy && !asks;
  }
  void EndOfQuestion(bool flushing) {
    const Inst* i = m2.booked ? nullptr : In(m2);
    const bool goes = keeps && passes && keeps_for == i->id;    // it has its page
    const bool kept = page_missed && keeps && keeps_place == (i->address >> 12) % kPages;
    const long asker = asks ? i->id : ask.id;
    const bool certain = asks ? look.certain : ask.certain && !(passes && mine);
    page_sure = asks ? look.certain : ask.valid && MayWalk(*Find(ask.id));
    page_event = none || soon || (goes && blocks);
    soon = asks && !done && !none;
    blocks = (blocks && !goes) || kept;
    if (done && certain) keeps = true, keeps_for = asker, keeps_place = asked >> 3 & (kPages - 1);
    else if (goes) keeps = false;
    if (asks) ask = {true, false, false, false, false, i->id, i->unit == kStore, i->address >> 12};
    ask.waits |= none;
    seen.in_vain += flushing && ask.valid;
    if (flushing || done || (passes && mine)) ask.valid = false;
    if (flushing) keeps = false;
    if (writes) {
      seen.ptes_written++;
      wrote = true;
      wrote_for = asker;
      Find(asker)->redo = true;
    }
    if (ask.valid) ask.certain = ToldCertain(*Find(ask.id));
    ask.behind = ask.valid && left_due && left_rob < Find(ask.id)->rob;
    ask.first = ask.valid && Find(ask.id)->store == in_cache;    // before in_cache moves on
    came_2 = came_1 && !asks;
    came_1 = done;
    page_comes = done;
    page_vpage = asked >> 3;
    page_store = asked >> 2 & 1;
  }
  void CheckLeft() {
    Check("loads left", 0, Read<left::T>(dut->left_o, left::load), left_due);
    if (left_due) Check("loads left: the oldest", 0, Read<left::T>(dut->left_o, left::load_rob), left_rob % (2 * kWindow));
    Check("loads left: store", 0, Read<left::T>(dut->left_o, left::store), 0);
  }
  void CheckEmpty() {
    Check("after a flush: start", 0, Read<go::T>(dut->go_o, go::valid), 0);
    Check("after a flush: data", 0, Read<data_go::T>(dut->data_go_o, data_go::valid), 0);
    Check("after a flush: cache", 0, Read<ask::T>(dut->ask_o, ask::valid), 0);
    Check("after a flush: search", 0, Read<search::T>(dut->search_o, search::valid), 0);
    Check("after a flush: answer", 0, Read<leave::T>(dut->leave_o, leave::valid), 0);
    Check("after a flush: bet", 0, Read<wake::T>(dut->wake_o, wake::bet), 0);
    Check("after a flush: sure", 0, Read<wake::T>(dut->wake_o, wake::sure), 0);
    Check("after a flush: write", 0, Read<writes_::T>(dut->write_o, writes_::valid), 0);
    Check("after a flush: report", 0, Read<report::T>(dut->report_o, report::valid), 0);
    Check("after a flush: question", 0, Read<page_ask::T>(dut->page_ask_o, page_ask::valid), 0);
  }

  // The store queue learns offsets in M1, pages in M2, data one cycle after G.
  void EndOfStores() {
    if (const Inst* i = m1.booked ? nullptr : In(m1))
      if (i->unit == kStore) {
        Queued* s = StoreAt(i->store);
        s->has_offset = true;
        s->offset = i->address & 4088;
        s->bytes = Bytes(*i);
      }
    if (const Inst* i = Find(data_in_x)) {
      Queued* s = StoreAt(i->store);
      s->has_data = true;
      s->since = now;
      s->data = i->data;
    }
    StoresDone();
  }

  uint64_t in_cache = 0;             // the number of the oldest store that is not
#ifdef STORE_QUEUE
  // ---- The real store queue: does it do what the model does? ----
  // The data of a store, as they were in the register, one cycle after its G.
  void StoreQueueInputs(bool) {
    Randomize(dut->data_i, 64);
    if (const Inst* i = Find(data_in_g)) Put(dut->data_i, 0, 8 * Size(*i), i->data >> (8 * (i->address & 7)));
    Randomize(dut->commit_i, kLanes * commit::T::kBits);
    for (size_t l = 0; l < size_t(kLanes); l++) {
      Set<commit::T>(dut->commit_i, commit::valid, l < retired.size(), int(l));
      if (l < retired.size()) Set<commit::T>(dut->commit_i, commit::is_store, retired[l], int(l));
    }
  }
  void CheckFound() {
    using T = found::T;
    Check("found: overlap", 0, Read<T>(dut->found_o, found::overlap), look.overlap);
    if (!look.overlap) return;
    Check("found: covers", 0, Read<T>(dut->found_o, found::covers), look.covers);
    if (!look.covers) return;
    Check("found: page", 0, Read<T>(dut->found_o, found::page), look.page);
    CheckBytes("found: data", look.bytes, Read<T>(dut->found_o, found::data), look.data);
  }
  static void CheckBytes(const char* what, uint32_t bytes, uint64_t got, uint64_t want) {
    for (int b = 0; b < 8; b++) if (bytes >> b & 1) Check(what, b, got >> (8 * b) & 255, want >> (8 * b) & 255);
  }
  bool StoreForCache(bool taken) {
    using T = put::T;
    dut->put_ready_i = taken;
    dut->eval();
    Check("store queue: the oldest one left", 0, dut->store_left_o, in_cache % (2 * kStores));
    if (!Read<T>(dut->put_o, put::valid)) return false;
    const bool right = !stores.empty() && stores.front().final;
    Check("for the cache: a store that has retired", 0, right, 1);
    if (!right) return false;
    const Queued& s = stores.front();
    Check("for the cache: address", 0, Read<T>(dut->put_o, put::addr), (s.page << 12 | s.offset) >> 3);
    Check("for the cache: bytes", 0, Read<T>(dut->put_o, put::bytes), s.bytes);
    CheckBytes("for the cache: data", s.bytes, Read<T>(dut->put_o, put::data), s.data);
    return true;
  }
  void StoresDone() {                // it says so itself, in program order
    using T = report::T;
    if (!Read<T>(dut->store_report_o, report::valid)) return;
    Inst* next = nullptr;
    for (Inst& i : window) if (!next && i.unit == kStore && !i.done) next = &i;
    const bool right = next && StoreAt(next->store)->has_page && StoreAt(next->store)->has_data;
    Check("done: a store that has its page and its data", 0, right, 1);
    if (!right) return;
    Check("done: the next one", 0, Read<T>(dut->store_report_o, report::at), next->rob % kWindow);
    Check("done: nothing else", 0, Read<T>(dut->store_report_o, report::done) << 2 |
          Read<T>(dut->store_report_o, report::shut) << 1 | Read<T>(dut->store_report_o, report::fail), 4);
    next->done = true;
  }
#else
  // ---- The model is the store queue ----
  void StoreQueueInputs(bool load_in_m2) {
    Randomize(dut->found_i, found::T::kBits);
    if (!load_in_m2) return;
    Set<found::T>(dut->found_i, found::overlap, look.overlap);
    Set<found::T>(dut->found_i, found::covers, look.covers && look.overlap);
    // A store that does not cover the load may be on the same page.
    if (look.overlap && (look.covers || Percent(50))) {
      Set<found::T>(dut->found_i, found::page, look.page);
      Set<found::T>(dut->found_i, found::data, look.data);
    }
  }
  void CheckFound() {}
  bool StoreForCache(bool) { return !stores.empty() && stores.front().final; }
  void StoresDone() {
    for (Inst& i : window)
      if (i.unit == kStore && !i.done) i.done = StoreAt(i.store)->has_page && StoreAt(i.store)->has_data;
  }
#endif

  // ---- The end of the window ----
  void Retire() {
    for (int l = 0; l < kLanes && !window.empty() && flush_at == kNotYet; l++) {
      Inst& i = window.front();
      if (i.unit == kStop && i.act <= now) i.done = i.failed = true;
      if (i.failed) {
        if (l > 0) return;
        flush_at = now + 1;
        flush_steer = i.unit != kBranch;
        flush_to_head = Memory(i);
        flush_forget = Percent(30);
        return;
      }
      if (!i.done || i.open) return;
      if (i.unit == kStore) StoreAt(i.store)->final = true;
      retired.push_back(i.unit == kStore);
      if (Memory(i)) Check("retired: it has left the queue", 0, i.left, 1);
      results.erase(i.id);
      window.pop_front();
      last_retired = now;
      seen.retired++;
    }
  }
  static bool Good(const SmallEntry& e) { return e.e.load_ok && (e.e.store_ok || !e.for_store); }
  // The test goes on behind the failed one, or at the place of a load or store,
  // as if that had trapped. The registers of all removed ones come back at once.
  void Flush() {
    seen.flushes++;
    if (!window.empty()) {
      const Inst& i = window.front();
      next_rob = i.rob + !Memory(i);
      next_store = i.store;
      next_x = i.x_before;
      next_f = i.f_before;
    }
    while (!stores.empty() && !stores.back().final) stores.pop_back();
    if (flush_steer && (!flush_to_head || wrote)) {
      if (flush_forget) {
        seen.clears++;
        small = {};
        big = {};
        NewTable();
      } else {
        for (SmallEntry& e : small) {
          e.valid = e.valid && Good(e);
          seen.kept += e.valid;
        }
        for (SmallEntry& e : big) seen.big_kept += e.valid;
        Allow();
      }
      if (Percent(50)) std::swap(mode, other_mode);
    }
    wrote = false;
    window.clear();
    results.clear();
    for (Reg& r : regs) r.there = r.bet_from = r.bet_to = kNever;
    alu_places = 0;
    in_queue = 0;
    g = x = m1 = m2 = after = Slot{};
    data_in_g = data_in_x = -1;
    left_due = false;
    last_retired = now;
    flush_at = Percent(15) ? now + 1 : kNotYet;      // sometimes one more, for nothing
    flush_steer = Rnd(2);
    flush_to_head = Rnd(2);
    flush_forget = Rnd(2);
  }
};

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  auto* dut = new Dut{&context};
  // memory slow head branch stop, wrong, waits, pause, hit, slowness, forget invent, odd, pages words, beside
  const Mix mixes[] = {
      {"everything", 50, 8, 4, 12, 1, 10, 40, 10, 80, 8, 10, 5, 2, 8, 4},
      {"full speed", 97, 0, 0, 1, 0, 1, 5, 0, 100, 1, 0, 0, 0, 1, 512},
      {"slow neighbours", 75, 5, 5, 5, 1, 5, 70, 30, 40, 40, 10, 2, 1, 8, 4},
      {"overlaps", 90, 2, 2, 2, 1, 5, 30, 5, 95, 6, 5, 2, 0, 3, 2, 15},
      {"many pages", 80, 2, 2, 5, 0, 5, 30, 5, 90, 5, 5, 2, 1, 120, 4},
      {"many flushes", 45, 5, 2, 40, 5, 60, 30, 5, 80, 2, 5, 5, 5, 8, 4},
      {"many results", 35, 40, 15, 5, 1, 5, 60, 20, 80, 3, 5, 5, 1, 8, 4},
      {"no hints", 80, 2, 2, 5, 1, 5, 30, 5, 60, 6, 100, 0, 1, 8, 4},
      {"constant hint", 97, 0, 0, 1, 0, 1, 5, 0, 100, 1, 0, 100, 0, 1, 1},
      {"atomics", 70, 0, 20, 2, 1, 5, 30, 5, 95, 6, 5, 2, 0, 2, 3, 15},
  };
  for (const Mix& mix : mixes) {
    dut->rst_ni = 0;
    World world(dut, mix);
    Clock(dut);
    Clock(dut);
    dut->rst_ni = 1;
    const Counts before = seen;
    for (int i = 0; i < 150000 && !fails; i++) {
      world.Cycle();
      if (world.now - world.last_retired > 2000) Check("something retires", 0, 0, 1);
    }
    std::printf("%-16s %6ld retired, %6ld loads done, %6ld tries again, %5ld flushes\n", mix.name,
                seen.retired - before.retired, seen.loads - before.loads, seen.again - before.again,
                seen.flushes - before.flushes);
  }
  Happened("loads with data", seen.loads);
  Happened("of them from a store", seen.forwarded);
  Happened("loads in M2 without: bets that are lost", seen.load_lost);
  Happened("loads and results that did not bet", seen.quiet);
  Happened("addresses that bet and won", seen.bets_won);
  Happened("addresses that bet and lost", seen.bets_lost);
  Happened("of them on an ALU", seen.alu_lost);
  Happened("store data that bet and won", seen.data_won);
  Happened("store data that bet and lost", seen.data_lost);
  Happened("answers 'later' for a page", seen.pages_later);
  Happened("for a line", seen.lines_later);
  Happened("for a store", seen.stores_later);
  Happened("answers 'the head has to do it'", seen.by_head);
  Happened("times only the 16 cycles helped", seen.timer);
  Happened("times a hint for the line that comes helped", seen.own);
  Happened("times it was for other loads", seen.not_own);
  Happened("questions for a page", seen.questions);
  Happened("answers after a walk, if it was needed", seen.walks);
  Happened("walks that wrote an A or D bit", seen.ptes_written);
  Happened("questions that would need a walk, too early", seen.nothing);
  Happened("stores whose walk waits only for an older load", seen.held_up);
  Happened("questions taken over by an instruction that is certain", seen.taken_over);
  Happened("questions removed by a flush", seen.in_vain);
  Happened("cycles in M2 with a place in the small TLB that belongs to another one", seen.kept_out);
  Happened("cycles with a question that was not told ahead", seen.blind);
  Happened("pages that replaced another one", seen.evicted);
  Happened("pages found only in the table for blocks of 2 MiB", seen.big);
  Happened("pages found there, and the small TLB does not allow everything", seen.big_both);
  Happened("blocks of 2 MiB that replaced another one", seen.big_evicted);
  Happened("blocks of 2 MiB kept over a flush", seen.big_kept);
  Happened("flushes", seen.flushes);
  Happened("of them all pages forgotten", seen.clears);
  Happened("pages kept over a flush", seen.kept);
  Happened("pages that replaced the one of the other mode", seen.other_mode);
  Happened("pages used in another mode than they were asked for", seen.any_mode);
  Happened("groups thrown away in the cycle of a flush", seen.thrown);
  Happened("results of slow units and head", seen.booked);
  Happened("of them two at once", seen.both);
  Happened("slots of the head that bet and won", seen.result_won);
  Happened("slots of the head that bet and lost", seen.result_lost);
  Happened("pauses", seen.paused);
  Happened("two loads or stores in one cycle", seen.two);
  Happened("cycles with a full queue", seen.full);
  Happened("loads that the head held back", seen.held);
  Happened("stores that the head held back", seen.held_stores);
  Happened("loads of 8 bytes that an atomic before them may write", seen.locked);
  Happened("loads of others, or before the atomic", seen.beside_lock);
  Happened("stores written", seen.written);
  Happened("found in the cycle after that", seen.after_write);
  Happened("found with what came in the same cycle", seen.at_once);
  return Finish(dut, kName);
}
