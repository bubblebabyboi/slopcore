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
//     uncached ones only if the oldest instruction in the core needs them, once for
//     each step that needs them. Never while block_i is set
//   - a page that the program moves or takes away without SFENCE.VMA: the old one or
//     the new one, but never the address of one with the permissions of the other
//   - something comes out before long
//   - the target that comes with an indirect jump or a return is one that this privilege
//     level has used itself since satp was last written
// The tables always hold wrong targets: at traps, pages get other code, move, or
// are not allowed any more, and the two halves of the program lie so that the
// tables cannot tell them apart.
// It begins with short runs of many programs, each with something random in all
// RAMs and registers, for nothing clears the tables.
// At the end: two instructions per cycle, also over pages and behind jumps.
#include <algorithm>
#include <map>
#include <set>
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
struct Place {
  State state = kCached;
  uint64_t at = 0;              // physical address
  bool split = false;           // the PMP does not allow all of it
  bool denied[1024] = {};
};
struct Page : Place {
  bool moved = false;           // since fetch had to forget all pages, and it was there:
  Place was;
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
  // At a trap the privilege level may change, and satp may be written. Each level has
  // calls of its own. Indirect jumps go to other places than those of another level, or
  // before the write.
  int level = 3;
  uint64_t writes = 0;          // to satp
  Program others[4];
  std::set<uint64_t> used[4], links[4];     // by level, since satp was written: where indirect
                                            // jumps went, and where returns may go to
  Group group;                  // from the last cycle
  uint64_t pc = 0;
  bool faulted = false;         // the last one could not be fetched
  bool asked = false, asked_wide = false;   // the I$ owes an answer
  bool first_before = false;                // the oldest instruction has asked for its page, without an answer
  uint64_t asked_data = 0;
  std::map<uint64_t, bool> read_once;       // uncached words since the last instruction that came out
  int silent = 0;               // cycles without an instruction, with nothing left in the core
  bool pause = false;           // of decode
  std::map<const Page*, int> answers;       // of the MMU since fetch had to forget all pages
  const Page* answered = nullptr;           // the first one was in the last cycle, and "yes"
  bool calm = false;            // no page changes, and every branch always goes the same way
  bool ideal = false;           // no waits, and everything runs at once
  bool closed = false;          // but decode takes nothing
  bool dry = false;             // or the I$ is silent
  long given = 0, pairs = 0, numbered = 0, faults = 0, second_half = 0, uncached = 0, far_tables = 0, over_pages = 0;
  long moves = 0, moves_at_once = 0, taken_back = 0, returns = 0, returns_right = 0, branches = 0, branches_right = 0, indirect_guessed = 0, split_words = 0;
  long levels = 0, unknown = 0;

  // ---- memory ----
  Page* Find(uint64_t va) {
    for (int h = 0; h < kHalves; h++)
      if (va - kBase[h] < kBytes) return &pages[h][(va - kBase[h]) >> 12];
    return nullptr;
  }
  // The page there, and as which of its two places.
  Page* Physical(uint64_t pa, const Place** place) {
    for (auto& half : pages)
      for (Page& p : half)
        for (const Place* x : {static_cast<const Place*>(&p), static_cast<const Place*>(&p.was)})
          if (x->at == pa >> 12 << 12 && (x != &p.was || p.moved)) return *place = x, &p;
    return nullptr;
  }
  static Fault Look(const Place& p, uint64_t va) {
    if (p.state == kNoPage) return {true, true};
    return {p.state > kNoPage || (p.split && p.denied[va >> 2 & 1023]), false};
  }
  // May this be what fetch finds at va?
  bool May(uint64_t va, bool there, bool page) {
    const auto same = [&](const Fault& f) { return f.there == there && (!there || f.page == page); };
    const Page* p = Find(va);
    return !p ? there && page : same(Look(*p, va)) || (p->moved && same(Look(p->was, va)));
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
  // The code of the other half, but its branches and JALs lead to other places: only
  // the targets in the tables are wrong then.
  void Retarget(int half, int page) {
    std::copy_n(pages[1 - half][page].bytes, 4096, pages[half][page].bytes);
    const uint64_t from = kBase[half] + uint64_t(page) * 4096;
    for (uint64_t va = from; va + 4 <= from + 4096;) {
      const Insn x = At(va);
      const int64_t d = 2 * int64_t(Rnd(120)) - 120;
      const bool is_short = x.length == 2;
      if (x.kind == kBranch) Store(va, is_short ? ShortBranch(d) : Branch(d, x.code >> 12 & 7), x.length);
      if (x.kind == kJump || x.kind == kCall) Store(va, is_short ? ShortJump(d) : Jal(d, x.code >> 7 & 31), x.length);
      va += uint64_t(x.length);
    }
  }
  // Another place, other permissions.
  void Move(int half, int page, uint64_t good, uint64_t split) {
    Page& p = pages[half][page];
    const uint64_t r = Rnd(100);
    p.state = r < good ? kCached : r < good + 10 ? kUncached : State(kNoPage + Rnd(kStates - kNoPage));
    p.at = (rng() & 0xfffffffff000) << 8 | uint64_t(half * kPages + page) << 12;
    if (p.state == kNowhere) p.at |= 1ULL << (56 + Rnd(8));
    p.split = Percent(unsigned(split));
    for (bool& d : p.denied) d = Percent(8);
    if (p.split) p.denied[Rnd(1024)] = true;
  }
  // The program does it without SFENCE.VMA.
  void Change(uint64_t va) {
    Page& p = *Find(va);
    p.was = p;
    p.moved = true;
    const int half = va - kBase[1] < kBytes;
    Move(half, int((va - kBase[half]) >> 12), 40, 50);
    moves++;
  }
  // And other code.
  void Renew(int half, int page) {
    Page& p = pages[half][page];
    Move(half, page, 80, 25);
    const uint64_t va = kBase[half] + uint64_t(page) * 4096;
    if (Percent(40)) Retarget(half, page);
    else if (Percent(15)) for (uint8_t& b : p.bytes) b = uint8_t(rng());
    else Write(va, va + 4096, Percent(20) ? 85 : unsigned(Rnd(50)));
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
      op.taken = ((pc >> 1) * 0x9e37 + (calm ? 0 : program.dirs & 7) * 0x79b9) >> 5 & 1;
      goes = guess ? x.target : behind;
      op.next = op.taken ? x.target : behind;
      program.dirs = program.dirs << 1 | op.taken;
      branches++;
      branches_right += goes == op.next;
    } else if (x.kind == kJump || x.kind == kCall) {
      goes = op.next = x.target;
    } else if (x.kind == kReturn) {
      op.taken = true;
      if (guess) Check("a return to where only others, or nobody, called", 0, links[level].count(to), 1);
      unknown += !guess;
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
      op.next = kBase[pc >> 7 & 1] + ((pc * 31 + (program.dirs & 1) * 978 + (writes * 4 + uint64_t(level)) * 1366) &
                                      (kBytes / 2 - 1) & ~1ULL);
      if (guess) Check("a target that only others, or nobody, used", 0, used[level].count(to), 1);
      used[level].insert(op.next);
      indirect_guessed += guess;
    }
    op.wrong = goes != op.next;
    if (x.kind == kCall || x.kind == kIndirectCall) program.calls.push_back(behind), links[level].insert(behind);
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
    else window.Plan(commit, find, faulted && window.items.empty() ? 50 :
                                   silent < 100 && Percent(10) ? trap_rate : 0);    // it would end a hang
    const bool trap = window.trap, wrong = window.wrong >= 0;
    const Op back = wrong ? window.items[size_t(window.wrong)].op : Op();
    const Op old = window.committed ? *window.committed : Op();
    const uint64_t trap_pc = Start();
    const bool forgets = Percent(50);           // or an instruction is only done again
    const bool satp = trap && forgets && Percent(5);
    static constexpr int kLevels[] = {0, 1, 3};
    const int next_level = trap && forgets && Percent(20) ? kLevels[Rnd(3)] : level;
    dut->satp_i = satp;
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
    // Long pauses from 50% on: they fill the queue.
    if (Rnd(16) == 0) pause = Percent(unsigned(stall));
    const bool room = !closed && (ideal || (window.Room() >= 2 && !(stall >= 50 ? pause : Percent(unsigned(stall)))));
    dut->room_i = room;
    dut->block_i = Percent(unsigned(slow) / 8);

    // The I$ says what was in memory when it was asked.
    const bool answer = asked && !dry && !Percent(unsigned(slow));
    dut->irsp_valid_i = answer;
    dut->irsp_rdata_i = answer ? asked_data : rng();
    dut->irsp_wide_i = answer ? asked_wide : Rnd(2);
    // The MMU and the PMP: from va_o, which comes from a register.
    dut->eval();
    const uint64_t va = dut->va_o;
    const Page* p = Find(va);
    // Often the page changes in the cycle after the first answer: fetch may have asked,
    // but has nothing of it yet.
    if (p && !calm && !p->moved && (p == answered ? Percent(20) : Rnd(1000) == 0)) {
      moves_at_once += p == answered;
      Change(va);
    }
    // The tables of some pages are not cached. The MMU reads them only if the oldest instruction
    // needs this very word, and then it does so until the answer.
    const bool first = dut->page_first_o && window.items.empty();
    if (first) {
      const auto here_is = [&](uint64_t at) { return at >> 2 == va >> 2; };
      Check("asks for a page that nobody needs yet", 0,
            !faulted && (here_is(pc) || (At(pc).length == 4 && here_is(pc + 2))), 1);
    }
    Check("a page that is not needed any more, without an answer", 0, first_before && !first, 0);
    const bool far = !calm && ((va >> 12) * 0x9e37 >> 4 & 3) == 0;
    const bool ready = !Percent(unsigned(slow)) && (first || !far);
    first_before = first && !ready && !trap;
    far_tables += far && ready;
    const bool here = p && p->state != kNoPage && p->state != kNoAccess;
    dut->fault_i = ready && !here;
    dut->fault_page_i = ready && !here ? !p || p->state == kNoPage : Rnd(2);
    dut->pa_ok_i = ready && here;
    dut->pa_i = ready && here ? p->at | (va & 4095) : rng();
    dut->allow_i = ready && here ? p->state != kDenied && !(p->split && p->denied[va >> 2 & 1023]) : Rnd(2);
    // It may say no too often (slop_pmp).
    dut->page_allow_i = ready && here ? !p->split && p->state != kDenied && (calm || Rnd(16)) : Rnd(2);
    answered = ready && here && ++answers[p] == 1 && dut->allow_i && p->state <= kUncached ? p : nullptr;
    dut->ireq_ready_i = 0;
    dut->eval();
    Check("asks the I$ while it takes no requests", 0, dut->ireq_valid_o && dut->block_i, 0);
    // The I$ takes a request. An uncached one only if nothing older is left.
    if (dut->ireq_valid_o) {
      const uint64_t pa = dut->ireq_addr_o;
      const Place* place = nullptr;
      const Page* asks = Physical(pa, &place);
      const bool allowed = asks && place->state <= kUncached && !Look(*place, pa).there;
      Check("asks the I$ for a word that the program may not read", 0, allowed, 1);
      const bool device = asks && place->state == kUncached;
      dut->ireq_ready_i = !dry && (!asked || answer) && !Percent(unsigned(slow) / 2) &&
                          !(device && !(dut->ireq_first_o && window.items.empty()));
      if (dut->ireq_ready_i && asks) {
        asked_wide = !device;
        asked_data = 0;
        for (uint64_t i = 0; i < 8; i++) {
          const bool counts = asked_wide || (i >> 2) == (pa >> 2 & 1);
          asked_data |= uint64_t(counts ? asks->bytes[(pa & 4088) + i] : rng() & 255) << (8 * i);
        }
        split_words += place->split;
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
    } else if (room && !faulted && !trap && window.items.empty()) {
      if (++silent == 1500) Check("nothing comes out for a long time: cycles", 0, uint64_t(silent), 0);
    }
    window.Apply();
    if (trap) {
      if (!window.items.empty()) std::abort();
      pc = trap_pc;
      faulted = false;
      read_once.clear();
      program = trapped_program;
      if (next_level != level) {
        others[level] = program;
        program = others[next_level];
        level = next_level;
        levels++;
      }
      if (satp) {
        writes++;
        program.calls.clear();
        for (int i = 0; i < 4; i++) others[i].calls.clear(), used[i].clear(), links[i].clear();
      }
      if (forgets) {
        answers.clear();
        for (auto& half : pages)
          for (Page& p : half) p.moved = false;
      }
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
    dut->priv_i = level;
  }

  // The group is right: compare it with the program.
  void Take() {
    const uint64_t next_number = uint64_t(window.Next());
    if (group.fault) {
      const bool second = group.fault_addr != pc;
      Check("alone", 1, uint64_t(group.gives), 1);
      Check("pc of a fault", 0, group.lane[0].pc, pc);
      Check("a fault that is there", second, May(group.fault_addr, true, group.fault_page), 1);
      if (second) {
        Check("its address", 1, group.fault_addr, pc + 2);
        Check("a second half", 1, May(pc, false, false) && (Parcel(pc) & 3) == 3, 1);
      }
      faulted = true;
      faults++;
      second_half += second;
      return;
    }
    int numbers = 0;
    for (int lane = 0; lane < 2; lane++) {
      if (!(group.gives >> lane & 1)) break;
      const bool good = May(pc, false, false) && ((Parcel(pc) & 3) != 3 || May(pc + 2, false, false));
      Check("an instruction that the program can fetch", lane, good, 1);
      if (!good) return;
      pairs += lane;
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
    dut->satp_i = 0;
    Put(dut->resolve_i, 70, 1, 0);
    Put(dut->resolve_i, 0, 1, 0);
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
  // No waits, and no faults.
  void Ideal() {
    ideal = calm = true;
    for (auto& half : pages)
      for (Page& p : half) p.state = kCached, p.split = p.moved = false, p.at &= (1ULL << 56) - 1;
  }
  // Decode stands still, and the queue fills up. At the end lies a jump that leads
  // somewhere else than the last time, so the tables are wrong about its target, with
  // 0 to 63 instructions in front. How often was the queue as good as full then?
  long FullQueue() {
    long full = 0;
    Ideal();
    const uint64_t at = kBase[0] + 0x27e, to[2] = {kBase[0] + 0x400, kBase[0] + 0x600};
    for (int i = 0; i < 63; i++) Store(at - 2 * uint64_t(i + 1), 0x0505, 2);
    for (uint64_t there : to)
      for (int i = 0; i < 32; i++) Store(there + uint64_t(2 * i), 0x0505, 2);
    for (int trial = 0; trial < 256; trial++) {
      const int before = trial % 64;
      Store(at, ShortJump(int64_t(to[(trial + trial / 64) & 1] - at)), 2);
      GoTo(at - 2 * uint64_t(before));
      closed = true;
      for (int i = 0; i < 40; i++) Cycle(0, 0, 0, 0, 0);
      closed = false;
      dry = true;                 // so only what is in there comes out
      const long already = given;
      for (int i = 0; i < 30; i++) Cycle(0, 0, 0, 0, 0);
      dry = false;
      full += before + 1 >= 29 && given - already > before;
      for (int i = 0; i < 30; i++) Cycle(0, 0, 0, 0, 0);
    }
    ideal = false;
    return full;
  }
  // Cycles for so many instructions behind others that warm up, with branches that find
  // out as in the core. No trap in between: slop_bpred looks up the first branches behind
  // one before it, so it can guess them wrong every time.
  uint64_t Cycles(uint64_t from, long before, long instructions) {
    Ideal();
    ideal = false;
    window.steady = true;
    GoTo(from);
    const long begin = given + before;
    while (given < begin && !fails) Cycle(100, 100, 0, 0, 0);
    const int64_t start = window.now;
    branches = branches_right = 0;
    while (given < begin + instructions && !fails) Cycle(100, 100, 0, 0, 0);
    return uint64_t(window.now - start);
  }
  // Instructions per 100 cycles without waits, the second time.
  uint64_t Speed(uint64_t from) {
    Ideal();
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

static void Reset(Bench& b) {
  auto* dut = b.dut;
  for (int h = 0; h < Bench::kHalves; h++)
    for (int p = 0; p < Bench::kPages; p++) b.Renew(h, p);
  dut->clk_i = dut->rst_ni = 0;
  dut->boot_pc_i = b.pc = Bench::kBase[0];
  for (int i = 0; i < 71; i++) Put(dut->resolve_i, i, 1, 0);
  for (int i = 0; i < 67; i++) Put(dut->flush_i, i, 1, 0);
  dut->room_i = dut->commit_i = dut->calls_i = dut->pa_ok_i = dut->fault_i = dut->block_i = 0;
  dut->ireq_ready_i = dut->irsp_valid_i = 0;
  dut->priv_i = b.level;
  dut->satp_i = 0;
  for (int i = 0; i < 4; i++) Clock(dut);
  dut->rst_ni = 1;
  b.Cycle(0, 0, 0, 0, 0);       // nothing can trap yet
}

// ooo_fetch_tb [cycles per mix] [seed]
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const int cycles = argc > 1 && argv[1][0] != '+' ? std::atoi(argv[1]) : 40000;
  const int seed = argc > 2 && argv[2][0] != '+' ? std::atoi(argv[2]) : 0;
  if (seed) rng.seed(uint64_t(seed));
  static const int mixes[][5] = {{90, 90, 2, 0, 0},   {90, 60, 2, 5, 10},   {60, 90, 5, 10, 30}, {95, 95, 2, 0, 60},
                                 {40, 40, 10, 20, 0}, {80, 30, 20, 0, 0},   {20, 90, 2, 0, 0},   {90, 90, 100, 0, 20},
                                 {95, 95, 2, 60, 0},  {90, 90, 1000, 0, 0}, {90, 15, 2, 0, 0},   {90, 90, 0, 0, 0},
                                 {95, 95, 2, 70, 0},  {95, 60, 2, 50, 10}, {90, 90, 0, 0, 30},  {60, 40, 0, 10, 60},
                                 {6, 90, 2, 0, 0},    {4, 5, 2, 0, 0}};
  for (int start = 1; start <= 400; start++) {
    VerilatedContext context;
    context.randReset(2);
    context.randSeed(1000 * seed + start);
    Bench b;
    b.dut = new Vslop_ooo_fetch(&context);
    b.window.rng.seed(uint64_t(1000 * seed + start));
    Reset(b);
    for (const auto& m : mixes)
      for (int i = 0; i < 60; i++) b.Cycle(m[0], m[1], m[2], m[3], m[4]);
    b.dut->final();
    delete b.dut;
    if (fails) return std::printf("OOO TB FAIL fetch: with random contents, start %d\n", start), 1;
    Verilated::threadContextp(Verilated::defaultContextp());     // not the one that goes away
  }

  Bench b;
  auto* dut = b.dut = new Vslop_ooo_fetch;
  Reset(b);
  if (seed) b.window.rng.seed(uint64_t(seed));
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
  Happened("pages that change without SFENCE.VMA", b.moves);
  Happened("in the cycle after the first answer", b.moves_at_once);
  Happened("faults in the second half of an instruction", b.second_half);
  Happened("instructions across two pages", b.over_pages);
  Happened("uncached words", b.uncached);
  Happened("pages whose table is not cached", b.far_tables);
  Happened("words in pages that the PMP splits", b.split_words);
  Happened("indirect jumps with a guess", b.indirect_guessed);
  Happened("times another privilege level", b.levels);
  Happened("writes to satp", long(b.writes));
  Happened("returns without a guess", b.unknown);
  std::printf("  guessed right: %ld of %ld branches, %ld of %ld returns\n", b.branches_right, b.branches,
              b.returns_right, b.returns);
  // The return stack comes back right from wrong guesses and D1's repairs.
  Check("returns guessed right: at least 95%", 0, b.returns_right * 100 >= b.returns * 95, 1);

  Happened("jumps with a wrong target behind 28 to 31 waiting instructions", b.FullQueue());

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
  // 700 pieces of three instructions and a jump, one behind the other, and in another
  // order: only the second level knows them all.
  constexpr int kPieces = 700;
  for (int step : {1, 271}) {
    const auto piece = [&](int i) { return base + uint64_t(i * step % kPieces) * 32; };
    for (int i = 0; i < kPieces; i++) {
      for (int k = 0; k < 3; k++) b.Store(piece(i) + uint64_t(2 * k), 0x0505, 2);
      b.Store(piece(i) + 6, Bench::Jal(int64_t(piece((i + 1) % kPieces) - piece(i) - 6), 0), 4);
    }
    const uint64_t many = b.Speed(piece(0));
    std::printf("  700 pieces of 4, %d apart: %.2f instructions per cycle\n", step, double(many) / 100);
    if (NEAR >= 256) Check("the second level knows them", step, many >= (step == 1 ? 190 : 130), 1);
  }
  // One function, called from 100 places, and behind each call a branch.
  for (int i = 0; i < 100; i++) {
    const uint64_t call = base + uint64_t(16 * i);
    b.Store(call, Bench::Jal(int64_t(base + 0x2000 - call), 1), 4);
    b.Store(call + 4, Bench::ShortBranch(6), 2);
    for (int k = 3; k < 8; k++) b.Store(call + uint64_t(2 * k), 0x0505, 2);
  }
  for (int k = 0; k < 7; k++) b.Store(base + 0x2000 + uint64_t(2 * k), 0x0505, 2);
  b.Store(base + 0x200e, 0x8082, 2);
  b.Store(base + 1600, Bench::Jal(-1600, 0), 4);
  // Once around is 1,400 instructions. In the first rounds some guesses still come from
  // what the random programs have left in the predictor.
  const uint64_t calls = b.Cycles(base, 20 * 1400, 1400);
  std::printf("  100 calls: %llu cycles, %ld of %ld branches guessed right\n", (unsigned long long)calls,
              b.branches_right, b.branches);
  Check("branches that always go the same way", 0, b.branches_right, uint64_t(b.branches));
  // A small table has forgotten them all, so D1 guesses: 1,658 cycles, 1,908 without that.
  Check("cycles for 100 calls", 0, calls <= (NEAR >= 256 ? 800 : 1700), 1);
  return Finish(dut, "fetch");
}
