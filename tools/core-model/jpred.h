// The jump predictor of today's core (rtl/core/slop_jpred.sv, docs/CORE.md
// "Jump predictor"), cycle by cycle: targets of indirect jumps, and the
// return stack. The in-order model runs it, and tb/cpp/jpred_tb.cpp compares
// the RTL with it in every cycle. Written to be easy to check, not like the
// hardware: jumps are numbered from 0 for ever, and history is what comes out
// of looking back at them.
//
// Clock() is one cycle of today's core. The testbench for the out-of-order
// core (ANY_ORDER = 1 in the RTL) calls its parts itself: LookUpAndLearn(),
// then GoBack() or HandOver(). It keeps the Count before every branch and JALR,
// and takes the return stack from returns.h instead of the one here.
//
// Enter() is another privilege level, or a write to satp. What was learned before
// counts only for the same level with the same satp. The traces of the model have
// neither, so there everything is of one level.
#ifndef SLOP_CORE_MODEL_JPRED_H_
#define SLOP_CORE_MODEL_JPRED_H_

#include <cstddef>
#include <cstdint>
#include <vector>

// What happens in one clock cycle. "Taken" is every instruction after which
// the code goes on somewhere else: jumps, calls, returns and taken branches.
// An indirect jump is one that is not a return; it can be a call as well.
struct JpredIn {
  uint64_t pc = 0;            // the next instruction IF hands to ID
  bool jump = false;          // IF hands over one that it guesses taken
  bool call = false, ret = false, indirect = false;  // and what it hands over
  uint64_t after = 0;         // the address behind that call
  bool done = false;          // an instruction leaves EX
  bool taken = false, was_call = false, was_ret = false, was_indirect = false;
  uint64_t target = 0;        // where it really goes
  bool guessed = false, wrong = false;  // IF followed a guess; it was wrong or missing
  bool redirect = false;      // fetch starts again somewhere else
  bool trap = false;          // ... because of a trap
  bool mem_go = false;        // what is in MEM moves on
};

struct Jpred {
  static constexpr int kIndexBits = 9, kPathBits = 16, kRing = 256;

  // Whose entry it is: a privilege level, after so many writes to satp.
  struct Owner {
    int level = -1;           // nobody's
    int64_t writes = 0;
    bool operator==(const Owner& o) const { return level == o.level && writes == o.writes; }
  };
  struct Entry {
    uint8_t tag = 0;
    uint64_t to = 0;
    Owner owner;
  };
  // Table 0 is picked by the address where the code went on after the last
  // taken jump, tables 1 and 2 by the path that led there too.
  struct Look {
    uint32_t index[2] = {};
    uint8_t tag[2] = {};
    bool hit[3] = {};
    bool refused = false;     // the tag is right, but it is somebody else's
    uint64_t to = 0;
    bool Known() const { return hit[0] || hit[1] || hit[2]; }
  };
  // How far one end of the pipeline has got.
  struct Count {
    int64_t taken = 0, indirect = 0, pops = 0;
    size_t top = 0;           // newest entry of the return stack
  };

  std::vector<Entry> table[3];
  int victim = 1;                  // table 1 or 2: gets the next new entry
  Owner owner{3, 0};               // who runs now
  int64_t first = 0;               // the path begins with this taken jump
  // The hardware counts the writes to satp modulo 16 and clears its tables, a row
  // in each cycle, before a number comes back, and after a reset. For so many cycles
  // they know nothing and learn nothing.
  int closed = 0;
  struct Place { uint64_t to = 0; int64_t writes = -1; };   // to: 0 if nobody has been there
  std::vector<Place> stacks[4];    // by level
  size_t tops[4] = {};             // where the level left its stack
  struct Popped { Place was; size_t at = 0; };
  Popped popped;                   // what the last return took, and from where
  bool any_order;
  uint64_t starts[kRing] = {};     // where each taken jump went
  Count now, ex, mem;              // after IF, EX and MEM

  bool jumped = false;             // IF guessed a jump in the last cycle
  bool moved = false;              // that, or a redirect
  bool looking = false;            // the tables are answering `look`
  Look look;
  int64_t look_for = 0;            // the indirect jump it is for
  // By indirect jump. In the out-of-order core one without a guess is right if
  // it goes to the next instruction. The one behind it starts no block, and
  // finds what an old one has left: the hardware has 32 of them.
  Look looks[kRing];
  Look& LookOf(int64_t n) { return looks[size_t(n) % (any_order ? 32 : kRing)]; }
  bool known = false;              // the guess for the next indirect jump
  uint64_t to = 0;
  struct Lesson { bool valid = false, guessed = false; int64_t jump = 0; uint64_t to = 0; };
  Lesson learn;                    // the jump that is learned at the next edge

  explicit Jpred(size_t returns = 8, int index_bits = kIndexBits, bool any_order_ = false)
      : any_order(any_order_) {
    for (auto& t : table) t.resize(size_t(1) << index_bits);
    for (auto& s : stacks) s.resize(returns);
  }

  uint64_t& Start(int64_t n) { return starts[size_t(n) % kRing]; }
  uint64_t Start(int64_t n) const { return starts[size_t(n) % kRing]; }
  std::vector<Place>& stack() { return stacks[owner.level]; }
  size_t Below(size_t top) const { return (top + stacks[0].size() - 1) % stacks[0].size(); }
  size_t Above(size_t top) const { return (top + 1) % stacks[0].size(); }

  // 38 address bits are kept, as in the hardware: enough for Sv39.
  static uint64_t Kept(uint64_t pc) { return uint64_t(int64_t(pc << 25) >> 25) & ~UINT64_C(1); }

  static uint32_t Fold(uint32_t v, int width) {
    uint32_t r = 0;
    for (int i = 0; i < kPathBits; i++) r ^= (v >> i & 1) << (i % width);
    return r;
  }

  // The path after `taken` jumps: 8 bits of every start, each one bit
  // further up than the next newer one.
  uint32_t Path(int64_t taken) const {
    uint32_t r = 0;
    for (int i = 0; i < kPathBits && i < taken - first; i++) {
      const uint64_t s = Start(taken - 1 - i) >> 1;
      r ^= uint32_t((s ^ s >> 8) & 255) << i;
    }
    return r & ((1u << kPathBits) - 1);
  }

  // What the tables say about the first jump behind `start`.
  Look Read(uint64_t start, uint32_t path) const {
    Look l;
    const uint32_t size = uint32_t(table[0].size()), s = uint32_t(start >> 1);
    int width = 0;
    while (size >> width > 1) width++;
    const uint32_t index = s ^ s >> width;
    const uint32_t tag = s >> 7;
    l.index[0] = index & (size - 1);
    l.index[1] = (index ^ Fold(path, width)) & (size - 1);
    l.tag[0] = uint8_t(tag);
    l.tag[1] = uint8_t(tag ^ Fold(path, 8) ^ Fold(path, 7) << 1);
    for (int i = 0; i < 3; i++) {   // the path knows better
      const Entry& e = table[i][l.index[i > 0]];
      l.hit[i] = e.tag == l.tag[i > 0] && e.owner == owner && !closed;
      l.refused |= e.tag == l.tag[i > 0] && !l.hit[i] && e.owner.level >= 0;
      if (l.hit[i] && !(i == 2 && l.hit[1])) l.to = e.to;
    }
    return l;
  }

  // A guess was wrong or missing. The table that knew the jump remembers its
  // new target. If that was table 0, this jump does not always go to the same
  // place: it gets an entry for the path too.
  void Learn(const Look& l, uint64_t target, bool guessed) {
    if (closed) return;
    const Entry by_path = {l.tag[1], Kept(target), owner};
    if (l.hit[1] || l.hit[2]) {
      table[l.hit[1] ? 1 : 2][l.index[1]] = by_path;
      return;
    }
    table[0][l.index[0]] = {l.tag[0], Kept(target), owner};
    if (!l.hit[0] || !guessed) return;
    table[victim][l.index[1]] = by_path;
    victim = 3 - victim;
  }

  // Where the next return goes. 0: nobody knows.
  uint64_t Return() const {
    const Place& p = stacks[owner.level][now.top];
    return p.writes == owner.writes ? p.to : 0;
  }

  // The first cycle of another level, or with another satp: before all else in it.
  // Nothing is on its way.
  void Enter(int level, bool satp) {
    if (learn.valid) Learn(LookOf(learn.jump), learn.to, learn.guessed);
    learn.valid = false;
    if (level != owner.level) {
      first = now.taken;
      tops[owner.level] = now.top;
      now.top = ex.top = mem.top = tops[level];
      owner.level = level;
    }
    if (satp && ++owner.writes % 16 == 0) closed = int(table[0].size()) + 1;
  }

  // The part of a clock edge that does not depend on what comes back from EX.
  // pc: the next instruction IF hands to ID.
  void LookUpAndLearn(uint64_t pc) {
    if (jumped) Start(now.taken - 1) = pc;
    // The tables read when a block starts; the tags are compared in the
    // next cycle, and the guess is there in the one after that.
    if (looking) {
      LookOf(look_for) = look;
      to = look.to;
    }
    known = !moved && (looking ? look.Known() : known);
    looking = moved;
    if (moved) {
      look = Read(pc, Path(now.taken));
      look_for = now.indirect;
    }
    if (learn.valid) Learn(LookOf(learn.jump), learn.to, learn.guessed);
    learn.valid = jumped = moved = false;
    if (closed) closed--;
  }

  // What IF hands over in this cycle. `jump`: IF goes on somewhere else.
  void HandOver(bool jump, bool call, bool ret, bool indirect, uint64_t after) {
    if (ret) popped = {stack()[now.top], now.top};
    now.taken += jump;
    now.indirect += indirect;
    Move(&now, call, ret);
    if (call) stack()[now.top] = {Kept(after), owner.writes};
    if (jump) known = false;
    jumped = moved = jump;
  }

  // Fetch starts again somewhere else, and what IF handed over behind `keep` is
  // gone. A wrong path may have popped an entry and pushed another one there. So
  // what the last return took comes back.
  void GoBack(const Count& keep) {
    if (now.pops != keep.pops) stack()[popped.at] = popped.was;
    now = keep;
    known = false;
    moved = true;
  }

  // The count behind an instruction that really went to `target`, if anywhere.
  Count Behind(Count c, bool taken, uint64_t target, bool call, bool ret, bool indirect) {
    if (taken) Start(c.taken++) = target;
    c.indirect += indirect;
    Move(&c, call, ret);
    return c;
  }

  // One clock edge of today's core.
  void Clock(const JpredIn& in) {
    LookUpAndLearn(in.pc);
    if (in.done && in.was_indirect && in.wrong) learn = {true, in.guessed, ex.indirect, in.target};
    if (in.trap) ex = mem;
    else if (in.mem_go) mem = ex;
    if (in.done) ex = Behind(ex, in.taken, in.target, in.was_call, in.was_ret, in.was_indirect);
    if (in.redirect) GoBack(ex);
    else HandOver(in.jump, in.call, in.ret, in.indirect, in.after);
  }

  void Move(Count* c, bool call, bool ret) const {
    if (call) c->top = Above(c->top);
    if (ret) c->top = Below(c->top);
    c->pops += ret;
  }
};

#endif  // SLOP_CORE_MODEL_JPRED_H_
