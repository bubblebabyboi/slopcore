// Testbench of the slow units (rtl/ooo/slop_ooo_slow.sv): multiply, divide and
// crypto. It plays everything around them: a random program, rename, the ALU
// queues, the registers, the load pipe with results of its own, the vector unit
// that wants the multiplier, and flushes at any time.
//
// The reference is a list of the instructions in the window and a few rules
// that say when each one starts, when its slot is booked, and four cycles later
// what its result is. The circuit has to do exactly that in every cycle. So
// nothing starts too early or too late, or twice, and nothing is heard of an
// instruction that was removed. The operations come from the models of the
// units' own testbenches.
//
// The registers of slop_ooo_slow_top are those of rename, of the operands and
// so on: what is driven in a cycle is seen by the circuit in the next one.
#include <algorithm>
#include <deque>
#include <vector>

#include "Vslop_ooo_slow_top.h"
#include "bext_golden.h"
#include "muldiv_golden.h"
#include "ooo_tb.h"

constexpr int kLanes = 2, kSpots = 12, kPlaces = 3, kWindow = 32, kLoadBank = 2;  // slop_ooo_pkg
constexpr long kNever = -1000;       // so long ago that it does not matter
constexpr long kNotYet = 1L << 60;

// ---- The operations, as in dec_t.op ----
enum Kind { kMul, kDiv, kClmul, kShort, kKinds };
constexpr int kAes64ks1i = 64 + 49;
static Kind KindOf(int op) {
  if (op < 64) return op & 4 ? kDiv : kMul;
  return op >= 64 + 29 && op <= 64 + 31 ? kClmul : kShort;
}
// Encoded like an ADDI, so decode gives them a constant: bit counts, AES64IM,
// AES64KS1I and SHA. Only AES64KS1I uses it.
static bool HasKonst(int op) {
  const int b = op - 64;
  return (b >= 11 && b <= 16) || b == 48 || b == 49 || (b >= 51 && b <= 58);
}
static uint64_t Eval(int op, uint64_t a, uint64_t b) {
  return op < 64 ? Golden(op & 7, op >> 3 & 1, a, b) : gold::eval(op & 63, a, b);
}
// Cycles from X until slop_muldiv_mc is done: 1, or 2 and one for every two bits
// of the quotient.
static int DivCycles(int op, uint64_t a, uint64_t b) {
  const bool word = op >> 3 & 1, sign = !(op & 1);
  if (word) {
    a = sign ? Sext32(uint32_t(a)) : uint32_t(a);
    b = sign ? Sext32(uint32_t(b)) : uint32_t(b);
  }
  if (b == 0 || (sign && b == ~0ULL && a == (word ? Sext32(1u << 31) : 1ULL << 63))) return 1;
  if (sign && int64_t(a) < 0) a = -a;
  if (sign && int64_t(b) < 0) b = -b;
  const int bits = a ? __builtin_clzll(b) - __builtin_clzll(a) + 1 : 0;
  return 2 + (bits > 0 ? (bits + 1) / 2 : 0);
}

struct Inst {
  int rob = 0;                       // with the lap
  int unit = 0;                      // unit_e: 0 ALU, 2 slow, 3 load
  int op = 0;
  int src[2] = {0, 0};               // 0: none
  int dst = 0;
  bool use_konst = false;
  uint64_t konst = 0, want = 0;
  int x_before = 0;                  // the next register when it came
  long entered = 0;                  // cycle of its Q
  long gone = kNotYet;               // ALU: cycle in which it leaves its queue
  long start = kNotYet, done = kNotYet, book = kNotYet;
  bool bet = true;                   // its result is announced early
};
struct Reg {
  uint64_t value = 0;
  int bank = 0, spot = 0;            // ALU: the place of the instruction that writes it
  // Cycles in which it was announced. alu: who starts later finds it. sure: M2
  long alu = kNever, bet = kNotYet, sure = kNotYet;
  bool won = false;                  // ALU: it had bet, and leaves one cycle after `alu`
  int kind = kKinds;                 // of the slow instruction that writes it,
  long start = kNever;               // and when that one started
};
struct Mix {
  int busy, slow;                    // percent: a group comes; an instruction is for this unit
  int kinds[kKinds];                 // weights
  int waits, delay, load;            // percent of operands that may be missing; cycles of an ALU; loads
  int flush, vector;                 // per 1000 cycles
};
struct Vec {
  bool busy = false, req = false;
  int sign = 0;
  uint64_t a = 0, b = 0;
};

static long started[kKinds], ops[128], early_users, late_users, alu_users, won_users, lost_bets, empty_m2, passed, no_room, both, no_slot,
    div_waits, flushes, flushed_div, flushed_clmul, flushed_queue, twice_flushed, vector_waits, products,
    busy_unit;
static long shortest[kKinds] = {kNotYet, kNotYet, kNotYet, kNotYet};

struct World {
  Vslop_ooo_slow_top* dut;
  Mix mix;
  std::vector<int> all_ops[kKinds];
  long now = 0;
  std::deque<Inst> window;           // oldest first
  Reg regs[64];
  int next_x = 1, next_rob = 0;
  long clmul_start = kNever, div_free = kNever;
  // What the circuit sees in this cycle, and what it did in the last one.
  bool flush = false, flushed = false;
  Vec vec, vec_1, vec_2;             // now, one and two cycles ago
  long vec_since = 0;
  int vec_left = 0;
  const Inst* starts = nullptr;
  bool paused = false, booked = false;
  Inst last_book;
  bool m2 = false, m2_fp = false;    // in the last cycle: a result came out of M2, of this register
  int m2_tag = 0;

  World(Vslop_ooo_slow_top* d, const Mix& m) : dut(d), mix(m) {
    for (int op = 0; op < 16; op++)
      if (op < 9 || op >= 12) all_ops[KindOf(op)].push_back(op);
    for (int op = 0; op < 64; op++)
      if (gold::in_pipe(op)) all_ops[KindOf(64 + op)].push_back(64 + op);
    for (Reg& r : regs) r.value = Value();
    regs[0].value = 0;
  }

  static uint64_t Value() {
    static const uint64_t corners[] = {0, 1, 2, 3, 0x7fffffff, 0x80000000, 0xffffffff, 1ULL << 63,
                                       ~0ULL, ~0ULL >> 1, 0xffffffff80000000, 0x0706050403020100};
    switch (Rnd(4)) {
      case 0: return corners[Rnd(12)];
      case 1: return rng() >> Rnd(64);
      case 2: return -(rng() >> Rnd(64));
      default: return rng();
    }
  }
  // Who starts in cycle s finds this register.
  bool Usable(int reg, long s) const {
    const Reg& r = regs[reg];
    return reg == 0 || r.alu < s || r.sure < s || r.bet == s - 1;
  }

  // ---- A new instruction, seen in the next cycle ----
  int OldRegister() {
    auto back = [&](uint64_t k) { return 1 + (next_x - 1 + 63 - 1 - int(k)) % 63; };
    if (Percent(unsigned(mix.waits))) return back(Rnd(4));
    if (Percent(10)) return 0;
    for (int tries = 0; tries < 10; tries++) {
      const int r = back(Rnd(30));   // is not given out again while this one is in the window
      if (Usable(r, now + 2)) return r;
    }
    return 0;
  }
  Inst Make(uint32_t* spots) {
    Inst i;
    i.rob = next_rob;
    next_rob = (next_rob + 1) % (2 * kWindow);
    i.entered = now + 1;
    i.x_before = next_x;
    for (int& s : i.src) s = OldRegister();
    i.konst = rng();
    if (Percent(unsigned(mix.slow))) {
      i.unit = 2;
      int sum = 0, k = 0;
      for (int w : mix.kinds) sum += w;
      for (int r = int(Rnd(uint64_t(sum))); r >= mix.kinds[k]; k++) r -= mix.kinds[k];
      i.op = all_ops[k][Rnd(all_ops[k].size())];
      if (HasKonst(i.op)) {
        i.use_konst = true;
        i.src[1] = 0;
        if (i.op == kAes64ks1i) i.konst = (i.konst & ~15ULL) | Rnd(11);
      }
      i.want = Eval(i.op, regs[i.src[0]].value, i.use_konst ? i.konst & 15 : regs[i.src[1]].value);
    } else {
      i.unit = Percent(unsigned(mix.load)) ? 3 : 0;
      i.op = int(Rnd(128));
      i.want = Value();
      i.bet = Rnd(2);
    }
    if (i.unit == 0 || Percent(95)) {
      i.dst = next_x;
      next_x = 1 + next_x % 63;
      Reg& r = regs[i.dst];
      r = Reg{};
      r.value = i.want;
      r.bank = i.unit == 0 ? int(Rnd(2)) : kLoadBank;
      r.alu = kNotYet;
      if (i.unit == 2) r.kind = KindOf(i.op);
      if (i.unit == 0) {
        do r.spot = int(Rnd(6)) + 6 * r.bank; while (*spots >> r.spot & 1);
        *spots |= 1u << r.spot;
        i.gone = now + 2 + long(Rnd(uint64_t(mix.delay)));
        r.won = Rnd(2);
        r.alu = i.gone - r.won;
      }
    }
    return i;
  }

  // ---- The rules ----
  bool Free(Kind k) const {
    if (k == kMul) return !vec.busy && clmul_start != now - 3;
    if (k == kDiv) return div_free <= now;
    return clmul_start < now - 4;
  }
  void Start() {
    bool older = false, blocked = false;
    for (Inst& i : window) {
      if (i.unit != 2 || i.start != kNotYet || i.entered >= now) continue;
      if (Usable(i.src[0], now) && Usable(i.src[1], now)) {
        const Kind k = KindOf(i.op);
        if (Free(k)) {
          i.start = now;
          starts = &i;
          passed += older;
          busy_unit += blocked;
          started[k]++;
          ops[i.op]++;
          for (int s : i.src) {
            const Reg& r = regs[s];
            early_users += r.bet == now - 1;
            late_users += r.sure == now - 1;
            alu_users += r.alu == now - 1;
            won_users += r.alu == now - 1 && r.won;
            if (r.kind < kKinds) shortest[r.kind] = std::min(shortest[r.kind], now - r.start);
          }
          if (i.dst) regs[i.dst].start = now;
          if (k == kClmul) clmul_start = now;
          if (k == kDiv) {
            div_free = kNotYet;
            i.done = now + 2 + DivCycles(i.op, regs[i.src[0]].value, regs[i.src[1]].value);
          }
          return;
        }
        blocked = true;
        no_slot += k == kMul && clmul_start == now - 3;
        vector_waits += k == kMul && vec.busy;
      }
      older = true;
    }
  }
  void Book(Inst* i) {
    i->book = now;
    if (!i->dst) return;
    if (i->bet && i->unit == 2) regs[i->dst].bet = now + 2;  // that of a load may be lost
    regs[i->dst].sure = now + 4;
  }
  void BookOne() {
    Inst* late = nullptr;            // a divide that has no slot yet
    Inst* fixed = nullptr;
    for (Inst& i : window) {
      if (i.unit != 2 || i.book != kNotYet) continue;
      const Kind k = KindOf(i.op);
      if ((k == kMul || k == kShort) && i.start == now - 1) fixed = &i;
      if (k == kClmul && i.start == now - 4) fixed = &i;
      if (k == kDiv && i.done <= now) late = &i;
    }
    if (fixed && late) div_waits++;
    if (Inst* i = fixed ? fixed : late) {
      Book(i);
      if (i == late) div_free = now + 2;
      booked = true;
      last_book = *i;
      return;
    }
    // The slot is free for a load or for the head.
    for (Inst& i : window)
      if (i.unit == 3 && i.book == kNotYet && i.entered < now && Rnd(2)) return Book(&i);
  }

  // ---- One cycle ----
  void Cycle() {
    cycle = uint64_t(++now);
    Compare();
    starts = nullptr;
    booked = false;
    Start();
    paused = starts;
    BookOne();
    flushed = flush;
    if (flush) RemoveAll();
    while (!window.empty()) {        // retire
      const Inst& i = window.front();
      if (now < (i.unit == 0 ? i.gone + 4 : i.book == kNotYet ? kNotYet : i.book + 6)) break;
      window.pop_front();
    }
    Drive();
    Clock(dut);
  }
  void Compare() {
    // Of the last cycle.
    if (!flushed) {
      Check("pause", 0, dut->pause_o, paused);
      Check("booked", 0, dut->book_valid_o, booked);
      if (booked) {
        Check("booked place", 0, dut->book_rob_o, uint64_t(last_book.rob));
        Check("booked register", 0, dut->book_tag_o, uint64_t(last_book.dst));
        Check("booked bank", 0, uint64_t(dut->book_fp_o) << 2 | dut->book_bank_o, kLoadBank);
      }
    }
    // Of this one.
    Check("go", 0, dut->go_valid_o, starts != nullptr);
    if (starts) {
      Check("go place", 0, dut->go_rob_o, uint64_t(starts->rob));
      Check("go op", 0, dut->go_op_o, uint64_t(starts->op));
      Check("go dst", 0, dut->go_dst_o, uint64_t(starts->dst));
      for (int s = 0; s < 2; s++) {
        Check("go register", s, Get(dut->go_tag_o, 6 * s, 6), uint64_t(starts->src[s]));
        if (starts->src[s])
          Check("go bank", s, Get(dut->go_bank_o, 2 * s, 2), uint64_t(regs[starts->src[s]].bank));
      }
    }
    for (const Inst& i : window)
      if (i.unit == 2 && i.book == now - 4) Check("result", i.op, dut->result_o, i.want);
    if (vec_2.req) {
      const __int128 a = vec_2.sign == 3 ? __int128(vec_2.a) : __int128(int64_t(vec_2.a));
      const __int128 b = vec_2.sign == 1 ? __int128(int64_t(vec_2.b)) : __int128(vec_2.b);
      const __int128 p = a * b;
      Check("vector product, low half", 0, Get(dut->vec_prod_o, 0, 64), uint64_t(p));
      Check("vector product, high half", 0, Get(dut->vec_prod_o, 64, 64), uint64_t(p >> 64));
      products++;
    }
  }
  void RemoveAll() {
    flushes++;
    for (const Inst& i : window) {
      const bool runs = i.unit == 2 && i.start < now && i.book == kNotYet;
      flushed_div += runs && KindOf(i.op) == kDiv;
      flushed_clmul += runs && KindOf(i.op) == kClmul;
      flushed_queue += i.unit == 2 && i.start >= now;
      if (i.dst) {
        regs[i.dst] = Reg{};
        regs[i.dst].value = Value();
      }
    }
    // The next ones get the same places and registers.
    if (!window.empty()) {
      next_rob = window.front().rob;
      next_x = window.front().x_before;
    }
    window.clear();
    starts = nullptr;
    clmul_start = div_free = kNever;
  }

  // ---- The inputs of the next cycle ----
  void Drive() {
    const long next = now + 1;
    flush = Rnd(1000) < uint64_t(flushed && mix.flush ? 300 : mix.flush);
    twice_flushed += flush && flushed;
    dut->flush_i = flush;

    uint32_t gone = 0, won = 0, spots = 0;
    dut->bet_i = Percent(20);        // f registers: nobody here waits for them
    dut->bet_won_i = Rnd(2);
    dut->bet_fp_i = 1;
    dut->bet_tag_i = CData(Rnd(64));
    dut->sure_i = m2;
    dut->sure_fp_i = m2_fp;
    dut->sure_tag_i = CData(m2_tag);
    m2 = m2_fp = Percent(20);
    m2_tag = int(Rnd(64));
    for (const Inst& i : window) {
      if (i.unit == 0 && i.gone == next) gone |= 1u << regs[i.dst].spot;
      if (i.unit == 0 && i.gone == next && regs[i.dst].won) won |= 1u << regs[i.dst].spot;
      // A load passes M2 without its data, some of them after a bet.
      if (i.unit == 3 && i.dst && i.book == kNotYet && !m2 && Percent(20)) {
        m2_tag = i.dst;
        empty_m2++;
        if (!dut->bet_i && Rnd(2)) {
          dut->bet_i = 1;
          dut->bet_won_i = dut->bet_fp_i = 0;
          dut->bet_tag_i = CData(i.dst);
          lost_bets++;
        }
      }
      if (i.unit == 0 && i.gone >= next) spots |= 1u << regs[i.dst].spot;
      if (i.dst && i.unit != 0 && i.bet && i.book == next - 2) {
        dut->bet_i = 1;
        dut->bet_won_i = i.unit == 2;
        dut->bet_fp_i = 0;
        dut->bet_tag_i = CData(i.dst);
      }
      if (i.dst && i.unit != 0 && i.book == next - 4) {
        m2 = true;
        m2_fp = false;
        m2_tag = i.dst;
      }
    }
    dut->m2_fp_i = m2_fp;
    dut->m2_tag_i = CData(m2_tag);
    dut->gone_i = SData(gone);
    dut->won_i = SData(won);
    m2 = m2 && !flush;               // what is in M2 then is never announced

    // X: what the instruction in G has asked for.
    for (int s = 0; s < 2; s++)
      Put(dut->opnd_i, 64 * s, 64, starts_g() ? regs[Get(dut->go_tag_o, 6 * s, 6)].value : rng());

    // The vector unit: from the third cycle on it may multiply.
    vec_2 = vec_1;
    vec_1 = vec;
    if (vec_left == 0 && Rnd(1000) < uint64_t(mix.vector)) {
      vec_left = 1 + int(Rnd(40));
      vec_since = next;
    }
    vec.busy = vec_left > 0;
    vec_left -= vec.busy;
    vec.req = vec.busy && next >= vec_since + 2 && Percent(70);
    vec.sign = 1 + int(Rnd(3));
    vec.a = Value();
    vec.b = Value();
    dut->vec_busy_i = vec.busy;
    dut->vec_req_i = vec.req;
    dut->vec_sgn_i = CData(vec.sign);
    dut->vec_a_i = vec.a;
    dut->vec_b_i = vec.b;

    DriveGroup(spots);
  }
  bool starts_g() const { return dut->go_valid_o; }
  void DriveGroup(uint32_t spots) {
    std::vector<Inst> group;
    if (!flush && Percent(unsigned(mix.busy))) {
      int room = kPlaces;
      for (const Inst& i : window) room -= i.unit == 2 && i.start == kNotYet;
      for (int l = 0; l < kLanes; l++) {
        no_room += room == 0;
        if (room == 0 || window.size() + group.size() >= kWindow || __builtin_popcount(spots & 63) > 5 ||
            __builtin_popcount(spots >> 6) > 5)
          break;
        group.push_back(Make(&spots));
        room -= group.back().unit == 2;
        if (Percent(20)) break;
      }
      both += group.size() == 2 && group[0].unit == 2 && group[1].unit == 2;
    }
    for (int l = 0; l < kLanes; l++) {
      // In the cycle of a flush anything may come, and it does not count.
      const bool valid = l < int(group.size());
      const Inst i = valid ? group[size_t(l)] : Inst();
      Put(dut->in_valid_i, l, 1, valid || (flush && Rnd(2)));
      Put(dut->in_unit_i, 3 * l, 3, valid ? uint64_t(i.unit) : 2);
      Put(dut->in_rob_i, 6 * l, 6, valid ? uint64_t(i.rob) : Rnd(64));
      Put(dut->in_op_i, 7 * l, 7, valid ? uint64_t(i.op) : Rnd(128));
      Put(dut->in_use_konst_i, l, 1, i.use_konst);
      Put(dut->in_konst_i, 64 * l, 64, i.konst);
      Put(dut->in_writes_i, l, 1, i.dst != 0);
      Put(dut->in_dst_i, 6 * l, 6, i.dst ? uint64_t(i.dst) : Rnd(64));
      for (int s = 0; s < 2; s++) {
        const int at = 2 * l + s, r = i.src[s];
        // What is there for good from the next cycle on does not have to be waited for.
        const bool alu = r && regs[r].alu != kNotYet && regs[r].alu + regs[r].won > now + 1;
        const bool load = r && regs[r].alu == kNotYet && regs[r].sure + 1 > now + 1;
        Put(dut->in_used_i, at, 1, r != 0);
        Put(dut->in_tag_i, 6 * at, 6, r ? uint64_t(r) : Rnd(64));
        Put(dut->in_bank_i, 2 * at, 2, r ? uint64_t(regs[r].bank) : Rnd(3));
        Put(dut->in_place_i, 12 * at, 12, alu ? 1u << regs[r].spot : 0);
        Put(dut->in_load_i, at, 1, load);
      }
    }
    for (const Inst& i : group) window.push_back(i);
  }
};

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  Vslop_ooo_slow_top* dut = new Vslop_ooo_slow_top{&context};
  if (gold::check_tables()) return 1;
  const Mix mixes[] = {
      // busy slow   mul div clmul short  waits delay load flush vector
      {90, 60, {4, 1, 1, 4}, 30, 4, 40, 10, 5},      // everything
      {100, 100, {1, 0, 0, 0}, 0, 1, 0, 0, 0},       // a multiply every cycle
      {100, 100, {1, 0, 0, 1}, 90, 1, 0, 2, 0},      // chains
      {100, 90, {1, 0, 1, 1}, 40, 2, 20, 5, 0},      // the carry-less multiply takes slots
      {100, 95, {6, 2, 1, 2}, 10, 2, 20, 5, 0},      // a divide waits for a slot
      {100, 80, {1, 3, 1, 1}, 30, 3, 30, 60, 0},     // removed while it runs
      {100, 60, {1, 1, 1, 1}, 40, 2, 30, 250, 10},   // a flush every few cycles
      {90, 60, {5, 1, 1, 1}, 30, 8, 40, 5, 40},      // the vector unit multiplies often
      {50, 40, {1, 1, 1, 1}, 60, 12, 60, 10, 5},     // operands come late
  };
  for (const Mix& mix : mixes) {
    World world(dut, mix);
    dut->rst_ni = 0;
    dut->flush_i = dut->in_valid_i = dut->vec_busy_i = dut->vec_req_i = 0;
    Clock(dut);
    Clock(dut);
    dut->rst_ni = 1;
    for (int i = 0; i < 40000; i++) world.Cycle();
  }
  Happened("multiplies", started[kMul]);
  Happened("divides", started[kDiv]);
  Happened("carry-less multiplies", started[kClmul]);
  Happened("others of the crypto unit", started[kShort]);
  int kinds = 0;
  for (long n : ops) kinds += n > 0;
  Check("different operations", 0, uint64_t(kinds), 9 + 8 - 3 - 1 + 26);
  Check("cycles until a user of a multiply starts", 0, uint64_t(shortest[kMul]), 4);
  Check("the same for AES, SHA, ...", 0, uint64_t(shortest[kShort]), 4);
  Check("the same for a carry-less multiply", 0, uint64_t(shortest[kClmul]), 7);
  Check("the same for the fastest divide", 0, uint64_t(shortest[kDiv]), 6);
  Happened("operands from the bypass, one cycle after the bet", early_users);
  Happened("bets of loads that were lost", lost_bets);
  Happened("times a load was in M2 without its data", empty_m2);
  Happened("operands in the first cycle after the load pipe had them", late_users);
  Happened("operands in the first cycle after an ALU started", alu_users);
  Happened("operands in the cycle in which an ALU had won its bet", won_users);
  Happened("times a younger one passed an older one", passed);
  Happened("times because the unit of the older one was busy", busy_unit);
  Happened("times a multiply waited, because a carry-less one takes its slot", no_slot);
  Happened("times a divide waited for a free slot", div_waits);
  Happened("times two came at once", both);
  Happened("times the queue was full", no_room);
  Happened("flushes", flushes);
  Happened("times two flushes in a row", twice_flushed);
  Happened("instructions removed from the queue", flushed_queue);
  Happened("divides removed while they ran", flushed_div);
  Happened("carry-less multiplies removed while they ran", flushed_clmul);
  Happened("times a multiply waited for the vector unit", vector_waits);
  Happened("products for the vector unit", products);
  return Finish(dut, "slow units");
}
