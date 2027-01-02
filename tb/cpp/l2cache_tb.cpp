// Unit testbench for slop_l2cache (#160, #178): a random mbus master in the
// place of the SoC, mbus_model.h in the place of memory, and two
// references that share nothing with the RTL:
//   - a flat memory: what every read must return;
//   - a model of what is cached (RefCache): which request hits, which
//     line leaves, and so every transaction the cache may send to memory.
//
// Traffic: line reads (data and instructions) and line writes like the L1
// caches, up to 4 reads open; single beats with random lanes like uncached
// accesses, atomics (a single read and then a write of the same word), all of them on a
// few sets so that lines are evicted all the time, at the first and last
// line of the window and outside it (also 2^k above a cached line).
// At random moments: flush_i, for a while or as a short pulse; en_i off
// and on; and a reset, after which the arrays hold random tags and data
// (they start that way too: UltraRAM has no initial value). While the
// cache is flushed the "host" changes memory. Bubbles, latency, gaps and
// back-pressure on both sides change with the phase.
//
// Checks:
//   - read data, number of response beats, rsp_last, no response without
//     a request, none for a written line; an uncontended hit's first beat
//     5 + DATA_LAT cycles after the request. Of a line that is written while it is on its
//     way each word may come old or new;
//   - every transaction to memory is one that the model expects, with the
//     right address, length, lanes, req_inst and data, and stays stable
//     while memory is not ready;
//   - with flushed_o the memory holds everything and no request is taken;
//   - switched off, requests pass in the same cycle; a flush ends, although
//     the next read is always there;
//   - hits_o, misses_o and wbacks_o equal the model's counts.
// At the end every line of the cache is written, read back without any
// access to memory, and flushed. Then four cold lines must reach memory
// before any answer, including when a flush starts with all four open.
//
// Usage: l2cache_tb [ops per phase] [seed]
#include "Vslop_l2cache.h"
#include "Vslop_l2cache___024root.h"
#include "mbus_model.h"
#include "verilated.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <memory>
#include <random>
#include <set>
#include <unordered_map>
#include <vector>

namespace {
// Must match the build's -G overrides (sim/Makefile l2cache).
constexpr uint64_t kBase = 0x80000000ULL;     // MEM_BASE
constexpr uint64_t kSize = 0x1400000000ULL;   // MEM_SIZE: the F2's 80 GiB
constexpr uint64_t kLines = uint64_t(L2_KIB) * 16;
constexpr uint64_t kSets = kLines / L2_WAYS;

int g_errors = 0;
unsigned long long U(uint64_t v) { return static_cast<unsigned long long>(v); }
#define CHECK(c, ...)                              \
  do {                                             \
    if (!(c)) {                                    \
      std::printf("FAIL cycle %llu line %d: ", U(g_cycle), __LINE__); \
      std::printf(__VA_ARGS__);                    \
      std::printf("\n");                           \
      if (++g_errors >= 10) std::exit(1);          \
    }                                              \
  } while (0)
uint64_t g_cycle = 0;

bool InWindow(uint64_t a) { return a >= kBase && a - kBase < kSize; }

// Flat memory; a word nobody wrote has a value made from its address.
struct Mem {
  std::unordered_map<uint64_t, uint64_t> w;
  uint64_t Get(uint64_t a) const {
    const auto it = w.find(a >> 3);
    return it != w.end() ? it->second : (a >> 3) * 0x9E3779B97F4A7C15ULL;
  }
  void Put(uint64_t a, uint8_t be, uint64_t d) {
    uint64_t v = Get(a);
    for (int i = 0; i < 8; ++i) {
      if (be >> i & 1) v = (v & ~(0xFFULL << 8 * i)) | (d & (0xFFULL << 8 * i));
    }
    w[a >> 3] = v;
  }
};

// Which lines are cached. Victim: the first empty way, else go to the
// half whose last use is older until one way is left.
struct RefCache {
  struct Way {
    bool valid = false, dirty = false;
    uint64_t line = 0, used = 0;
  };
  std::vector<Way> ways = std::vector<Way>(kLines);
  uint64_t time = 0, hits = 0, misses = 0, wbacks = 0;

  Way* Set(uint64_t line) { return &ways[(line >> 6) % kSets * L2_WAYS]; }
  Way* Find(uint64_t line) {
    Way* s = Set(line);
    for (int w = 0; w < L2_WAYS; ++w) {
      if (s[w].valid && s[w].line == line) return &s[w];
    }
    return nullptr;
  }
  Way* Victim(uint64_t line) {
    Way* s = Set(line);
    for (int w = 0; w < L2_WAYS; ++w) {
      if (!s[w].valid) return &s[w];
    }
    auto older = [](const Way& a, const Way& b) { return a.used < b.used; };
    for (int half = L2_WAYS / 2; half >= 1; half /= 2) {
      const uint64_t left = std::max_element(s, s + half, older)->used;
      const uint64_t right = std::max_element(s + half, s + 2 * half, older)->used;
      if (right < left) s += half;
    }
    return s;
  }
  void Clear() {
    for (Way& w : ways) w = Way{};
  }
};

struct Op {
  bool write, line, inst;
  uint64_t addr;
  uint8_t be;
  std::array<uint64_t, 8> data;
};
// A read whose answer is not complete.
struct Read {
  uint64_t addr;
  bool line, uncontended_hit;
  uint64_t at;          // cycle of the request
  uint64_t hits, misses;  // counts through this request
  int beats;            // answered so far
  std::vector<uint64_t> words[8];   // what each may be
};
// A transaction the cache has to send to memory.
struct Txn {
  bool write, line, inst;
  uint64_t addr;
  uint8_t be;
  bool wback;   // data: the reference memory, else these
  std::array<uint64_t, 8> data;
};
}  // namespace

int main(int argc, char** argv) {
  const long ops_per_phase = argc > 1 ? std::atol(argv[1]) : 3000;
  const uint64_t seed = argc > 2 ? std::strtoull(argv[2], nullptr, 0) : 1;
  VerilatedContext context;
  context.randReset(2);   // random initial contents, registers and arrays
  context.randSeed(int(seed));
  const std::unique_ptr<Vslop_l2cache> dut{new Vslop_l2cache{&context}};
  std::mt19937_64 rng(seed * 7919);
  auto rnd = [&](uint64_t n) { return rng() % n; };
  auto one_in = [&](uint64_t n) { return rng() % n == 0; };
  auto& tag_mem = dut->rootp->slop_l2cache__DOT__u_tag__DOT__mem_q;
  auto& data_mem = dut->rootp->slop_l2cache__DOT__u_data__DOT__mem_q;

  Mem golden, memory;  // golden: with every write from the request on
  RefCache ref;
  std::deque<Txn> expect;
  std::set<uint64_t> touched;   // lines inside the window

  // Lines on three sets (the first, the last, one between) with more tags
  // than ways, the window's edges, and lines outside the window: just
  // below and above it, and far above cached ones.
  std::vector<uint64_t> lines, outside;
  for (uint64_t set : {uint64_t(0), kSets - 1, kSets / 2}) {
    for (int t = 0; t < 2 * L2_WAYS; ++t) {
      const uint64_t tag = t < L2_WAYS ? uint64_t(t) : rnd(kSize / 64 / kSets);
      lines.push_back(kBase + (tag * kSets + set) * 64);
    }
  }
  lines.push_back(kBase + kSize - 64);
  // Lines that differ from the first one in a single bit of the tag.
  for (uint64_t bit = kSets * 64; bit < kSize; bit *= 2) {
    if (InWindow(lines[0] ^ bit)) lines.push_back(lines[0] ^ bit);
  }
  for (uint64_t l : {lines[0], lines[1], lines[size_t(L2_WAYS) * 2]}) {
    for (int bit = 37; bit < 64; bit += 5) outside.push_back(l | (1ULL << bit));
  }
  outside.push_back(kBase - 64);
  outside.push_back(kBase + kSize);

  long n_ops = 0, n_flush = 0, n_off_ops = 0, n_reset = 0, n_amo = 0;
  std::unique_ptr<MbusModel> bus;
  MbusConfig cfg;
  auto new_bus = [&]() {
    bus.reset(new MbusModel(
        cfg, [&](uint64_t a, uint8_t, bool, bool) { return memory.Get(a); },
        [&](uint64_t a, uint8_t be, uint64_t d) { memory.Put(a, be, d); }));
  };

  // The request in progress; the reads that are open.
  Op op{};
  bool offered = false, active = false, decided = false, op_hit = false, op_off = false;
  int beat = 0;
  uint64_t accepted_at = 0, read_word = 0, open_4 = 0, beside = 0;
  std::deque<Read> owed;
  // The transaction in progress on the memory side.
  Txn txn{};
  int txn_beat = 0;
  bool txn_open = false, was_flushed = false;
  uint64_t mem_txns = 0;
  int bubble_pct = 0;

  auto compare = [&](const char* when) {
    for (uint64_t l : touched) {
      for (int b = 0; b < 8; ++b) {
        CHECK(memory.Get(l + 8 * b) == golden.Get(l + 8 * b), "%s: memory at 0x%llx is stale",
              when, U(l + 8 * b));
      }
    }
  };

  auto count = [&](const Read* through = nullptr) {
    // The model decides at acceptance. By a response the RTL must have
    // counted at least that far. Only the newest lookup can still wait
    // for its tag or an older fill. With no younger request this is exact.
    const uint64_t hits = through ? through->hits : ref.hits;
    const uint64_t misses = through ? through->misses : ref.misses;
    CHECK(hits <= dut->hits_o && dut->hits_o <= ref.hits &&
          misses <= dut->misses_o && dut->misses_o <= ref.misses &&
          (ref.hits - dut->hits_o) + (ref.misses - dut->misses_o) <= 1,
          "counters %llu/%llu, expected %llu/%llu through %llu/%llu",
          U(dut->hits_o), U(dut->misses_o), U(hits), U(misses), U(ref.hits), U(ref.misses));
  };

  // One clock cycle.
  auto cycle = [&]() {
    // SoC side. A beat on offer stays; otherwise maybe a bubble.
    if (offered && !dut->s_req_valid_i && int(rnd(100)) >= bubble_pct) {
      dut->s_req_valid_i = 1;
      dut->s_req_addr_i = op.addr + 8 * uint64_t(beat);
      dut->s_req_write_i = op.write;
      dut->s_req_len_i = op.line ? 7 : 0;
      dut->s_req_wdata_i = op.data[beat];
      dut->s_req_be_i = op.be;
      dut->s_req_last_i = !op.write || !op.line || beat == 7;
      dut->s_req_inst_i = op.inst;
    }
    const auto d = bus->Outputs();
    dut->m_req_ready_i = d.req_ready;
    dut->m_rsp_valid_i = d.rsp_valid;
    dut->m_rsp_rdata_i = d.rsp_rdata;
    dut->m_rsp_last_i = d.rsp_last;
    dut->clk_i = 0;
    dut->eval();

    MbusModel::Req m{};
    m.valid = dut->m_req_valid_o;
    m.fire = m.valid && d.req_ready;
    m.write = dut->m_req_write_o;
    m.last = dut->m_req_last_o;
    m.inst = dut->m_req_inst_o;
    m.addr = dut->m_req_addr_o;
    m.wdata = dut->m_req_wdata_o;
    m.be = dut->m_req_be_o;
    m.len = dut->m_req_len_o;
    const bool s_fire = dut->s_req_valid_i && dut->s_req_ready_o;

    if (dut->flushed_o) {
      CHECK(!dut->s_req_ready_o && !m.valid, "flushed, but not closed");
      CHECK(!active && owed.empty() && expect.empty(), "flushed with a request in progress");
    }
    if (dut->flushed_o && !was_flushed) {
      for (const auto& w : ref.ways) CHECK(!w.valid || !w.dirty, "flushed, 0x%llx never written back", U(w.line));
      compare("flushed");
      CHECK(dut->wbacks_o == ref.wbacks, "wbacks_o %llu, expected %llu", U(dut->wbacks_o), U(ref.wbacks));
      count();
      ref.Clear();
    }
    was_flushed = dut->flushed_o;

    // First beat of a request: what must happen now? Switched off, it is
    // on offer to memory before anybody takes it.
    const bool passed_on = dut->s_req_valid_i && m.valid && !txn_open && expect.empty() &&
                           m.addr == dut->s_req_addr_i && m.write == op.write && m.wdata == op.data[beat];
    if (beat == 0 && !decided && (s_fire || passed_on)) {
      decided = true;
      op_off = passed_on;
      CHECK(!dut->flush_i && dut->en_i == !op_off, "request taken by the wrong path (en %d flush %d)",
            dut->en_i, dut->flush_i);
      const bool in = InWindow(op.addr);
      const uint64_t line = op.addr & ~63ULL;
      if (in) touched.insert(line);
      op_hit = false;
      if (op_off || !in) {
        expect.push_back({op.write, op.line, op.inst, op.addr, op.be, false, op.data});
      } else {
        RefCache::Way* w = ref.Find(line);
        op_hit = w != nullptr;
        ++(op_hit ? ref.hits : ref.misses);
        if (!op_hit && !op.line) {
          expect.push_back({op.write, false, op.inst, op.addr, op.be, false, op.data});
        } else if (!op_hit) {
          w = ref.Victim(line);
          if (!op.write) expect.push_back({false, true, op.inst, line, 0xFF, false, {}});
          if (w->valid && w->dirty) {
            expect.push_back({true, true, false, w->line, 0xFF, true, {}});
            ++ref.wbacks;
          }
          *w = {true, false, line, 0};
        }
        if (w != nullptr) {
          w->used = ++ref.time;
          w->dirty |= op.write;
        }
      }
      n_off_ops += op_off;
    }
    if (s_fire && beat == 0) {
      active = op.write;
      accepted_at = g_cycle;
      beside += op.write && !owed.empty();
    }

    // Memory side.
    if (m.valid && !txn_open) {
      if (expect.empty()) {
        // Only a flush may write back without a request.
        RefCache::Way* w = ref.Find(m.addr & ~63ULL);
        CHECK(m.write && m.len == 7 && w && w->dirty && !active && owed.empty(),
              "unexpected transaction to memory: write %d addr 0x%llx len %d", m.write, U(m.addr), m.len);
        if (w) w->dirty = false;
        ++ref.wbacks;
        txn = {true, true, false, m.addr, 0xFF, true, {}};
      } else {
        txn = expect.front();
        expect.pop_front();
      }
      txn_open = true;
      txn_beat = 0;
      ++mem_txns;
    }
    if (m.valid) {
      const bool same = m.write == txn.write && m.addr == txn.addr + 8 * uint64_t(txn_beat) &&
                        m.len == (txn.line ? 7 : 0) && m.be == txn.be && m.inst == txn.inst &&
                        m.last == (!txn.write || !txn.line || txn_beat == 7);
      CHECK(same, "memory request: write %d addr 0x%llx len %d be %02x inst %d last %d, expected write %d "
            "addr 0x%llx line %d be %02x inst %d beat %d", m.write, U(m.addr), m.len, m.be, m.inst, m.last,
            txn.write, U(txn.addr), txn.line, txn.be, txn.inst, txn_beat);
      if (m.write) {
        const uint64_t want = txn.wback ? golden.Get(m.addr) : txn.data[txn_beat & 7];
        CHECK(m.wdata == want, "write to 0x%llx: 0x%llx, expected 0x%llx", U(m.addr), U(m.wdata), U(want));
      }
    }
    if (m.fire) {
      ++txn_beat;
      if (m.last) txn_open = false;
    }

    // Responses to what was accepted before this cycle.
    if (dut->s_rsp_valid_o && !owed.empty()) {
      Read& r = owed.front();
      CHECK(dut->s_rsp_last_o == (r.beats == (r.line ? 7 : 0)), "rsp_last on beat %d", r.beats);
      const std::vector<uint64_t>& may = r.words[r.beats];
      read_word = dut->s_rsp_rdata_o;
      CHECK(std::count(may.begin(), may.end(), read_word) != 0, "read 0x%llx beat %d: 0x%llx, expected 0x%llx",
            U(r.addr), r.beats, U(read_word), U(may.back()));
      if (r.uncontended_hit && r.beats == 0) {
        CHECK(g_cycle - r.at == 5 + L2_DATA_LAT, "hit answered after %llu cycles", U(g_cycle - r.at));
      }
      if (++r.beats == (r.line ? 8 : 1)) {
        count(&r);
        owed.pop_front();
      }
    } else if (dut->s_rsp_valid_o) {
      CHECK(active && !op.line && beat == 1 && dut->s_rsp_last_o, "response without a request");
      active = false;
      count();
    }

    // The accepted beat takes effect.
    if (s_fire) {
      if (op.write) {
        const uint64_t a = op.addr + 8 * uint64_t(beat);
        golden.Put(a, op.be, op.data[beat]);
        for (Read& r : owed) {
          if (a - r.addr < 64) r.words[(a - r.addr) / 8].push_back(golden.Get(a));
        }
      } else {
        owed.push_back({op.addr, op.line, op_hit && owed.empty(), g_cycle, ref.hits, ref.misses, 0, {}});
        for (int b = 0; b < (op.line ? 8 : 1); ++b) owed.back().words[b] = {golden.Get(op.addr + 8 * uint64_t(b))};
      }
      ++beat;
      if (!op.write || !op.line || beat == 8) offered = false;
      if (op.write && beat == 8) active = false;   // no answer
    }
    open_4 += owed.size() == 4;

    dut->clk_i = 1;
    dut->eval();
    bus->Edge(m);
    if (s_fire) dut->s_req_valid_i = 0;
    ++g_cycle;
  };
  auto start = [&](const Op& o) {
    op = o;
    beat = 0;
    offered = true;
    decided = false;
    ++n_ops;
  };
  auto busy = [&]() { return offered || active || !owed.empty(); };
  auto room = [&]() { return !offered && !active && owed.size() < 4 && (owed.empty() || owed.back().line); };
  auto finish = [&]() {
    for (uint64_t n = 0; busy(); ++n) {
      cycle();
      if (n > 1000 + 200 * kSets + 400 * touched.size()) {
        CHECK(false, "the request never ends");
        std::exit(1);
      }
    }
  };

  // Reset at any moment, together with the memory side, as rst_ni of
  // slop_fpga_top does. Dirty lines are lost; the arrays may be damaged.
  // Copies on the heap: 8 MiB do not fit on the stack.
  const std::vector tag_random(&tag_mem[0], &tag_mem[0] + kSets);
  const std::vector data_random(&data_mem[0], &data_mem[0] + kLines);
  auto reset = [&]() {
    dut->rst_ni = 0;
    dut->eval();
    dut->s_req_valid_i = 0;
    dut->m_rsp_valid_i = 0;
    dut->m_req_ready_i = 0;
    for (int i = 0; i < 6; ++i) {
      dut->clk_i = i & 1;
      dut->eval();
    }
    const uint64_t shift = rng();
    for (uint64_t i = 0; i < kSets; ++i) {
      if (one_in(2)) tag_mem[i] = tag_random[(i + shift) % kSets];
    }
    for (uint64_t i = 0; i < kLines; i += 1 + rnd(4)) data_mem[i] = data_random[(i + shift) % kLines];
    dut->clk_i = 0;
    dut->eval();
    dut->rst_ni = 1;
    dut->eval();
    new_bus();
    golden = memory;
    ref = RefCache{};
    expect.clear();
    owed.clear();
    offered = active = txn_open = was_flushed = false;
    ++n_reset;
  };
  auto flush = [&]() {
    dut->flush_i = 1;
    for (uint64_t n = 0;; ++n) {
      cycle();
      if (dut->flushed_o) break;
      if (n > 1000 + kSets * 8 + kLines * 200) {
        CHECK(false, "the flush never ends");
        std::exit(1);
      }
    }
    ++n_flush;
  };

  dut->en_i = 1;
  dut->flush_i = 0;
  new_bus();
  for (int phase = 0; phase < 12; ++phase) {
    cfg = MbusConfig{};
    cfg.seed = seed * 100 + uint64_t(phase);
    switch (phase % 6) {
      case 0: bubble_pct = 0; break;
      case 1: cfg.lat_max = 12; cfg.gap_max = 3; bubble_pct = 30; break;
      case 2: cfg.lat_min = 2; cfg.lat_max = 6; cfg.ready_pct = 30; cfg.open_max = 2; bubble_pct = 0; break;
      case 3: cfg.lat_max = 3; cfg.gap_max = 1; cfg.ready_pct = 60; bubble_pct = 70; break;
      case 4: cfg.lat_min = 20; cfg.lat_max = 60; cfg.ready_pct = 90; bubble_pct = 10; break;
      default: cfg.lat_max = 2; cfg.gap_max = 5; cfg.ready_pct = 10; cfg.open_max = 1; bubble_pct = 50; break;
    }
    reset();
    int flush_left = 0;
    bool amo = false;
    uint64_t last_line = lines[0];
    const uint64_t control = kSets > 1000 ? 20000 : 1500;   // mean cycles between two events
    for (long left = ops_per_phase; left > 0 || busy() || amo;) {
      if (left > 0 && !amo && !owed.empty() ? room() && one_in(2) : !busy()) {
        Op o{};
        for (uint64_t& w : o.data) w = rng();
        if (amo) {
          o = op;
          o.write = true;
          o.data[0] = read_word + 1;
          amo = false;
          ++n_amo;
        } else {
          const bool out = one_in(20);
          if (!one_in(3)) last_line = lines[rnd(lines.size())];
          o.addr = out ? outside[rnd(outside.size())] : last_line;
          o.line = rnd(100) < 70 || !owed.empty();
          o.write = rnd(100) < 45;
          o.inst = !o.write && one_in(3);
          o.be = 0xFF;
          if (!o.line) {
            const int size = int(rnd(4));
            const int lane = int(rnd(8)) & ~((1 << size) - 1);
            o.addr += 8 * rnd(8) + uint64_t(lane);
            o.be = one_in(8) ? uint8_t(rng()) : uint8_t(((1u << (1 << size)) - 1) << lane);
            amo = !o.write && !o.inst && one_in(3);
          }
          --left;
        }
        start(o);
      }
      // Flush, switch, reset.
      if (flush_left > 0) {
        if (dut->flushed_o && one_in(2)) {
          // The host writes to memory.
          const uint64_t a = *std::next(touched.begin(), long(rnd(touched.size() + 1)) % long(std::max<size_t>(touched.size(), 1)));
          const uint64_t v = rng();
          memory.Put(a + 8, 0xFF, v);
          golden.Put(a + 8, 0xFF, v);
        }
        if (--flush_left == 0) dut->flush_i = 0;
      } else if (one_in(control)) {
        dut->flush_i = 1;
        flush_left = one_in(3) ? 1 + int(rnd(4)) : int(kSets * 8 + rnd(3000));
        ++n_flush;
      }
      if (one_in(control)) dut->en_i = !dut->en_i;
      if (one_in(control * 3)) {
        reset();
        amo = false;
      }
      cycle();
      if (g_cycle - accepted_at > 400000 + kSets * 40) {
        CHECK(false, "phase %d hangs", phase);
        return 1;
      }
    }
    dut->en_i = 1;
    dut->flush_i = 0;
    flush();
    dut->flush_i = 0;
  }

  // Switched off, 4 reads always open and the next one waiting: a flush ends.
  cfg = MbusConfig{};
  cfg.lat_min = cfg.lat_max = 20;
  reset();
  dut->en_i = 0;
  for (int n = 0, limit = 0; !dut->flushed_o || limit == 0; ++n) {
    if (room()) start({false, true, false, lines[rnd(lines.size())], 0xFF, {}});
    if (!dut->flush_i && open_4 > 0 && owed.size() == 4 && n > int(kSets) + 500) {
      dut->flush_i = 1;
      limit = n + 200;
    }
    cycle();
    if (limit != 0 && n > limit) {
      CHECK(false, "switched off, the flush never ends while reads come");
      return 1;
    }
  }
  dut->flush_i = 0;
  finish();
  dut->en_i = 1;

  // The whole cache: write every line, read them all back, flush.
  cfg = MbusConfig{};
  bubble_pct = 0;
  reset();
  auto whole = [&](bool write) {
    for (uint64_t i = 0; i < kLines; ++i) {
      Op o{write, true, false, kBase + kSize / 2 + i * 64, 0xFF, {}};
      if (write) for (uint64_t& w : o.data) w = rng();
      start(o);
      finish();
    }
  };
  mem_txns = 0;
  whole(true);
  whole(false);
  CHECK(mem_txns == 0 && dut->hits_o == kLines && dut->misses_o == kLines,
        "a buffer as large as the cache does not stay in it: %llu transactions, %llu hits, %llu misses",
        U(mem_txns), U(dut->hits_o), U(dut->misses_o));
  const uint64_t from = g_cycle;
  flush();
  CHECK(mem_txns == kLines, "flush wrote %llu lines of %llu", U(mem_txns), U(kLines));
  const uint64_t full_flush = g_cycle - from;
  dut->flush_i = 0;
  cycle();
  Op o{false, false, false, kBase, 0xFF, {}};
  start(o);
  finish();
  const uint64_t empty_from = g_cycle;
  flush();
  const uint64_t empty_flush = g_cycle - empty_from;
  CHECK(open_4 != 0 && beside != 0, "there were never 4 reads open, or never a write beside one");

  // Long, fixed latency and no stalls: count actual requests accepted at
  // memory, not just requests buffered at the SoC port or passed through
  // with the cache off. The normal data and ordering checks stay active.
  dut->flush_i = 0;
  cfg.lat_min = cfg.lat_max = 64;
  reset();
  auto directed_read = [&](const Op& request) {
    CHECK(room(), "no room for a directed read");
    start(request);
    for (uint64_t n = 0; offered; ++n) {
      cycle();
      if (n > kSets + 300) {
        CHECK(false, "directed read at 0x%llx never accepted", U(request.addr));
        std::exit(1);
      }
    }
  };
  auto line_read = [&](uint64_t addr, bool inst) { directed_read({false, true, inst, addr, 0xFF, {}}); };
  auto clean_miss = [&](uint64_t addr) {
    const uint64_t before = bus->bursts();
    line_read(addr, (addr & 64) != 0);
    while (g_cycle <= accepted_at + 5 && bus->bursts() == before) cycle();
    CHECK(g_cycle == accepted_at + 6 && bus->bursts() == before + 1,
          "clean miss at 0x%llx did not launch on cycle 5", U(addr));
  };
  auto flush_and_reopen = [&]() {
    flush();
    dut->flush_i = 0;
    cycle();  // check flushed_o, counts and memory, then reopen
  };
  // The smallest legal configuration has only two distinct sets.
  constexpr unsigned open = kSets < 4 ? kSets : 4;
  clean_miss(kBase);
  const uint64_t first_beat = g_cycle - 1 + cfg.lat_min;
  for (unsigned i = 1; i < open; ++i) clean_miss(kBase + i * 64);
  CHECK(g_cycle <= first_beat && bus->bursts() == open && owed.size() == open && owed.front().beats == 0,
        "expected %u cold misses before any answer, %zu reads still open", open, owed.size());
  count();
  flush_and_reopen();
  CHECK(bus->Idle() && bus->bursts() == open && ref.misses == open, "flush lost or repeated a fill");

  // Behind a cold read, ask for the same line, another tag on its set,
  // or a resident line on a different set. Only a new tag may fetch again.
  auto pair = [&](uint64_t first, uint64_t second, uint64_t fetches) {
    const uint64_t before = bus->bursts();
    clean_miss(first);
    line_read(second, true);
    CHECK(owed.size() == 2 && owed.front().beats == 0, "second lookup waited for the first answer");
    finish();
    CHECK(bus->bursts() == before + fetches, "pair fetched %llu lines, expected %llu",
          U(bus->bursts() - before), U(fetches));
    count();
  };
  pair(kBase, kBase, 1);
  pair(kBase + 64, kBase + 64 + kSets * 64, 2);
  pair(kBase + 128, kBase, 1);
  const uint64_t filled = bus->bursts();
  for (uint64_t addr : {kBase, kBase + 64, kBase + 64 + kSets * 64, kBase + 128}) {
    line_read(addr, false);
    finish();
  }
  CHECK(bus->bursts() == filled, "a filled line did not stay in the cache");

  // A hit on set 0 must survive installs on the other sets and follow
  // their contiguous fills without a bubble. Try a whole instruction
  // line and an uncached data read of each word in the resident line.
  // The latter stresses the cache in isolation. The SoC arbiter waits
  // for all demand responses before offering a single beat.
  for (unsigned word = 0; word <= 8; ++word) {
    const bool line = word == 8;
    flush_and_reopen();
    // Every half and lane must be distinguishable even after a reset.
    for (unsigned i = 0; i < 8; ++i) {
      const uint64_t value = 0x0123456789abcdefULL ^ (0x1111111111111111ULL * i);
      memory.Put(kBase + 8 * i, 0xFF, value);
      golden.Put(kBase + 8 * i, 0xFF, value);
    }
    clean_miss(kBase);
    finish();
    clean_miss(kBase + 64);
    const uint64_t stream = g_cycle - 1 + cfg.lat_min;
    for (unsigned i = 2; i < open; ++i) clean_miss(kBase + i * 64);
    const uint64_t bursts = bus->bursts(), hits = dut->hits_o;
    if (line) line_read(kBase, true);
    else directed_read({false, false, false, kBase + word * 8, 0xFF, {}});
    CHECK(owed.size() == open && g_cycle <= stream, "hit did not start while fills were pending");
    finish();
    CHECK(bus->bursts() == bursts && dut->hits_o == hits + 1, "resident read was not a hit");
    CHECK(g_cycle == stream + 8 * (open - 1) + (line ? 8 : 1),
          "%s hit did not follow the last fill immediately", line ? "line" : "single-beat");
    line_read(kBase, true);
    finish();  // ordinary line timing and all eight words after this lane
  }

  // A line write can arrive in full while its victim lookup waits for
  // the earlier read. With DATA_LAT > 2 the dirty victim's data is not
  // ready just because the last write beat has already arrived.
  flush_and_reopen();
  auto dirty = [&](unsigned tag) {
    Op w{true, true, false, kBase + tag * kSets * 64, 0xFF, {}};
    for (int b = 0; b < 8; ++b) w.data[b] = 0xA5A5A5A5A5A5A5A5ULL ^ (w.addr + 8 * b);
    start(w);
    if (!owed.empty()) {
      for (int n = 0; n < cfg.lat_min - 1 && offered; ++n) cycle();
      CHECK(!offered && owed.size() == 1 && owed.front().beats == 0, "write did not arrive before the fill");
    }
    finish();
  };
  for (unsigned i = 0; i < L2_WAYS; ++i) dirty(i);
  const uint64_t replacement = kBase + L2_WAYS * kSets * 64;
  const uint64_t victim = ref.Victim(replacement)->line;
  const uint64_t wbacks = ref.wbacks;
  clean_miss(kBase + 64);
  dirty(L2_WAYS);
  line_read(replacement, false);
  finish();
  CHECK(dut->wbacks_o == wbacks + 1, "dirty victim was not written back exactly once");
  for (int b = 0; b < 8; ++b) {
    CHECK(memory.Get(victim + 8 * b) == golden.Get(victim + 8 * b), "dirty victim word %d is stale", b);
  }
  flush_and_reopen();
  std::printf("l2cache_tb %d KiB %d ways DATA_LAT %d: %ld requests (%ld switched off, %ld atomics), %ld flushes, "
              "%ld resets; 4 reads open %llu cycles, %llu writes beside reads; "
              "flush %llu cycles with every line dirty, %llu empty; %d errors\n",
              L2_KIB, L2_WAYS, L2_DATA_LAT, n_ops, n_off_ops, n_amo, n_flush, n_reset, U(open_4), U(beside), U(full_flush),
              U(empty_flush), g_errors);
  dut->final();
  if (g_errors != 0) {
    std::printf("L2CACHE TB FAIL\n");
    return 1;
  }
  std::printf("L2CACHE TB PASS\n");
  return 0;
}
