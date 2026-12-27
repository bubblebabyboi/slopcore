// The direction predictor of today's core (rtl/core/slop_bpred.sv,
// docs/CORE.md "Direction predictor"), cycle by cycle. The in-order model
// runs it, and tb/cpp/bpred_tb.cpp compares the RTL with it in every cycle.
// It is written to be easy to check, not like the hardware: branches are
// numbered from 0 for ever, all their directions are kept, and history is
// what comes out of looking back at them.
//
// Clock() is one cycle of today's core. The out-of-order core (ANY_ORDER = 1 in
// the RTL) finds out about branches in any order, so its testbench calls the
// parts of Clock() itself: LookUpAndTrain(), Retire(), GoBack().
#ifndef SLOP_CORE_MODEL_BPRED_H_
#define SLOP_CORE_MODEL_BPRED_H_

#include <cstddef>
#include <cstdint>
#include <vector>

// What happens in one clock cycle, apart from the branches that IF hands over.
struct BpredIn {
  uint64_t pc = 0;            // the next instruction IF hands to ID
  bool done = false;          // a branch leaves EX
  bool taken = false, wrong = false;  // its direction; the guess was wrong
  bool redirect = false;      // fetch starts again somewhere else
  bool trap = false;          // ... because of a trap
  bool mem_go = false;        // what is in MEM moves on
  uint64_t mem_pc = 0;        // the instruction in MEM
};

struct Bpred {
  static constexpr int kTables = 2, kRing = 256;
  // History that picks the entry, and that its tag covers.
  static constexpr int kIndexHistory[kTables] = {11, 64}, kTagHistory[kTables] = {11, 32};

  struct Entry {
    uint8_t tag = 0;
    bool after = false;    // direction of the branch before the guessed one
    int8_t counter = 0;    // -4..3, taken if >= 0
    bool useful = false;   // its last guess was right
  };
  // The code between two branches: block n ends with branch n. What was
  // looked up when it started is for the branch after its own.
  struct Block {
    uint32_t index[kTables] = {};  // read for branch n + 2
    Entry read[kTables];           // read for branch n + 1, by block n - 1
    uint8_t tag[kTables] = {};     // the tag it should have
    bool match[kTables] = {};      // and whether it has it: not before the first lookup
  };

  std::vector<Entry> table[kTables];
  std::vector<uint8_t> fast;       // two-bit counters by address, 0..3
  Block blocks[kRing];
  Entry row[kTables];              // what the tables have just read

  int64_t next = 0;                // the branch IF hands over next
  int64_t ex = 0, mem = 0;         // the branches that leave EX and MEM next
  int64_t block;                   // the block to look up next
  unsigned __int128 path = 0;      // directions before `next`, newest lowest
  uint64_t start = 0;              // address fetch went on at after the last branch
  bool moved;                      // a branch or a redirect in the last cycle
  bool replay = false;             // a redirect in the last cycle
  struct { bool valid = false, taken = false, wrong = false; } in_mem, train;

  // any_order: it starts one block earlier.
  explicit Bpred(size_t entries = 2048, bool any_order = false, size_t counters = 64)
      : fast(counters, 1), block(any_order ? 0 : 1), moved(any_order) {
    for (auto& t : table) t.resize(entries);
  }

  Block& At(int64_t n) { return blocks[size_t(n) % kRing]; }
  const Block& At(int64_t n) const { return blocks[size_t(n) % kRing]; }

  // n directions, newest first, folded into `width` bits.
  static uint32_t Fold(unsigned __int128 h, int n, int width) {
    uint32_t r = 0;
    for (int i = 0; i < n; i++) r ^= uint32_t(h >> i & 1) << (i % width);
    return r;
  }

  // The tables' guess for branch n when the one before went `after`, if they
  // have one they trust.
  bool Known(int64_t n, bool after, bool* taken) const {
    const Block& b = At(n - 1);
    for (int i = kTables - 1; i >= 0; i--) {
      const Entry& e = b.read[i];
      if (!b.match[i] || e.after != after || e.counter == 0 || e.counter == -1) continue;
      *taken = e.counter >= 0;
      return true;
    }
    return false;
  }

  // The guess for a branch at pc that IF has now. `second`: it comes in the
  // same cycle as another branch, which is guessed not taken.
  bool Guess(uint64_t pc, bool second = false) const {
    bool taken;
    if (block >= next + second && Known(next + second, second ? false : path & 1, &taken))
      return taken;
    return fast[pc >> 1 & (fast.size() - 1)] >= 2;
  }

  // IF hands over the next branch with this guess. After Clock().
  void Give(bool taken) {
    path = path << 1 | (taken ? 1 : 0);
    next++;
    moved = true;
  }

  // Block `block` starts at `start`: check what was read for the branch after
  // its own, and read for the one after that.
  void LookUp() {
    Block& b = At(block);
    const unsigned __int128 h = path >> (next - block);
    const uint32_t pc = uint32_t(start >> 1), mask = uint32_t(table[0].size() - 1);
    int width = 0;
    while (mask >> width) width++;
    for (int i = 0; i < kTables; i++) {
      b.read[i] = row[i];
      b.tag[i] = uint8_t(pc ^ (start >> 12 & 15) << 4 ^ Fold(h, kTagHistory[i], 8));
      b.match[i] = b.read[i].tag == b.tag[i];
      b.index[i] = (pc ^ Fold(h, kIndexHistory[i], width)) & mask;
      row[i] = table[i][b.index[i]];
    }
    block++;
  }

  // Branch n has retired. An entry that knows it learns; after a wrong guess
  // a table with a longer history gets an entry for it.
  void Train(int64_t n, bool after, bool taken, bool wrong) {
    const Block& b = At(n - 1);
    const Block& idx = At(n - 2);
    int from = 0;
    for (int i = kTables - 1; i >= 0; i--) {
      Entry e = b.read[i];
      if (!b.match[i] || e.after != after) continue;
      e.useful = (e.counter >= 0) == taken;
      if (taken && e.counter < 3) e.counter++;
      if (!taken && e.counter > -4) e.counter--;
      Write(i, idx.index[i], e, false);
      from = i + 1;
      break;
    }
    if (!wrong) return;
    for (int i = from; i < kTables; i++) {
      if (b.read[i].useful) continue;
      Write(i, idx.index[i], {b.tag[i], after, int8_t(taken ? 0 : -1), false}, true);
      return;
    }
    for (int i = from; i < kTables; i++) {
      Entry e = b.read[i];
      e.useful = false;
      Write(i, idx.index[i], e, false);
    }
  }

  void Write(int i, uint32_t index, Entry e, bool with_tag) {
    if (!with_tag) e.tag = table[i][index].tag;
    table[i][index] = e;
  }

  void TrainFast(uint64_t pc, bool taken) {
    uint8_t& c = fast[pc >> 1 & (fast.size() - 1)];
    if (taken && c < 3) c++;
    if (!taken && c > 0) c--;
  }

  // The part of a clock edge that does not depend on what comes back from EX.
  // pc: the next instruction IF hands to ID.
  void LookUpAndTrain(uint64_t pc) {
    if (moved) start = pc;
    const bool training = train.valid && !replay;
    const int64_t trained = mem - 1;
    const bool after = path >> (next - trained) & 1;
    if (replay) {
      // Fetch the entries again that the wrong path has pushed out.
      for (int i = 0; i < kTables; i++) row[i] = table[i][At(block - 1).index[i]];
    } else if (block <= next) {
      LookUp();
    }
    // A replay comes first; the next branch may then take the place of this one.
    if (training) Train(trained, after, train.taken, train.wrong);
    if (!replay) train.valid = false;
    moved = replay = false;
  }

  // Nothing can throw branch `mem` away any more.
  void Retire(uint64_t pc, bool taken, bool wrong) {
    TrainFast(pc, taken);
    train = {true, taken, wrong};
    mem++;
  }

  // Fetch starts again somewhere else. The branches before `keep` stay. If that
  // one was just found wrong, it stays too, with its real direction, and the
  // block behind it starts now.
  void GoBack(int64_t keep, bool found, bool taken) {
    path >>= next - keep;
    next = keep;
    if (found) Give(taken);
    block = found ? next : next + 1;
    moved = replay = true;
  }

  // One clock edge of today's core.
  void Clock(const BpredIn& in) {
    LookUpAndTrain(in.pc);
    const bool found = in.done && !in.trap;
    if (in.trap) {
      in_mem.valid = false;
      ex = mem;
    } else if (in.mem_go) {
      if (in_mem.valid) Retire(in.mem_pc, in_mem.taken, in_mem.wrong);
      in_mem = {in.done, in.taken, in.wrong};
    }
    if (in.redirect) GoBack(ex, found, in.taken);
    ex += found;
  }
};

#endif  // SLOP_CORE_MODEL_BPRED_H_
