// The return stack of the out-of-order core (rtl/core/slop_jpred.sv with
// ANY_ORDER = 1), as it has to look at any time. The testbench of slop_jpred
// compares the RTL with it. (The model of that core has no wrong paths: there
// the simple stack in jpred.h is exact.)
//
// Every instruction on its way keeps a whole copy of the calls that are open
// behind it. Going back takes that copy, so it is exact whatever the wrong path
// did, and nothing here knows how the hardware finds its entries again. Two
// limits of the hardware are part of it, because they show in the guesses:
//   - a call that has committed moves to a stack of 8, one per cycle. There the
//     ninth one deep takes the place of the first
//   - there is room for 32 calls that have not moved yet
// Each privilege level has a stack of 8 of its own, and a write to satp empties all.
// What has not moved then never does.
#ifndef SLOP_CORE_MODEL_RETURNS_H_
#define SLOP_CORE_MODEL_RETURNS_H_

#include <algorithm>
#include <cstdint>
#include <deque>
#include <vector>

struct Returns {
  struct Call { int64_t no; uint64_t to; };
  // The stack behind one instruction.
  struct View {
    std::vector<Call> calls;    // that have not returned, newest last. Those that have moved may be missing
    int64_t next = 0;           // number of the next call
    int64_t depth = 0;
  };
  struct Moving { int64_t depth; uint64_t to; };

  View now, committed;          // behind IF, and behind the last one that committed
  std::deque<Moving> moving;    // have committed, but wait for their turn
  struct Stack {
    uint64_t to[8] = {};        // 0: nothing
    int64_t depth = 0;          // when the level was left
  };
  Stack stacks[4];
  int level = 3;
  int64_t moved = 0;            // calls that are in a stack, or were

  bool Room() const { return now.next - moved < 32; }

  // Where the next return goes. 0: nobody knows.
  uint64_t Guess() const {
    if (!now.calls.empty() && now.calls.back().no >= moved) return now.calls.back().to;
    return stacks[level].to[now.depth & 7];
  }

  // IF hands over an instruction: a call, a return, or neither.
  void Hand(bool call, bool ret, uint64_t after) {
    while (!now.calls.empty() && now.calls.front().no < moved) now.calls.erase(now.calls.begin());
    if (call) {
      now.calls.push_back({now.next++, after});
      now.depth++;
    } else if (ret) {
      if (!now.calls.empty()) now.calls.pop_back();
      now.depth--;
    }
  }

  // Once per cycle, before Commit().
  void Move() {
    if (moving.empty()) return;
    stacks[level].to[moving.front().depth & 7] = moving.front().to;
    moving.pop_front();
    moved++;
  }
  // An instruction commits. behind: `now` after Hand() for it.
  void Commit(const View& behind, bool call) {
    committed = behind;
    if (call) moving.push_back({behind.depth, behind.calls.back().to});
  }
  // The first cycle of another level, or with another satp: behind Move(). Nothing is
  // on its way, so `now` is `committed`.
  void Enter(int new_level, bool satp) {
    stacks[level].depth = committed.depth;
    level = new_level;
    if (satp)
      for (Stack& s : stacks) std::fill(s.to, s.to + 8, 0);
    moving.clear();
    moved = committed.next;
    committed.calls.clear();
    committed.depth = stacks[level].depth;
    now = committed;
  }
};

#endif  // SLOP_CORE_MODEL_RETURNS_H_
