// slop_ooo_fetch, the front end of the out-of-order core (#155, #181).
//
// Programs of random bytes and random instructions lie in memory. The reference
// reads the same bytes, one instruction after the other: where it leads by the
// guess that came with it, behind a wrong guess where it really goes, after a trap
// there. ooo_window.h plays the rest of the core. What is checked, in every cycle:
//   - the instructions that come out are those of the program with their
//     addresses, two at most, one of them with a number at most: the next one
//   - a page fault or access fault comes with the instruction and the half of it
//     that has it, and nothing comes behind it
//   - the I$ is asked only for words that the program may read now, and for
//     uncached ones only if the oldest instruction in the core needs them, once.
//     Never while block_i is set
//   - something comes out before long
// The tables always hold wrong targets: at traps, pages get other code, move, or
// are not allowed any more, and the two halves of the program lie so that the
// tables cannot tell them apart.
// At the end: two instructions per cycle, also over pages and behind jumps.
#include <map>
#include <vector>

#include "Vslop_ooo_fetch.h"
#include "ooo_tb.h"
#include "ooo_window.h"

enum Kind { kPlain, kBranch, kJump, kCall, kReturn, kIndirect, kIndirectCall };
struct Insn {
  Kind kind = kPlain;
  uint32_t code = 0;
  int length = 2;
  uint64_t target = 0;          // of a branch or JAL
};
static bool HasNumber(Kind k) { return k == kBranch || k >= kReturn; }

static int64_t Signed(uint64_t v, int bits) { return int64_t(v << (64 - bits)) >> (64 - bits); }
static uint32_t Field(uint32_t code, int from, int bits, int to) {
  return (code >> from & ((1u << bits) - 1)) << to;
}
static bool Links(uint32_t r) { return r == 1 || r == 5; }

static Insn Decode(uint64_t pc, uint32_t code) {
  Insn x;
  if ((code & 3) != 3) {
    x.code = code &= 0xffff;
    const uint32_t f3 = code >> 13, rs1 = code >> 7 & 31;
    if ((code & 3) == 1 && f3 == 5) {
      x.kind = kJump;
      x.target = pc + uint64_t(Signed(Field(code, 12, 1, 11) | Field(code, 11, 1, 4) | Field(code, 9, 2, 8) |
                                          Field(code, 8, 1, 10) | Field(code, 7, 1, 6) | Field(code, 6, 1, 7) |
                                          Field(code, 3, 3, 1) | Field(code, 2, 1, 5), 12));
    } else if ((code & 3) == 1 && f3 >= 6) {
      x.kind = kBranch;
      x.target = pc + uint64_t(Signed(Field(code, 12, 1, 8) | Field(code, 10, 2, 3) | Field(code, 5, 2, 6) |
                                          Field(code, 3, 2, 1) | Field(code, 2, 1, 5), 9));
    } else if ((code & 0xe07f) == 0x8002 && rs1 != 0) {
      x.kind = code >> 12 & 1 ? kIndirectCall : Links(rs1) ? kReturn : kIndirect;
    }
    return x;
  }
  x.length = 4;
  x.code = code;
  const uint32_t f3 = code >> 12 & 7, rd = code >> 7 & 31, rs1 = code >> 15 & 31;
  if ((code & 0x7f) == 0x63 && f3 != 2 && f3 != 3) {
    x.kind = kBranch;
    x.target = pc + uint64_t(Signed(Field(code, 31, 1, 12) | Field(code, 7, 1, 11) | Field(code, 25, 6, 5) |
                                        Field(code, 8, 4, 1), 13));
  } else if ((code & 0x7f) == 0x6f) {
    x.kind = Links(rd) ? kCall : kJump;
    x.target = pc + uint64_t(Signed(Field(code, 31, 1, 20) | Field(code, 12, 8, 12) | Field(code, 20, 1, 11) |
                                        Field(code, 21, 10, 1), 21));
  } else if ((code & 0x7f) == 0x67 && f3 == 0) {
    x.kind = Links(rd) ? kIndirectCall : Links(rs1) ? kReturn : kIndirect;
  }
  return x;
}

// What the program has done so far.
struct Program {
  std::vector<uint64_t> calls;
  uint64_t dirs = 0;
};
struct Op {
  bool numbered = false, wrong = false, taken = false;
  Kind kind = kPlain;
  uint64_t next = 0;            // where it really goes
  Program before, after;
};

enum State { kCached, kUncached, kNoPage, kNoAccess, kDenied, kNowhere, kStates };
struct Page {
  State state = kCached;
  uint64_t at = 0;              // physical address
  bool split = false;           // the PMP does not allow all of it
  bool denied[1024] = {};
  uint8_t bytes[4096] = {};
};
struct Fault {
  bool there = false, page = false;
};

// What fetch gives to decode in one cycle.
struct Lane {
  uint64_t pc;
  uint32_t instr;
  bool is_short;
  uint32_t parcel;
  bool guess;
  uint64_t to;
};
struct Group {
  int gives = 0;
  bool fault = false, fault_page = false;
  uint64_t fault_addr = 0, number = 0;
  Lane lane[2] = {};
};

struct Bench {
  static constexpr int kPages = 6, kHalves = 2;
  static constexpr uint64_t kBytes = kPages * 4096;
  // The tags of the tables end below bit 30. One address is negative.
  static constexpr uint64_t kBase[kHalves] = {0xffffffe000400000, 0xffffffe040400000};
  Vslop_ooo_fetch* dut;
  Window<Op> window;
  Page pages[kHalves][kPages];
  Program program, trapped_program;   // now, and before the oldest one that has not committed
  Group group;                  // from the last cycle
  uint64_t pc = 0;
  bool faulted = false;         // the last one could not be fetched
  bool asked = false, asked_wide = false;   // the I$ owes an answer
  uint64_t asked_data = 0;
  std::map<uint64_t, bool> read_once;       // uncached words since the last instruction that came out
  int silent = 0;
  bool ideal = false;           // no waits, and everything runs at once
  long given = 0, pairs = 0, numbered = 0, faults = 0, second_half = 0, uncached = 0, over_pages = 0;
  long taken_back = 0, returns = 0, returns_right = 0, branches = 0, branches_right = 0, indirect_guessed = 0, split_words = 0;

  // ---- memory ----
  Page* Find(uint64_t va) {
    for (int h = 0; h < kHalves; h++)
      if (va - kBase[h] < kBytes) return &pages[h][(va - kBase[h]) >> 12];
    return nullptr;
  }
  Page* Physical(uint64_t pa) {
    for (auto& half : pages)
      for (Page& p : half)
        if (p.at == pa >> 12 << 12) return &p;
    return nullptr;
  }
  Fault Look(uint64_t va) {
    const Page* p = Find(va);
    if (!p || p->state == kNoPage) return {true, true};
    return {p->state > kNoPage || (p->split && p->denied[va >> 2 & 1023]), false};
  }
  uint32_t Parcel(uint64_t va) {
    const Page* p = Find(va);
    return p ? uint32_t(p->bytes[va & 4095] | p->bytes[(va & 4095) + 1] << 8) : 0;
  }
  Insn At(uint64_t va) {
    const uint32_t low = Parcel(va);
    return Decode(va, (low & 3) == 3 ? low | Parcel(va + 2) << 16 : low);
  }
  void Store(uint64_t va, uint32_t code, int length) {
    for (int i = 0; i < length; i++)
      if (Page* p = Find(va + uint64_t(i))) p->bytes[(va + uint64_t(i)) & 4095] = uint8_t(code >> (8 * i));
  }
  uint64_t Anywhere(int half) { return kBase[half] + (Rnd(kBytes) & ~1ULL); }
  // Often just before the end of a page.
  uint64_t Start() {
    const uint64_t at = Anywhere(int(Rnd(kHalves)));
    return Percent(2) ? rng() & ~1ULL : Percent(30) ? (at | 4095) - 1 - 2 * Rnd(12) : at;
  }

  static uint32_t Branch(int64_t d, uint32_t f3) {
    return uint32_t(0x00050063 | f3 << 12 | (d >> 12 & 1) << 31 | (d >> 5 & 63) << 25 | (d >> 1 & 15) << 8 |
                    (d >> 11 & 1) << 7);
  }
  static uint32_t Jal(int64_t d, uint32_t rd) {
    return uint32_t(0x6f | rd << 7 | (d >> 20 & 1) << 31 | (d >> 1 & 1023) << 21 | (d >> 11 & 1) << 20 |
                    (d >> 12 & 255) << 12);
  }
  static uint32_t ShortJump(int64_t d) {
    return uint32_t(0xa001 | (d >> 11 & 1) << 12 | (d >> 4 & 1) << 11 | (d >> 8 & 3) << 9 | (d >> 10 & 1) << 8 |
                    (d >> 6 & 1) << 7 | (d >> 7 & 1) << 6 | (d >> 1 & 7) << 3 | (d >> 5 & 1) << 2);
  }
  static uint32_t ShortBranch(int64_t d) {
    return uint32_t(0xc101 | uint32_t(Rnd(2)) << 13 | (d >> 8 & 1) << 12 | (d >> 3 & 3) << 10 |
                    (d >> 6 & 3) << 5 | (d >> 1 & 3) << 3 | (d >> 5 & 1) << 2);
  }
  int Plain(uint64_t va) {
    const uint32_t imm = uint32_t(1 + Rnd(31));
    const bool is_short = Percent(50);
    Store(va, is_short ? 0x0501 | imm << 2 : 0x00050513 | uint32_t(rng()) << 20, is_short ? 2 : 4);
    return is_short ? 2 : 4;
  }
  // Instructions from one address to another, `jumps` percent of them jumps.
  void Write(uint64_t from, uint64_t to, unsigned jumps) {
    const int half = from >= kBase[1];
    for (uint64_t va = from; va < to;) {
      if (!Percent(jumps)) {
        va += uint64_t(Plain(va));
        continue;
      }
      // Most of them stay near, so that the program comes back.
      const uint64_t there = Percent(80) ? va + 2 * (Rnd(200)) - 200 : Anywhere(half);
      const int64_t d = int64_t(there - va);
      static const uint32_t conditions[] = {0, 1, 4, 5, 6, 7}, links[] = {1, 5};
      const uint64_t r = Rnd(100);
      const bool is_short = Percent(50);
      uint32_t code;
      if (r < 60) code = is_short && d >= -256 && d < 256 ? ShortBranch(d) : d >= -4096 && d < 4096 ? Branch(d, conditions[Rnd(6)]) : 0x0505;
      else if (r < 68) code = is_short && d >= -2048 && d < 2048 ? ShortJump(d) : Jal(d, 0);
      else if (r < 78) code = Jal(d, links[Rnd(2)]);
      else if (r < 88) code = is_short ? 0x8082 : Percent(50) ? 0x00008067 : 0x00028067;    // jr ra, jr t0
      else if (r < 94) code = is_short ? 0x8502 : 0x00050067;                               // jr a0
      else code = is_short ? 0x9502 : 0x000500e7;                                           // jalr a0
      const int length = (code & 3) == 3 ? 4 : 2;
      Store(va, code, length);
      va += uint64_t(length);
    }
  }
  // Other code, another place, other permissions.
  void Renew(int half, int page) {
    Page& p = pages[half][page];
    const uint64_t r = Rnd(100);
    p.state = r < 80 ? kCached : r < 90 ? kUncached : State(kNoPage + Rnd(kStates - kNoPage));
    p.at = (rng() & 0xfffffffff000) << 8 | uint64_t(half * kPages + page) << 12;
    if (p.state == kNowhere) p.at |= 1ULL << (56 + Rnd(8));
    p.split = Percent(25);
    for (bool& d : p.denied) d = Percent(8);
    if (p.split) p.denied[Rnd(1024)] = true;
    const uint64_t va = kBase[half] + uint64_t(page) * 4096;
    if (Percent(10)) for (uint8_t& b : p.bytes) b = uint8_t(rng());
    else Write(va, va + 4096, unsigned(Rnd(50)));
  }

  // ---- the program ----
  // The instruction at pc leaves fetch with this guess.
  void Run(const Insn& x, bool guess, uint64_t to) {
    Op op;
    op.kind = x.kind;
    op.before = program;
    op.numbered = HasNumber(x.kind);
    const uint64_t behind = pc + uint64_t(x.length);
    uint64_t goes = guess ? to : behind;
    op.next = goes;
    op.taken = guess;
    if (x.kind == kBranch) {
      // Hard to guess, but not random: it depends on the last three.
      op.taken = ((pc >> 1) * 0x9e37 + (program.dirs & 7) * 0x79b9) >> 5 & 1;
      goes = guess ? x.target : behind;
      op.next = op.taken ? x.target : behind;
      program.dirs = program.dirs << 1 | op.taken;
      branches++;
      branches_right += goes == op.next;
    } else if (x.kind == kJump || x.kind == kCall) {
      goes = op.next = x.target;
    } else if (x.kind == kReturn) {
      op.taken = true;
      if (!program.calls.empty()) {
        op.next = program.calls.back();
        program.calls.pop_back();
        returns++;
        returns_right += guess && to == op.next;
      } else {
        op.next = kBase[pc >> 5 & 1] + (pc * 57 & (kBytes / 2 - 1) & ~1ULL);
      }
    } else if (x.kind >= kIndirect) {
      op.taken = true;
      op.next = kBase[pc >> 7 & 1] + ((pc * 31 + (program.dirs & 1) * 978) & (kBytes / 2 - 1) & ~1ULL);
      indirect_guessed += guess;
    }
    op.wrong = goes != op.next;
    if (x.kind == kCall || x.kind == kIndirectCall) program.calls.push_back(behind);
    if (program.calls.size() > 6) program.calls.erase(program.calls.begin());
    op.after = program;
    window.Give(op);
    given++;
    numbered += op.numbered;
    over_pages += (pc & 4095) + uint64_t(x.length) > 4096;
    pc = goes;
  }

  // One lane, compared with what lies at pc. Gives the instruction.
  Insn See(int lane) {
    const Lane& out = group.lane[lane];
    const Insn x = At(pc);
    Check("pc", lane, out.pc, pc);
    Check("short", lane, out.is_short, x.length == 2);
    if (x.length == 2) {
      Check("parcel", lane, out.parcel, x.code);
      if ((x.code & 0xff83) == 0x0501)          // c.addi a0, 1 to 31
        Check("expanded", lane, out.instr, 0x00050513 | (x.code >> 2 & 31) << 20);
    } else {
      Check("instruction", lane, out.instr, x.code);
    }
    if (x.kind == kPlain) Check("a jump out of nothing", lane, out.guess, 0);
    if (x.kind == kJump || x.kind == kCall) Check("a jump without a guess", lane, out.guess, 1);
    return x;
  }

  // Percent: commits, branches find out, traps (of 1,000), decode has no room, others are slow.
  void Cycle(int commit, int find, int trap_rate, int stall, int slow) {
    // Decode has what came in the last cycle. It may have been too early.
    if (group.gives && dut->take_back_o) taken_back++;
    else if (group.gives) Take();
    Check("takes back nothing", 0, dut->take_back_o && !group.gives, 0);
    group.gives = 0;
    trapped_program = window.items.empty() ? program : window.items.front().op.before;
    if (ideal) window.items.clear();
    else window.Plan(commit, find, faulted && window.items.empty() ? 50 : Percent(10) ? trap_rate : 0);
    const bool trap = window.trap, wrong = window.wrong >= 0;
    const Op back = wrong ? window.items[size_t(window.wrong)].op : Op();
    const Op old = window.committed ? *window.committed : Op();
    const uint64_t trap_pc = Start();
    const bool forgets = Percent(50);           // or an instruction is only done again
    // flush_t: valid, steer, pc, to_head. resolve_t: valid, branch, taken, pc, redirect
    Put(dut->flush_i, 66, 1, trap || old.wrong);
    Put(dut->flush_i, 65, 1, trap);
    Put(dut->flush_i, 1, 64, trap ? trap_pc : rng());
    Put(dut->flush_i, 0, 1, !forgets);
    Put(dut->resolve_i, 70, 1, wrong || Percent(20));
    Put(dut->resolve_i, 66, 4, uint64_t(wrong ? window.Number(window.wrong) : int64_t(rng())) & 15);
    Put(dut->resolve_i, 65, 1, wrong ? back.taken : Rnd(2));
    Put(dut->resolve_i, 1, 64, wrong ? back.next : rng());
    Put(dut->resolve_i, 0, 1, wrong);
    dut->commit_i = old.numbered;
    dut->calls_i = 0;
    for (int i = 0; i < window.commits; i++)
      if (window.items[size_t(i)].op.kind == kCall) dut->calls_i |= 1 << i;
    const bool room = ideal || (window.Room() >= 2 && !Percent(unsigned(stall)));
    dut->room_i = room;
    dut->block_i = Percent(unsigned(slow) / 8);

    // The I$ says what was in memory when it was asked.
    const bool answer = asked && !Percent(unsigned(slow));
    dut->irsp_valid_i = answer;
    dut->irsp_rdata_i = answer ? asked_data : rng();
    dut->irsp_wide_i = answer ? asked_wide : Rnd(2);
    // The MMU and the PMP: from va_o, which comes from a register.
    dut->eval();
    const uint64_t va = dut->va_o;
    const Page* p = Find(va);
    const bool ready = !Percent(unsigned(slow)), here = p && p->state != kNoPage && p->state != kNoAccess;
    dut->fault_i = ready && !here;
    dut->fault_page_i = ready && !here ? !p || p->state == kNoPage : Rnd(2);
    dut->pa_ok_i = ready && here;
    dut->pa_i = ready && here ? p->at | (va & 4095) : rng();
    dut->allow_i = ready && here ? p->state != kDenied && !(p->split && p->denied[va >> 2 & 1023]) : Rnd(2);
    const Page* judged = Physical(uint64_t(dut->page_o) << 12);
    dut->page_allow_i = ready && here && judged == p ? !p->split && p->state != kDenied : Rnd(2);
    dut->ireq_ready_i = 0;
    dut->eval();
    Check("asks the I$ while it takes no requests", 0, dut->ireq_valid_o && dut->block_i, 0);
    // The I$ takes a request. An uncached one only if nothing older is left.
    if (dut->ireq_valid_o) {
      const uint64_t pa = dut->ireq_addr_o;
      const Page* asks = Physical(pa);
      const bool allowed = asks && asks->state <= kUncached && !(asks->split && asks->denied[pa >> 2 & 1023]);
      Check("asks the I$ for a word that the program may not read", 0, allowed, 1);
      const bool device = asks && asks->state == kUncached;
      dut->ireq_ready_i = (!asked || answer) && !Percent(unsigned(slow) / 2) &&
                          !(device && !(dut->ireq_first_o && window.items.empty()));
      if (dut->ireq_ready_i && asks) {
        asked_wide = !device;
        asked_data = 0;
        for (uint64_t i = 0; i < 8; i++) {
          const bool counts = asked_wide || (i >> 2) == (pa >> 2 & 1);
          asked_data |= uint64_t(counts ? asks->bytes[(pa & 4088) + i] : rng() & 255) << (8 * i);
        }
        split_words += asks->split;
        if (device) {
          // The word lies in the instruction at pc.
          const Insn x = At(pc);
          const bool needed = (Find(pc) == asks && (pc & 4092) == (pa & 4095)) ||
                              (x.length == 4 && Find(pc + 2) == asks && ((pc + 2) & 4092) == (pa & 4095));
          Check("reads an uncached word that nobody needs yet", 0, needed && !faulted, 1);
          Check("reads an uncached word twice", 0, read_once[pa], 0);
          read_once[pa] = true;
          uncached++;
        }
      }
    }
    dut->eval();
    const bool taken = dut->ireq_valid_o && dut->ireq_ready_i;
    asked = taken || (asked && !answer);

    // What comes out, after what happens to the core in this cycle.
    const int gives = dut->give_o;
    if (gives) {
      silent = 0;
      Check("something in a cycle with a redirect or without room", 0, trap || wrong || !room, 0);
      Check("the second lane alone", 1, gives == 2, 0);
      Check("something behind a fault", 0, faulted, 0);
    } else if (room && !faulted && !trap && !wrong) {
      if (++silent == 3000) Check("nothing comes out for a long time: cycles", 0, uint64_t(silent), 0);
    }
    window.Apply();
    if (trap) {
      if (!window.items.empty()) std::abort();
      pc = trap_pc;
      faulted = false;
      read_once.clear();
      program = trapped_program;
      if (forgets && Percent(30)) Renew(int(Rnd(kHalves)), int(Rnd(kPages)));
      silent = 0;
    } else if (wrong) {
      program = back.after;
      pc = back.next;
      faulted = false;
      read_once.clear();
      silent = 0;
    } else {
      group = {gives, bool(dut->fault_o), bool(dut->fault_page_o), dut->fault_addr_o, dut->branch_o, {}};
      for (int lane = 0; lane < 2; lane++) {
        const int at = lane * 178;
        group.lane[lane] = {Get(dut->instr_o, at + 114, 64), uint32_t(Get(dut->instr_o, at + 82, 32)),
                            Get(dut->instr_o, at + 81, 1) != 0, uint32_t(Get(dut->instr_o, at + 65, 16)),
                            Get(dut->instr_o, at + 64, 1) != 0, Get(dut->instr_o, at, 64)};
      }
    }
    Clock(dut);
  }

  // The group is right: compare it with the program.
  void Take() {
    const uint64_t next_number = uint64_t(window.Next());
    const Fault one = Look(pc);
    const bool long_one = !one.there && (Parcel(pc) & 3) == 3;
    const Fault two = long_one ? Look(pc + 2) : Fault();
    if (one.there || two.there) {
      Check("a fault", 0, group.fault, 1);
      Check("alone", 1, uint64_t(group.gives), 1);
      Check("page fault", 0, group.fault_page, one.there ? one.page : two.page);
      Check("its address", 0, group.fault_addr, one.there ? pc : pc + 2);
      Check("pc of a fault", 0, group.lane[0].pc, pc);
      faulted = true;
      faults++;
      second_half += !one.there;
      return;
    }
    Check("a fault", 0, group.fault, 0);
    int numbers = 0;
    for (int lane = 0; lane < 2; lane++) {
      if (!(group.gives >> lane & 1)) break;
      if (lane == 1) {
        const Fault a = Look(pc), b = (Parcel(pc) & 3) == 3 ? Look(pc + 2) : Fault();
        Check("a fault in the second lane", 1, a.there || b.there, 0);
        if (a.there || b.there) return;
        pairs++;
      }
      const Insn x = See(lane);
      if (HasNumber(x.kind)) {
        numbers++;
        Check("number", lane, group.number, next_number & 15);
        Check("a number too many", lane, window.numbered < 16, 1);
      }
      Run(x, group.lane[lane].guess, group.lane[lane].to);
    }
    read_once.clear();
    Check("two numbers in one cycle", 0, numbers < 2, 1);
  }

  void GoTo(uint64_t to) {
    window.trap = true;
    Put(dut->flush_i, 65, 2, 3);
    Put(dut->flush_i, 1, 64, to);
    Put(dut->flush_i, 0, 1, 0);
    Put(dut->resolve_i, 70, 1, 0);
    dut->irsp_valid_i = asked;
    dut->commit_i = dut->calls_i = dut->fault_i = dut->pa_ok_i = dut->room_i = 0;
    window.Apply();
    Clock(dut);
    window.trap = false;
    window.wrong = -1;
    window.commits = 0;
    window.committed = nullptr;
    asked = faulted = false;
    group.gives = 0;
    program = trapped_program = Program();
    pc = to;
  }
  // Instructions per 100 cycles without waits, the second time.
  uint64_t Speed(uint64_t from) {
    for (auto& half : pages)
      for (Page& p : half) p.state = kCached, p.split = false, p.at &= (1ULL << 56) - 1;
    ideal = true;
    GoTo(from);
    for (int i = 0; i < 9000; i++) Cycle(0, 0, 0, 0, 0);
    GoTo(from);
    for (int i = 0; i < 20; i++) Cycle(0, 0, 0, 0, 0);
    const long before = given;
    for (int i = 0; i < 1000; i++) Cycle(0, 0, 0, 0, 0);
    ideal = false;
    return uint64_t(given - before) / 10;
  }
};
constexpr uint64_t Bench::kBase[];

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Bench b;
  auto* dut = b.dut = new Vslop_ooo_fetch;
  for (int h = 0; h < Bench::kHalves; h++)
    for (int p = 0; p < Bench::kPages; p++) b.Renew(h, p);
  dut->clk_i = dut->rst_ni = 0;
  dut->boot_pc_i = b.pc = Bench::kBase[0];
  for (int i = 0; i < 71; i++) Put(dut->resolve_i, i, 1, 0);
  for (int i = 0; i < 67; i++) Put(dut->flush_i, i, 1, 0);
  dut->room_i = dut->commit_i = dut->calls_i = dut->pa_ok_i = dut->fault_i = dut->block_i = 0;
  dut->ireq_ready_i = dut->irsp_valid_i = 0;
  for (int i = 0; i < 4; i++) Clock(dut);
  dut->rst_ni = 1;

  static const int mixes[][5] = {{90, 90, 2, 0, 0},   {90, 60, 2, 5, 10},   {60, 90, 5, 10, 30}, {95, 95, 2, 0, 60},
                                 {40, 40, 10, 20, 0}, {80, 30, 20, 0, 0},   {20, 90, 2, 0, 0},   {90, 90, 100, 0, 20},
                                 {95, 95, 2, 60, 0},  {90, 90, 1000, 0, 0}, {90, 15, 2, 0, 0},   {90, 90, 0, 0, 0}};
  const int cycles = argc > 1 && argv[1][0] != '+' ? std::atoi(argv[1]) : 40000;
  for (int round = 0; round < 5 && fails == 0; round++)
    for (const auto& m : mixes)
      for (int i = 0; i < cycles; i++) b.Cycle(m[0], m[1], m[2], m[3], m[4]);
  Happened("wrong guesses", b.window.wrongs);
  Happened("wrong guesses older than the one before", b.window.taken_over);
  Happened("wrong guesses together with a commit", b.window.with_commit);
  Happened("cycles with all numbers in use", b.window.full);
  Happened("instructions", b.given);
  Happened("cycles with two of them", b.pairs);
  Happened("branches and JALR", b.numbered);
  Happened("groups taken back", b.taken_back);
  Happened("faults", b.faults);
  Happened("faults in the second half of an instruction", b.second_half);
  Happened("instructions across two pages", b.over_pages);
  Happened("uncached words", b.uncached);
  Happened("words in pages that the PMP splits", b.split_words);
  Happened("indirect jumps with a guess", b.indirect_guessed);
  std::printf("  guessed right: %ld of %ld branches, %ld of %ld returns\n", b.branches_right, b.branches,
              b.returns_right, b.returns);
  // The return stack comes back right from wrong guesses and D1's repairs.
  Check("returns guessed right: at least 95%", 0, b.returns_right * 100 >= b.returns * 95, 1);

  // Two per cycle over 16 and 32 bits, lines and pages, once the pages are known.
  const uint64_t base = Bench::kBase[0];
  b.Write(base + 6, base + Bench::kBytes, 0);
  const uint64_t straight = b.Speed(base + 6);
  std::printf("  straight code: %.2f instructions per cycle\n", double(straight) / 100);
  Check("two instructions per cycle: at least 1.98", 0, straight >= 198, 1);
  // Eight instructions of 16 bits, and a jump behind them to eight others elsewhere, and back.
  const uint64_t places[2] = {base + 0x100, base + 0x2340};
  for (int p = 0; p < 2; p++) {
    for (int i = 0; i < 8; i++) b.Store(places[p] + uint64_t(2 * i), 0x0505, 2);
    b.Store(places[p] + 16, Bench::Jal(int64_t(places[1 - p] - places[p] - 16), 0), 4);
  }
  const uint64_t jumps = b.Speed(base + 0x100);
  std::printf("  a jump behind every 8 instructions: %.2f instructions per cycle\n", double(jumps) / 100);
  if (NEAR >= 256) Check("no cycle lost behind known jumps: at least 1.98", 0, jumps >= 198, 1);
  return Finish(dut, "fetch");
}
