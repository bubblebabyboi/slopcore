// Testbench of registers, ALUs and branches (rtl/ooo/slop_ooo_exec.sv).
//
// It plays everybody around the block: rename gives out registers, the queues
// start what has its operands, mostly in the first cycle in which that is
// possible, and a load pipe announces results and delivers them. The reference
// is a plain array of values: an instruction is computed when it starts, and
// its operands and its result must come out of the block on time.
//
// Cycle t is the one in which an instruction reads its registers (G):
//   result of an ALU       started in t, used from t + 1 on
//   result of the load pipe  in M2 in t. Used in t if it was announced two
//                          cycles before, not in t + 1, and from t + 2 on
// A flush in t removes what started in t and t - 1, and the results of the
// load pipe that have not been in M2 before t - 1.
//
// Some announced results do not come (m2_ok_i). Who has started on one has
// lost: the block must say so in t, and nothing else may ever be seen of it.
// Its own result does not come either, so who starts on that in t + 1 or t + 2
// has lost, too. Then somebody else may write these registers.
#include <algorithm>
#include <deque>
#include <set>
#include <vector>

#include "Vslop_ooo_exec_top.h"
#include "ooo_tb.h"

// The sizes in slop_ooo_pkg.sv.
constexpr int kLanes = 2, kRegs = 64, kTag = 6, kBank = 2, kRob = 32, kPlace = 5, kBranch = 4;
constexpr int kOpBits = 7;
constexpr int kLoad = kLanes;                    // the bank of the load pipe
constexpr int kSlow = 2 * kLanes, kAddr = kSlow + 2, kData = kSlow + 3, kHead = kSlow + 4;
constexpr int kPorts = kHead + 3;                // operands: lanes, slow units, address, data, head

// The order of op_e in slop_ooo_pkg.sv.
enum Op {
  ADD, SUB, ADDW, SUBW, ADD_UW, SH1ADD, SH2ADD, SH3ADD, SH1ADD_UW, SH2ADD_UW, SH3ADD_UW, SLT,
  SLTU, MIN, MINU, MAX, MAXU, AND, OR, XOR, ANDN, ORN, XNOR, COPY_B, SLL, SRL, SRA, ROL, ROR,
  SLL_UW, BEXT, SLLW, SRLW, SRAW, ROLW, RORW, BSET, BCLR, BINV, SEXT_B, SEXT_H, ORC_B, REV8,
  BREV8, CZERO_EQZ, CZERO_NEZ, PACK, PACKH, PACKW, kOps
};

// What the instruction set says.
static uint64_t Golden(int op, uint64_t a, uint64_t b) {
  const int64_t sa = int64_t(a), sb = int64_t(b);
  const uint32_t aw = uint32_t(a), bw = uint32_t(b);
  const int s = int(b & 63), sw = int(b & 31);
  auto word = [](uint32_t v) { return uint64_t(int64_t(int32_t(v))); };
  uint64_t r = 0;
  switch (op) {
    case ADD: return a + b;
    case SUB: return a - b;
    case ADDW: return word(aw + bw);
    case SUBW: return word(aw - bw);
    case ADD_UW: return uint64_t(aw) + b;
    case SH1ADD: return a * 2 + b;
    case SH2ADD: return a * 4 + b;
    case SH3ADD: return a * 8 + b;
    case SH1ADD_UW: return uint64_t(aw) * 2 + b;
    case SH2ADD_UW: return uint64_t(aw) * 4 + b;
    case SH3ADD_UW: return uint64_t(aw) * 8 + b;
    case SLT: return sa < sb;
    case SLTU: return a < b;
    case MIN: return sa < sb ? a : b;
    case MINU: return a < b ? a : b;
    case MAX: return sa > sb ? a : b;
    case MAXU: return a > b ? a : b;
    case AND: return a & b;
    case OR: return a | b;
    case XOR: return a ^ b;
    case ANDN: return a & ~b;
    case ORN: return a | ~b;
    case XNOR: return ~(a ^ b);
    case COPY_B: return b;
    case SLL: return a << s;
    case SRL: return a >> s;
    case SRA: return uint64_t(sa >> s);
    case ROL: return s ? a << s | a >> (64 - s) : a;
    case ROR: return s ? a >> s | a << (64 - s) : a;
    case SLL_UW: return uint64_t(aw) << s;
    case BEXT: return a >> s & 1;
    case SLLW: return word(aw << sw);
    case SRLW: return word(aw >> sw);
    case SRAW: return word(uint32_t(int32_t(aw) >> sw));
    case ROLW: return word(sw ? aw << sw | aw >> (32 - sw) : aw);
    case RORW: return word(sw ? aw >> sw | aw << (32 - sw) : aw);
    case BSET: return a | uint64_t(1) << s;
    case BCLR: return a & ~(uint64_t(1) << s);
    case BINV: return a ^ uint64_t(1) << s;
    case SEXT_B: return uint64_t(int64_t(int8_t(a)));
    case SEXT_H: return uint64_t(int64_t(int16_t(a)));
    case ORC_B:
      for (int i = 0; i < 64; i += 8) r |= (a >> i & 255) ? uint64_t(255) << i : 0;
      return r;
    case REV8:
      for (int i = 0; i < 64; i += 8) r |= (a >> i & 255) << (56 - i);
      return r;
    case BREV8:
      for (int i = 0; i < 64; i++) r |= (a >> i & 1) << (i ^ 7);
      return r;
    case CZERO_EQZ: return b == 0 ? 0 : a;
    case CZERO_NEZ: return b != 0 ? 0 : a;
    case PACK: return b << 32 | aw;
    case PACKH: return (b & 255) << 8 | (a & 255);
    case PACKW: return word(bw << 16 | (aw & 0xffff));
    default: std::abort();
  }
}

static bool Taken(int funct3, uint64_t a, uint64_t b) {
  switch (funct3) {
    case 0: return a == b;
    case 1: return a != b;
    case 4: return int64_t(a) < int64_t(b);
    case 5: return int64_t(a) >= int64_t(b);
    case 6: return a < b;
    default: return a >= b;
  }
}

// ---- Registers. x: 0 to 63, f: 64 to 127 ----
enum State { FREE, GIVEN, WRITTEN };             // FREE: nobody knows what is in it
struct Reg {
  State state = FREE;
  uint64_t value = 0;
  int bank = 0;
  uint64_t made = 0;                             // cycle of its instruction, or in M2
  bool announced = false;
  bool comes = true;                             // no: a lost bet, then it is given again
};
static Reg regs[2 * kRegs];
static std::vector<int> given;                   // given out, and nobody has started to write them
static std::vector<int> recent;                  // the newest results

static bool Usable(int r, uint64_t now) {
  const Reg& x = regs[r];
  if (r == 0) return true;
  if (x.state != WRITTEN) return false;
  if (x.bank != kLoad) return now > x.made;      // a lost one is GIVEN again before t + 3
  return now == x.made ? x.announced : now > x.made + 1;
}
static uint64_t Value() {
  static const uint64_t edges[] = {0, 1, ~0ULL, 1ULL << 63, ~0ULL >> 1, 1ULL << 31, 1ULL << 32,
      0xFFFFFFFFULL, 0x7FFFFFFFULL, 0xFFFFFFFF80000000ULL, 63, 64, 31, 32, 0x80, 0x8000};
  // One like another, or nearly: for comparisons.
  const uint64_t other = recent.empty() ? 0 : regs[recent[Rnd(recent.size())]].value;
  switch (Rnd(6)) {
    case 0: case 1: return edges[Rnd(sizeof edges / sizeof *edges)];
    case 2: return rng() >> Rnd(64);
    case 3: return other;
    case 4: return other ^ uint64_t(1) << Rnd(64);
    default: return rng();
  }
}

// ---- What starts ----
struct Insn {
  bool valid = false, branch = false, jalr = false, both = false, use_konst = false, guess = false;
  int op = 0, dst = 0, number = 0;
  uint64_t age = 0;                              // its place in program order
  uint64_t konst = 0, offset = 0, target = 0;
  bool taken = false, wrong = false, redirect = false;  // expected
  uint64_t result = 0, pc = 0;
  bool came = true;                              // has all its operands
};
struct Cycle {
  bool dead = false;                             // removed by a flush
  bool head = false;                             // the head reads, so there is no address and no store data
  Insn lane[kLanes];
  bool reads[kPorts] = {};
  int src[kPorts] = {};
  uint64_t value[kPorts] = {};
  bool bet[kPorts] = {}, came[kPorts] = {};      // came: the operand is there. Without one: true
};
struct Slot {                                    // of the load pipe
  int reg = -1;                                  // 0: nobody wants the result
  uint64_t value = 0;
  bool announced = false, hit = true;            // hit: it comes
};
static Vslop_ooo_exec_top* dut;
static uint64_t now = 100;
static std::deque<Cycle> past;                   // [0]: this cycle, [1]: the one before
static Slot slots[4];                            // in M2: [2] in two cycles, [0] now, [3] one ago
static uint64_t oldest = 1000, wrong_age = 0;    // 0: no wrong guess known
static std::set<uint64_t> branches;              // their places
struct Mix { unsigned busy, late, flush; };      // percent

// How often: an operand came from [the bus of a bank, its RAM in the first
// possible cycle, later], for x and f registers
static long ways[kPorts][2][kLanes + 1][3], zeros[kPorts], konsts[kLanes], ops[kOps];
static long lost_lanes[kLanes], lost_mem, lost_data, lost_chain, lost_late, lost_wrong, won_m2, won_alu;
static long takeovers, ignored, jalr_right, jalr_near, flushed_branch, all_write;

static int Take(std::vector<int>* from, size_t i) {
  const int r = (*from)[i];
  from->erase(from->begin() + long(i));
  return r;
}
// A register that waits for somebody to write it, or 0.
static int NewResult(bool fp) {
  std::vector<size_t> fits;
  for (size_t i = 0; i < given.size(); i++) if ((given[i] >= kRegs) == fp) fits.push_back(i);
  return fits.empty() ? 0 : Take(&given, fits[Rnd(fits.size())]);
}

static void Read(Cycle* c, int port, bool fp, const Mix& mix) {
  // Slow units and the head never start on a bet that may be lost.
  auto usable = [&](int r) {
    return Usable(r, now) && (regs[r].comes || port < kSlow || port == kAddr || port == kData);
  };
  int r = 0;
  if (!fp && Percent(5)) r = 0;
  else if (!Percent(mix.late)) {                 // the newest that fits
    for (size_t k = recent.size(); k-- > 0 && !r;)
      if ((recent[k] >= kRegs) == fp && usable(recent[k]) && Percent(70)) r = recent[k];
  }
  for (int i = 0; i < 30 && !r; i++) {
    const int any = int(fp ? kRegs + Rnd(kRegs) : 1 + Rnd(kRegs - 1));
    if (usable(any)) r = any;
  }
  if (fp && !r) return;
  c->reads[port] = true;
  c->src[port] = r;
  c->value[port] = r ? regs[r].value : 0;
  c->came[port] = true;
  if (!r) {
    zeros[port]++;
    return;
  }
  const uint64_t age = now - regs[r].made, first = regs[r].bank == kLoad ? 0 : 1;
  c->came[port] = regs[r].comes;
  if (!regs[r].comes) {
    c->bet[port] = true;
    (first ? age == 1 ? lost_chain : lost_late : port == kAddr ? lost_mem : port == kData ? lost_data
                                                               : lost_lanes[port / 2])++;
    return;
  }
  // Made in this cycle: the one who made it may have bet, too, or nobody has.
  if (age == first) {
    c->bet[port] = Rnd(2);
    (first ? won_alu : won_m2) += c->bet[port];
  }
  ways[port][fp][regs[r].bank][age == first ? 0 : age == 2 ? 1 : 2]++;
}

static void Start(Cycle* c, int l, const Mix& mix) {
  Insn& x = c->lane[l];
  x.valid = true;
  do x.age = oldest + Rnd(kRob); while (branches.count(x.age));
  const uint64_t kind = l == 0 ? Rnd(100) : 99;
  Read(c, 2 * l, false, mix);
  const uint64_t a = c->value[2 * l];
  x.offset = Rnd(1 << 12);
  x.number = int(Rnd(1 << kBranch));
  x.guess = Percent(50);
  x.target = rng();
  if (kind < 25) {
    static const int conditions[] = {0, 1, 4, 5, 6, 7};
    x.branch = true;
    x.op = conditions[Rnd(6)];
    Read(c, 1, false, mix);
    x.taken = Taken(x.op, a, c->value[1]);
    x.wrong = x.taken != x.guess;
    x.pc = x.target;
  } else if (kind < 40) {
    x.jalr = x.use_konst = x.taken = true;
    x.op = int(Rnd(1 << kOpBits));               // does not count
    x.konst = x.result = rng();                  // the address behind it
    x.pc = (a + x.offset - (x.offset >> 11 << 12)) & ~uint64_t(1);
    x.target = Percent(50) ? x.pc
               : Percent(80) ? x.pc ^ uint64_t(2) << Rnd(63) : x.pc + 2 - 4 * Rnd(2);
    x.wrong = x.target != x.pc;
    (x.wrong ? jalr_near : jalr_right)++;
  } else {
    x.op = int(Rnd(kOps));
    x.both = Percent(10);
    x.use_konst = Percent(25);
    x.konst = Value();
    if (!x.use_konst) Read(c, 2 * l + 1, false, mix);
    else konsts[l]++;
    x.result = Golden(x.op, a, x.use_konst ? x.konst : c->value[2 * l + 1]);
    ops[x.op]++;
  }
  x.came = c->came[2 * l] && (x.use_konst || c->came[2 * l + 1]);
  if (!x.came) {                                 // it would have been a wrong branch, and is none
    lost_wrong += x.wrong;
    x.wrong = false;
  }
  if ((x.branch || x.jalr) && x.came) branches.insert(x.age);
  if (!x.branch && Percent(95)) x.dst = NewResult(false);
}

// Everything around the block for one cycle, then the clock, then the checks.
static void Step(const Mix& mix) {
  past.emplace_front();
  Cycle& c = past.front();
  if (past.size() < 3) past.resize(3);
  const bool flush = Percent(mix.flush) || (wrong_age && oldest == wrong_age && Percent(20));

  // Load pipe: something new, two cycles before M2.
  slots[3] = slots[0];
  slots[0] = slots[1];
  slots[1] = slots[2];
  slots[2] = Slot();
  // What did not come may be written by somebody else from now on.
  auto give_again = [&](int r) {
    regs[r].state = GIVEN;
    given.push_back(r);
    recent.erase(std::remove(recent.begin(), recent.end(), r), recent.end());
  };
  if (!slots[3].hit) {
    if (slots[3].reg > 0) give_again(slots[3].reg);
    slots[3] = Slot();
  }
  if (Percent(mix.busy)) {
    const bool announced = Percent(60);
    const Slot& s = slots[2] = {NewResult(Percent(35)), Value(), announced, !announced || Percent(70)};
    if (s.reg) regs[s.reg] = {WRITTEN, s.value, kLoad, now + 2, s.announced, s.hit};
  }
  if (slots[0].reg > 0) recent.push_back(slots[0].reg);

  // Queues, slow units, head.
  const bool slow = Percent(15), head = Percent(15);
  c.head = head;
  if (slow) for (int s = 0; s < 2; s++) Read(&c, kSlow + s, false, mix);
  if (head) {
    Read(&c, kHead, Percent(50), mix);
    Read(&c, kHead + 1, Percent(50), mix);
    if (Percent(50)) Read(&c, kHead + 2, true, mix);
  }
  if (!head && Percent(mix.busy)) Read(&c, kAddr, false, mix);
  if (!head && Percent(mix.busy)) Read(&c, kData, Percent(40), mix);
  for (int l = 0; l < kLanes; l++)
    if (Percent(mix.busy) && branches.size() < kRob && !(slow && l == kLanes - 1))
      Start(&c, l, mix);

  // ---- Inputs ----
  dut->flush_i = flush;
  for (int l = 0; l < kLanes; l++) {
    const Insn& x = c.lane[l];
    Put(dut->alu_valid_i, l, 1, x.valid);
    Put(dut->alu_rob_i, l * (kPlace + 1), kPlace + 1,
        x.valid ? (x.age / kRob % 2) << kPlace | x.age % kRob : rng());
    Put(dut->alu_branch_i, l, 1, x.valid ? x.branch || x.jalr : Rnd(2));
    Put(dut->alu_both_i, l, 1, x.valid ? x.both : Rnd(2));
    Put(dut->alu_jalr_i, l, 1, x.branch || x.jalr ? x.jalr : Rnd(2));
    Put(dut->alu_op_i, l * kOpBits, kOpBits, x.valid ? uint64_t(x.op) : rng());
    Put(dut->alu_dst_i, l * kTag, kTag, x.valid ? uint64_t(x.dst) : rng());
    Put(dut->alu_use_konst_i, l, 1, x.valid ? x.use_konst : Rnd(2));
    Put(dut->alu_konst_i, l * 64, 64, x.use_konst ? x.konst : rng());
  }
  dut->offset_i = uint16_t(c.lane[0].offset);
  dut->target_i = c.lane[0].target;
  dut->guess_i = c.lane[0].guess;
  dut->branch_i = uint8_t(c.lane[0].number);
  dut->slow_valid_i = c.reads[kSlow];
  dut->mem_valid_i = c.reads[kAddr];
  dut->data_valid_i = c.reads[kData];
  dut->head_valid_i = head;
  for (int p = 0; p < kPorts; p++) {
    // The third one of the head, or one that did not find a register: none.
    const bool none = !c.reads[p] && head && p >= kHead;
    const uint64_t r = c.reads[p] ? uint64_t(c.src[p]) : none ? 0 : Rnd(2 * kRegs);
    const bool lane = p < kAddr;
    Put(dut->src_fp_i, p, 1, lane ? 0 : r / kRegs);
    Put(dut->src_tag_i, p * kTag, kTag, r % kRegs);
    Put(dut->src_bank_i, p * kBank, kBank, r / kRegs && !lane ? kLoad : regs[r % kRegs].bank);
    const bool goes = p < kSlow ? c.lane[p / 2].valid : c.reads[p];
    Put(dut->src_bet_i, p, 1, goes ? c.bet[p] : Rnd(2));
  }
  dut->bet_i = slots[2].announced;
  dut->bet_fp_i = slots[2].reg >= 0 ? slots[2].reg >= kRegs : Rnd(2);
  dut->bet_tag_i = uint8_t(slots[2].reg >= 0 ? slots[2].reg % kRegs : Rnd(kRegs));
  dut->m2_data_i = slots[0].reg >= 0 && slots[0].hit ? slots[0].value : rng();
  dut->m2_ok_i = slots[0].reg >= 0 ? slots[0].hit : Rnd(2);
  dut->load_valid_i = slots[3].reg >= 0;
  dut->load_fp_i = slots[3].reg >= 0 ? slots[3].reg >= kRegs : Rnd(2);
  dut->load_tag_i = uint8_t(slots[3].reg >= 0 ? slots[3].reg % kRegs : Rnd(kRegs));
  dut->load_data_i = slots[3].reg >= 0 ? slots[3].value : rng();
  // Rename: new registers for instructions to come. What was in them is gone.
  std::vector<int> fresh;
  auto free = [&](int r) {
    const Reg& x = regs[r];
    return !std::count(fresh.begin(), fresh.end(), r) &&
           (x.state == FREE || (x.state == WRITTEN && now > x.made + 4));
  };
  for (int l = 0; l < kLanes; l++) {
    int r = 0;
    for (int i = 0; i < 10 && !r; i++) {
      const int any = int(Percent(75) ? 1 + Rnd(kRegs - 1) : kRegs + Rnd(kRegs));
      if (given.size() + fresh.size() < 24 && free(any)) r = any;
    }
    if (r) fresh.push_back(r);
    Put(dut->new_valid_i, l, 1, r != 0);
    Put(dut->new_fp_i, l, 1, uint64_t(r / kRegs));
    Put(dut->new_tag_i, l * kTag, kTag, uint64_t(r % kRegs));
  }
  Clock(dut);

  // ---- The reference ----
  int writes = slots[3].reg > 0;
  if (!past[2].dead)
    for (const Insn& x : past[2].lane)
      if (x.dst && !x.came) give_again(x.dst);
  for (int l = 0; l < kLanes; l++)
    if (const int r = c.lane[l].dst) {
      regs[r] = {WRITTEN, c.lane[l].result, l, now, true, c.lane[l].came};
      recent.push_back(r);
      writes += !past[1].dead && past[1].lane[l].dst && past[1].lane[l].came;
    }
  all_write += writes == kLanes + 1;
  for (int r : fresh) {
    regs[r].state = GIVEN;
    recent.erase(std::remove(recent.begin(), recent.end(), r), recent.end());
  }
  given.insert(given.end(), fresh.begin(), fresh.end());
  Insn& b = past[1].lane[0];                     // it is in X
  if (flush) {
    flushed_branch += !past[1].dead && (b.branch || b.jalr) && b.wrong;
    for (int i = 0; i < 2; i++) {
      for (const Insn& x : past[size_t(i)].lane)
        if (x.dst && !past[size_t(i)].dead) regs[x.dst].state = FREE;
      past[size_t(i)].dead = true;
    }
    for (Slot& s : slots) {
      if (s.reg > 0) regs[s.reg].state = FREE;
      s = Slot();
    }
    for (int r : given) regs[r].state = FREE;
    given.clear();
    recent.erase(std::remove_if(recent.begin(), recent.end(),
                                [](int r) { return regs[r].state == FREE; }), recent.end());
    wrong_age = 0;
    branches.clear();
    oldest += Rnd(kRob);
  } else {
    if (!past[1].dead && b.wrong) {
      b.redirect = !wrong_age || b.age < wrong_age;
      (b.redirect ? takeovers : ignored) += wrong_age != 0;
      if (b.redirect) wrong_age = b.age;
    }
    // The oldest ones leave, but not past a branch that has not reported or was wrong.
    uint64_t next = oldest + Rnd(3);
    if (wrong_age) next = std::min(next, wrong_age);
    for (int i = 0; i < 2; i++)
      for (const Insn& x : past[size_t(i)].lane) if (x.valid && x.came) next = std::min(next, x.age);
    oldest = std::max(oldest, next);
    branches.erase(branches.begin(), branches.lower_bound(oldest));
  }
  if (recent.size() > 16) recent.erase(recent.begin(), recent.end() - 16);

  // ---- The block ----
  const Cycle& ran = past[1];                    // in X now, if nothing removed it
  if (!ran.dead) {
    for (int l = 0; l < kLanes; l++)
      if (ran.lane[l].valid) Check("has its operands", l, Get(dut->came_o, l, 1), ran.lane[l].came);
    if (ran.reads[kAddr] && !ran.head) Check("has its address", 0, Get(dut->came_o, kLanes, 1), ran.came[kAddr]);
    if (ran.reads[kData] && !ran.head) Check("has its data", 0, Get(dut->came_o, kLanes + 1, 1), ran.came[kData]);
    for (int s = 0; s < 2; s++)
      if (ran.reads[kSlow + s])
        Check("operand of a slow unit", s, Get(dut->slow_opnd_o, s * 64, 64),
              ran.value[kSlow + s]);
    if (ran.reads[kAddr] && ran.came[kAddr]) Check("address", 0, Get(dut->opnd_o, 0, 64), ran.value[kAddr]);
    if (ran.reads[kData] && ran.came[kData]) Check("store data", 0, Get(dut->opnd_o, 64, 64), ran.value[kData]);
    for (int s = 0; s < 3; s++)
      if (ran.reads[kHead + s])
        Check("operand of the head", s, Get(dut->opnd_o, s * 64, 64), ran.value[kHead + s]);
  }
  const Cycle& done = past[2];
  for (int l = 0; l < kLanes; l++) {
    const Insn& x = done.lane[l];
    const bool alive = x.valid && x.came && !done.dead;
    Check("result valid", l, Get(dut->res_valid_o, l, 1), alive && x.dst);
    Check("report valid", l, Get(dut->rep_valid_o, l, 1), alive);
    if (!alive) continue;
    if (x.dst) {
      Check("result register", l, Get(dut->res_tag_o, l * kTag, kTag), uint64_t(x.dst));
      Check("result of op", x.jalr ? 100 : x.op, Get(dut->res_data_o, l * 64, 64), x.result);
    }
    Check("place", l, Get(dut->rep_at_o, l * kPlace, kPlace), x.age % kRob);
    Check("done", l, Get(dut->rep_done_o, l, 1), !x.both);
    if (x.both) Check("vl for the head", l, Get(dut->res_data_o, l * 64, 64), x.result);
    Check("cannot fail any more", l, Get(dut->rep_shut_o, l, 1), !x.wrong);
    Check("failed", l, Get(dut->rep_fail_o, l, 1), x.wrong);
  }
  const Insn& j = done.lane[0];
  const bool jumped = (j.branch || j.jalr) && j.came && !done.dead;
  Check("branch valid", 0, dut->br_valid_o, jumped);
  if (jumped) {
    Check("branch number", 0, dut->br_branch_o, uint64_t(j.number));
    Check("branch taken", j.jalr ? 100 : j.op, dut->br_taken_o, j.taken);
    Check("redirect", 0, dut->br_redirect_o, j.redirect);
    if (j.jalr || j.wrong) Check("goes to", j.jalr, dut->br_pc_o, j.pc);
  }
  past.resize(3);
  now++;
}

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  context.randReset(2);                          // what nobody has written is random
  dut = new Vslop_ooo_exec_top{&context};
  dut->rst_ni = 0;
  dut->flush_i = dut->new_valid_i = dut->alu_valid_i = 0;  // nothing comes in yet
  dut->slow_valid_i = dut->mem_valid_i = dut->data_valid_i = dut->head_valid_i = 0;
  dut->bet_i = dut->load_valid_i = 0;
  past.resize(3);
  for (int i = 0; i < 3; i++) Clock(dut);
  dut->rst_ni = 1;
  for (int i = 0; i < 3; i++) Clock(dut);

  // Full and half empty, results used at once and late; flushes never, now and
  // then, often, and in every cycle.
  static const unsigned flushes[] = {0, 3, 30, 1};
  for (int round = 0; round < 16; round++) {
    const Mix mix = {round & 1 ? 95u : 50u, round & 2 ? 60u : 5u, flushes[round / 4]};
    for (int i = 0; i < 40000; i++) Step(mix);
    for (int i = 0; i < 50; i++) Step({95, 5, 100});
  }

  // Nothing is worth anything if something never happened.
  long least = 1L << 40;
  for (int p = 0; p < kPorts; p++) {
    const bool f = p == kData || p >= kHead, x = p != kHead + 2;
    for (int b = 0; b <= kLanes; b++)
      for (int w = 0; w < 3; w++) {
        if (x) least = std::min(least, ways[p][0][b][w]);
        if (f && b == kLoad) least = std::min(least, ways[p][1][b][w]);
      }
    if (x) least = std::min(least, zeros[p]);
  }
  Happened("times at least: an operand from every bus and bank, at once and later, and 0", least);
  Happened("times at least: every operation", *std::min_element(ops, ops + kOps));
  Happened("times at least: a constant in every lane", *std::min_element(konsts, konsts + kLanes));
  Happened("cycles in which every bank is written", all_write);
  Happened("times at least: a lane bet on a load and lost", *std::min_element(lost_lanes, lost_lanes + kLanes));
  Happened("addresses that bet and lost", lost_mem);
  Happened("store data that bet and lost", lost_data);
  Happened("bets on the result of one that lost its own", lost_chain);
  Happened("the same, one cycle later", lost_late);
  Happened("wrong guesses of branches that lost their bet", lost_wrong);
  Happened("bets won in M2", won_m2);
  Happened("bets won on an ALU", won_alu);
  Happened("wrong guesses older than the one that is known", takeovers);
  Happened("wrong guesses younger than the one that is known", ignored);
  Happened("wrong guesses in X in the cycle of a flush", flushed_branch);
  Happened("JALR guessed right", jalr_right);
  Happened("JALR guessed wrong, mostly by one bit", jalr_near);
  return Finish(dut, "registers, ALUs and branches");
}
