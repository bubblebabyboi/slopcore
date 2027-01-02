// Tag stores of the core model: caches and TLB.
#ifndef SLOP_CORE_MODEL_CACHE_H_
#define SLOP_CORE_MODEL_CACHE_H_

#include <array>
#include <cstdint>
#include <vector>

// Set-associative. A new line takes an empty way, or else the next one of a
// counter for all sets, like (with one set) the RTL's TLB. With `lately` it takes
// the first way that was not used lately, like slop_icache.sv and slop_dcache.sv
// since #176; if all were, that is forgotten, and way 0 goes.
struct Cache {
  struct Line { uint64_t tag = ~UINT64_C(0); bool dirty = false, used = false; };
  bool lately = false;
  int sets = 1, ways = 1;
  uint64_t next = 0;
  std::vector<Line> lines;
};

inline Cache MakeCache(int sets, int ways, bool lately = false) {
  Cache c;
  c.sets = sets;
  c.ways = ways;
  c.lately = lately;
  c.lines.resize(size_t(sets) * ways);
  return c;
}

inline Cache::Line* Find(Cache* c, uint64_t line) {
  Cache::Line* set = &c->lines[(line % c->sets) * c->ways];
  for (int w = 0; w < c->ways; w++)
    if (set[w].tag == line) {
      set[w].used = true;
      return &set[w];
    }
  return nullptr;
}

// Puts a line in; returns whether a dirty one was thrown out.
inline bool Insert(Cache* c, uint64_t line) {
  Cache::Line* set = &c->lines[(line % c->sets) * c->ways];
  Cache::Line* victim = nullptr;
  for (int w = c->ways - 1; w >= 0; w--)
    if (set[w].tag == ~UINT64_C(0)) victim = &set[w];
  if (!victim && c->lately) {
    for (int w = c->ways - 1; w >= 0; w--)
      if (!set[w].used) victim = &set[w];
    if (!victim) {
      for (int w = 0; w < c->ways; w++) set[w].used = false;
      victim = set;
    }
  }
  if (!victim) victim = &set[c->next++ % c->ways];
  const bool dirty = victim->dirty;
  *victim = {line, false, true};
  return dirty;
}

// 8 ways, the victim is an empty way or else pseudo-LRU, like
// rtl/fpga/slop_l2cache.sv.
struct TreeL2 {
  static constexpr int kWays = 8;
  static constexpr uint64_t kNone = ~UINT64_C(0);
  struct Set {
    std::array<uint64_t, kWays> tag;
    uint32_t older = 0;  // bit n: the older half below node n is the upper one
    Set() { tag.fill(kNone); }
  };
  std::vector<Set> sets;

  bool Access(uint64_t line) {
    Set& s = sets[line % sets.size()];
    int way = 0;
    while (way < kWays && s.tag[way] != line) way++;
    const bool hit = way < kWays;
    if (!hit) {
      for (way = 0; way < kWays && s.tag[way] != kNone;) way++;
      if (way == kWays) {
        int node = 1;
        while (node < kWays) node = 2 * node + (s.older >> node & 1);
        way = node - kWays;
      }
      s.tag[way] = line;
    }
    for (int node = way + kWays; node > 1; node /= 2) {
      const uint32_t bit = 1u << node / 2;
      s.older = node & 1 ? s.older & ~bit : s.older | bit;
    }
    return hit;
  }
};

#endif  // SLOP_CORE_MODEL_CACHE_H_
