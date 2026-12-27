// The out-of-order core behind its fetch unit (docs/OOO_DESIGN.md), as the
// predictors see it. For the testbenches of slop_ooo_fetch, and of slop_bpred
// and slop_jpred with ANY_ORDER = 1.
//
// What IF hands over waits in program order. Branches and JALR (`numbered`)
// find out in any order whether their guess was wrong, and up to two
// instructions commit per cycle, one of them numbered. As in the core:
//   - a wrong one starts fetch again behind it (resolve_t with redirect). What
//     IF hands over from then on does not run before that one has committed; an
//     older one may still turn out wrong and take over
//   - it commits at the earliest two cycles later, alone (flush_t without steer)
//   - at any time the oldest instruction may trap, be done again or be a CSR
//     access (flush_t with steer): everything that has not committed is gone
// Faster than the core can be, so that more things meet in one cycle.
#ifndef OOO_WINDOW_H_
#define OOO_WINDOW_H_

#include <cstdint>
#include <cstdio>
#include <deque>
#include <random>

// Op has: bool numbered, wrong (the guess is).
template <class Op>
struct Window {
  static constexpr int kNumbers = 16, kPlaces = 96;
  struct Item {
    Op op;
    int64_t born, found = -1;   // cycles; -1: not yet
  };
  std::deque<Item> items;       // oldest first
  std::mt19937_64 rng{0x295};
  int64_t now = 0;
  int64_t oldest = 0;           // number of the oldest one with a number, or of the next one
  int numbered = 0;             // with a number
  int steered = -1;             // item behind which fetch goes on, until it commits
  int64_t waits = 0;            // the oldest one does not commit before this cycle: a cache miss
  bool steady = false;          // no such waits, and every branch finds out at once

  // What happens in this cycle.
  bool trap = false;
  int commits = 0, wrong = -1;  // wrong: fetch starts again behind this item
  const Op* committed = nullptr;  // the one with a number
  // How often: fetch steered by an older one than before, or in the same cycle
  // as a commit; all numbers in use; traps with nothing on its way.
  long wrongs = 0, taken_over = 0, with_commit = 0, full = 0, empty_traps = 0, traps = 0;

  bool Chance(int percent) { return int(rng() % 100) < percent; }
  int64_t Next() const { return oldest + numbered; }
  int64_t Number(int item) const {
    int64_t no = oldest;
    for (int i = 0; i < item; i++) no += items[size_t(i)].op.numbered;
    return no;
  }

  // Percent per cycle: an instruction commits, a branch finds out, a trap.
  void Plan(int commit, int find, int trap_rate) {
    trap = Chance(trap_rate);
    wrong = -1;
    commits = 0;
    committed = nullptr;
    if (!steady && Chance(1)) waits = now + int64_t(rng() % 100);
    while (!trap && now >= waits && commits < 2 && commits < int(items.size()) && Chance(commit)) {
      const Item& x = items[size_t(commits)];
      if (now < x.born + 4) break;
      if (x.op.numbered && (x.found < 0 || now < x.found + 2 || committed)) break;
      if (x.op.wrong && commits) break;
      commits++;
      if (x.op.numbered) committed = &x.op;
      if (x.op.wrong) break;
    }
    // Old and young ones in turns, so that wrong guesses nest.
    if (Chance(find)) {
      const int end = steered < 0 ? int(items.size()) : steered;
      const bool up = steady || Chance(50);
      for (int k = 0; k < end; k++) {
        const int i = up ? k : end - 1 - k;
        Item& x = items[size_t(i)];
        if (!x.op.numbered || x.found >= 0 || now < x.born + 3 || !(steady || Chance(40))) continue;
        x.found = now;
        if (x.op.wrong) wrong = i;
        break;
      }
    }
    wrongs += !trap && wrong >= 0;
    taken_over += !trap && wrong >= 0 && steered >= 0;
    with_commit += !trap && wrong >= 0 && committed;
    full += numbered == kNumbers;
    traps += trap;
    empty_traps += trap && !numbered;
  }

  // The clock edge, before what IF hands over in this cycle.
  void Apply() {
    if (trap) {
      items.clear();
      numbered = 0;
      steered = -1;
    } else {
      if (wrong >= 0) {
        while (int(items.size()) > wrong + 1) {
          numbered -= items.back().op.numbered;
          items.pop_back();
        }
        steered = wrong;
      }
      for (int i = 0; i < commits; i++) {
        oldest += items.front().op.numbered;
        numbered -= items.front().op.numbered;
        items.pop_front();
      }
      if (steered >= 0) steered -= commits;
    }
    now++;
  }
  int Room() const { return kPlaces - int(items.size()); }
  void Give(const Op& op) {
    items.push_back({op, now - 1, -1});   // Apply() was before
    numbered += op.numbered;
  }

  bool Reached() const {
    std::printf("  %ld wrong guesses, %ld of them older than one before, %ld together with a commit; "
                "%ld traps, %ld with no branch on its way; %ld cycles with all numbers in use\n",
                wrongs, taken_over, with_commit, traps, empty_traps, full);
    return wrongs > 10000 && taken_over > 1000 && with_commit > 1000 && traps > 1000 &&
           empty_traps > 100 && full > 1000;
  }
};

#endif  // OOO_WINDOW_H_
