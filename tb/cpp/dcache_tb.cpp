// Unit testbench for slop_dcache (L1 D$, write-back +
// write-allocate) against a golden flat memory.
//
// Build geometry (sim/Makefile): 4 sets of 32-byte lines and 1, 2, 4
// or 8 ways (WAYS), so a small address pool forces constant conflict
// misses, dirty evictions and clean-victim refills. Cacheable
// windows: C0 = [0x1000, 0x3000), C1 = [2^55, 2^56) (all tag bits toggle);
// the pool also holds I/O addresses outside both windows.
//
// Each phase drives a random mix of loads, stores (random lane
// masks), CLEANs and I/O accesses through the core-side
// valid/ready port under a different bus timing profile
// (latency, inter-beat gaps, req_ready backpressure) and with
// random request spacing, including requests presented while
// the cache is still busy (req_ready low). Checks:
//   - every load returns the golden (architectural) word;
//   - exactly one response per request, in the accept cycle only
//     when req_fast_i allows it (look-ahead hits);
//   - a LOOK is answered in the accept cycle or not at all, never for a
//     line that is not there, and then changes nothing;
//   - look-ahead hints (pre_*) that are right, wrong, stale, of the
//     other kind (load/store) or missing never change an answer;
//   - the bus carries exactly the transactions that a model of the
//     tags (Tags, below) expects, in that order: a refill, then the
//     dirty line it replaced, then whatever the next request needs;
//     device accesses as single beats with their address, lanes and
//     data; CLEAN's write-backs set by set. The cache_en strap = 0
//     phase makes everything I/O;
//   - a refill never reads a line whose last stores are not in
//     memory yet, and a write-back carries the line as it was when
//     it had to go;
//   - nobody waits for a write-back who does not need the bus: hits,
//     and the request whose miss caused it;
//   - after every CLEAN the bus is quiet and the bus-side memory
//     equals the golden memory for every cacheable address.
// The reset also falls in the middle of refills and write-backs.
// At the end the testbench lists what happened while a line was in
// the write-back buffer and what each way did, and fails if one of the
// cases never did.
#include "Vslop_dcache.h"
#include "verilated.h"
#include "verilated_cov.h"
#include "mbus_model.h"

#include <cstdint>
#include <cstdio>
#include <deque>
#include <map>
#include <memory>
#include <optional>
#include <random>
#include <string>
#include <vector>

namespace {
constexpr int kSets = 4, kWays = WAYS, kLineBytes = 32;
constexpr uint64_t kC0Base = 0x1000, kC0Size = 0x2000;
// C1 is the upper half of the 56-bit PA space so random lines
// in it toggle every tag bit.
constexpr uint64_t kC1Base = 0x0080000000000000ULL, kC1Size = 0x0080000000000000ULL;
constexpr int kOpLoad = 0, kOpStore = 1, kOpClean = 2, kOpLook = 3;

bool Cacheable(uint64_t a) {
  return (a >= kC0Base && a - kC0Base < kC0Size) ||
         (a >= kC1Base && a - kC1Base < kC1Size);
}

struct Mem {
  std::map<uint64_t, uint64_t> w;  // aligned word -> value
  uint64_t Get(uint64_t a) const {
    const auto it = w.find(a & ~7ull);
    return it == w.end() ? 0x5A5A0000ULL ^ (a & ~7ull) : it->second;
  }
  void Put(uint64_t a, uint8_t be, uint64_t d) {
    uint64_t v = Get(a);
    for (int i = 0; i < 8; ++i) {
      if (be >> i & 1) {
        v = (v & ~(0xFFull << (8 * i))) | (d & (0xFFull << (8 * i)));
      }
    }
    w[a & ~7ull] = v;
  }
};

struct Req {
  int op;
  uint64_t addr, wdata;
  uint8_t be;
};

// One transaction the bus should see. A victim is written back behind
// the refill that replaced it.
struct Txn {
  bool write, victim;
  uint64_t addr;
  uint8_t be;
  std::vector<uint64_t> data;  // one word per beat
  size_t sent = 0;             // request beats so far
};

// Which lines the cache holds. An empty way is filled first, else the first
// way that was not used since its bit was cleared. If there is none, all bits
// of the set are cleared and way 0 is filled.
struct Tags {
  struct Line { bool valid = false, dirty = false, used = false; uint64_t addr = 0; int way = 0; };
  Line line[kSets][kWays];
  Line* Find(uint64_t a) {
    for (Line& l : line[a / kLineBytes % kSets])
      if (l.valid && l.addr == a / kLineBytes * kLineBytes) return &l;
    return nullptr;
  }
  // Puts the line in and returns the one that was there.
  Line Fill(uint64_t a) {
    Line* set = line[a / kLineBytes % kSets];
    int w = 0;
    while (w < kWays && set[w].valid) w++;
    if (w == kWays) {
      for (w = 0; w < kWays && set[w].used;) w++;
      if (w == kWays) {
        for (int i = 0; i < kWays; i++) set[i].used = false;
        w = 0;
      }
    }
    const Line old = set[w];
    set[w] = {true, false, true, a / kLineBytes * kLineBytes, w};
    return old;
  }
};

int g_errors = 0;

// Now and then the look-ahead names the request being presented
// instead of the one after it (a core that is held).
bool dut_fast_hint(std::mt19937_64& rng) { return rng() % 8 != 0; }
#define CHECK(c, ...)                                   \
  do {                                                  \
    if (!(c)) {                                         \
      if (g_errors++ < 20) {                            \
        std::printf("FAIL line %d: ", __LINE__);        \
        std::printf(__VA_ARGS__);                       \
        std::printf("\n");                              \
      }                                                 \
    }                                                   \
  } while (0)
}  // namespace

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  const std::unique_ptr<Vslop_dcache> dut{new Vslop_dcache{&context}};
  std::mt19937_64 rng(12345);
  auto rnd = [&](uint64_t n) { return rng() % n; };

  Mem golden;   // architectural memory
  Mem busmem;   // what the bus slave holds
  auto line_of = [&](uint64_t a) {
    std::vector<uint64_t> words;
    for (int b = 0; b < kLineBytes; b += 8) words.push_back(golden.Get(a + b));
    return words;
  };
  // How often each case came up. Those with a line in the write-back
  // buffer are counted twice: "sent" is still going out, "ack" waits for
  // the acknowledgement.
  std::map<std::string, long> seen;
  for (const char* what : {"load hit", "store hit", "load of the old line", "store to the old line",
                           "miss, dirty victim", "miss, clean victim", "device load",
                           "device store", "clean", "look"})
    for (const char* when : {"sent", "ack"}) seen[std::string(when) + ": " + what] = 0;
  for (const char* what : {"refill", "write-back", "acknowledgement"})
    seen[std::string("reset during ") + what] = 0;
  auto way = [](int w) { return "way " + std::to_string(w) + ": "; };
  for (int w = 0; w < kWays; w++)
    for (const char* what : {"load hit", "store hit", "load of the word in the store buffer",
                             "dirty victim", "clean victim", "written back by clean"})
      seen[way(w) + what] = 0;
  seen["victim with a store in the store buffer"] = 0;
  seen["look: the line is not there"] = 0;
  seen["look: the line is there, no answer"] = 0;
  seen["look: answer"] = 0;
  seen["first word of the new line one cycle after the request"] = 0;

  // Address pool: lines that alias onto the 4 sets (stride 4*32)
  // in both windows, more than there are ways, plus I/O addresses.
  std::vector<uint64_t> lines_fixed, lines_few;
  auto line_in = [](uint64_t base, int set, int i) { return base + (i * kSets + set) * kLineBytes; };
  for (int i = 0; i < 2 * kWays + 2; ++i) lines_fixed.push_back(line_in(kC0Base, 0, i));
  for (int i = 0; i < 2 * kWays + 1; ++i) lines_fixed.push_back(line_in(kC0Base, 1, i));
  for (int i = 0; i < kWays + 2; ++i) lines_fixed.push_back(line_in(kC1Base, 2, i));
  lines_fixed.push_back(kC0Base + kC0Size - kLineBytes);  // last cacheable line
  for (int i = 0; i < kWays + 1; ++i) lines_few.push_back(line_in(kC0Base, 0, i));
  for (int i = 0; i < kWays; ++i) lines_few.push_back(line_in(kC0Base, 1, i));
  const std::vector<uint64_t> io_fixed = {0x0, 0x800, 0x3000, 0x10000000, 0x80001000ULL,
                                    0x7FFFFFF8ULL, 0x0C200004ULL};
  // High PA bits: tag/index extraction must ignore nothing it
  // should not (all pool addresses are below 2^56).

  long checks = 0, n_load = 0, n_store = 0, n_clean = 0, n_look = 0, n_io = 0, n_fast = 0;
  for (int phase = 0; phase < 24; ++phase) {
    MbusConfig cfg;
    cfg.seed = 100 + phase;
    switch (phase % 6) {
      case 0: cfg.lat_min = 1; cfg.lat_max = 1; break;
      case 1: cfg.lat_min = 1; cfg.lat_max = 12; cfg.gap_max = 3; break;
      case 2: cfg.lat_min = 2; cfg.lat_max = 6; cfg.ready_pct = 30; break;
      case 3: cfg.lat_min = 1; cfg.lat_max = 3; cfg.gap_max = 1; cfg.ready_pct = 60; break;
      case 4: cfg.lat_min = 5; cfg.lat_max = 20; cfg.ready_pct = 90; break;
      default: cfg.lat_min = 1; cfg.lat_max = 2; cfg.gap_max = 5; cfg.ready_pct = 50; break;
    }
    // Per-phase pools: the fixed lines plus random lines far up
    // in C1, and random I/O addresses (incl. PA bits 63:56 set).
    std::vector<uint64_t> lines = lines_fixed, io = io_fixed;
    for (int i = 0; i < 4; ++i) {
      lines.push_back(kC1Base | (rng() & (kC1Size - 1) & ~uint64_t(kLineBytes - 1)));
    }
    io.push_back((rng() & (kC1Base - 1) & ~uint64_t(7)) | 0x100000);
    io.push_back((rng() | (1ULL << 63)) & ~uint64_t(31));
    const bool cache_en = phase != 5;  // one phase with the strap off
    // Later phases have few lines in two sets, so that most misses
    // meet a dirty line, often the one that was replaced just before.
    if (phase >= 12) lines = lines_few;

    bool have_req = false, pending = false, have_next = false;
    Req next{};
    Req cur{};
    int idle = 0;
    int ops_left = 3000;
    long cyc = 0;
    // The bus: what it should carry, the front being under way.
    std::deque<Txn> expect;
    Tags tags;
    std::optional<MbusModel> bus;
    long accept_cyc = 0, request_cyc = 0, fill_cyc = 0;  // the last one of each
    bool hit = false;                 // the request under way hits
    uint64_t store_addr = 0;          // of the last request, if it was a store
    uint64_t old_word = 0;            // what the store under way overwrote
    uint64_t gone = 0;                // the last dirty victim

    // Reset: whatever only the cache held is lost.
    auto reset = [&] {
      dut->clk_i = 0;
      dut->rst_ni = 0;
      dut->cache_en_i = cache_en;
      dut->req_valid_i = 0;
      dut->bus_req_ready_i = 0;
      dut->bus_rsp_valid_i = 0;
      dut->eval();
      dut->clk_i = 1;
      dut->eval();
      dut->clk_i = 0;
      dut->rst_ni = 1;
      dut->eval();
      bus.emplace(
          cfg, [&](uint64_t a, uint8_t, bool, bool) { return busmem.Get(a); },
          [&](uint64_t a, uint8_t be, uint64_t d) { busmem.Put(a, be, d); });
      cfg.seed += 1000;
      golden = busmem;
      tags = {};
      expect.clear();
      have_req = pending = false;
      store_addr = 0;
    };
    reset();
    while (ops_left > 0 || have_next || have_req || pending) {
      if (rnd(200) == 0 && ops_left > 1 && !expect.empty() && expect[0].sent != 0 &&
          expect[0].data.size() > 1) {
        const Txn& t = expect[0];
        if (!t.write) seen["reset during refill"]++;
        else if (t.sent < t.data.size()) seen["reset during write-back"]++;
        else seen["reset during acknowledgement"]++;
        reset();
      }
      if (++cyc > 2000000) {
        CHECK(false, "phase %d hang", phase);
        break;
      }
      // New request? (Allowed while the previous response is
      // arriving: the request then waits for req_ready.)
      if (have_next && !have_req && idle == 0) {
        cur = next;
        have_req = true;
        have_next = false;
        idle = int(rnd(3)) * int(rnd(2));
      }
      if (!have_next && ops_left > 0) {
        Req& cur = next;
        const int r = int(rnd(100));
        const bool last = ops_left == 1;
        if (last || r < (phase < 12 ? 4 : 1)) {
          cur = {kOpClean, 0, 0, 0};
        } else if (r < 14) {
          cur.op = rnd(2) ? kOpStore : kOpLoad;
          cur.addr = io[rnd(io.size())] + (rnd(2) ? 0 : 8 * rnd(4));
          cur.be = uint8_t(1u << rnd(8));
          cur.wdata = rng();
        } else {
          cur.op = (r < 45) ? kOpLoad : (r < 55) ? kOpLook : kOpStore;
          // Half of the accesses stay on the previous one's line, so
          // buffered stores meet loads of the same and nearby words.
          static uint64_t line = lines[0];
          if (rnd(2) || !Cacheable(line)) {
            line = lines[rnd(lines.size())];
            if (phase >= 12 && gone != 0 && rnd(3) == 0) line = gone;
          }
          cur.addr = line + 8 * rnd(kLineBytes / 8);
          const int sz = int(rnd(4));
          const int lane = int(rnd(8)) & ~((1 << sz) - 1);
          cur.be = (sz == 3) ? 0xFF : uint8_t(((1u << (1 << sz)) - 1) << lane);
          if (rnd(8) == 0) cur.be = uint8_t(rng());  // arbitrary lanes
          cur.addr |= uint64_t(lane);
          cur.wdata = rng();
        }
        have_next = true;
        --ops_left;
      }
      if (idle > 0 && !have_req) --idle;
      // Look-ahead: mostly the next request, as the core drives it; at
      // times nothing, or an unrelated access.
      const int pr = int(rnd(10));
      const Req& pq = (have_req && !dut_fast_hint(rng)) ? cur : next;
      dut->pre_valid_i = pr < 9;
      dut->pre_addr_i = uint16_t((pr < 8 ? pq.addr : rng()) & 0xFFF);
      dut->pre_load_i = (rnd(16) == 0) ? rnd(2) : (pq.op == kOpLoad || pq.op == kOpLook);
      dut->req_may_i = (have_req && cur.op != kOpLook) || rnd(8) == 0;
      dut->req_fast_i = rnd(8) != 0;
      dut->req_valid_i = have_req;
      dut->req_addr_i = cur.addr;
      dut->req_op_i = cur.op;
      dut->req_wdata_i = cur.wdata;
      dut->req_be_i = cur.be;
      dut->clk_i = 0;
      MbusDrive(&*bus, dut.get());
      dut->eval();

      const bool fire = have_req && dut->req_ready_o;
      CHECK(pending || !have_req || fire, "phase %d the cache is idle and takes no request", phase);
      // Sample the bus beat before the edge.
      const MbusModel::Req br = MbusSample(dut.get());
      static Req inflight;
      static uint64_t expect_load;
      // The accept comes first: its response may be in this cycle.
      if (fire) {
        CHECK(!pending, "request accepted while one is outstanding");
        inflight = cur;
        pending = true;
        const bool c = cache_en && Cacheable(cur.addr);
        const bool store = cur.op == kOpStore;
        // The victim of an earlier miss that is still on its way.
        std::string when, what;
        if (!expect.empty()) {
          CHECK(expect.size() == 1 && expect[0].victim, "more than a victim left on the bus");
          when = expect[0].sent < expect[0].data.size() ? "sent: " : "ack: ";
        }
        hit = false;
        if (cur.op == kOpLook) {
          what = "look";
          ++n_look;
          Tags::Line* l = c ? tags.Find(cur.addr) : nullptr;
          pending = hit = dut->rsp_valid_o;  // now or never
          expect_load = golden.Get(cur.addr);
          CHECK(l || !hit, "phase %d look at 0x%llx is answered without the line", phase,
                (unsigned long long)cur.addr);
          if (l && hit) l->used = true;
          seen[hit ? "look: answer" : l ? "look: the line is there, no answer"
                                        : "look: the line is not there"]++;
        } else if (cur.op == kOpClean) {
          ++n_clean;
          what = "clean";
          for (auto& set : tags.line)
            for (Tags::Line& l : set) {
              if (l.valid && l.dirty) {
                expect.push_back({true, false, l.addr, 0xFF, line_of(l.addr)});
                seen[way(l.way) + "written back by clean"]++;
              }
              l.dirty = false;
            }
        } else {
          ++(store ? n_store : n_load);
          if (!c) {
            ++n_io;
            what = store ? "device store" : "device load";
            expect.push_back({store, false, cur.addr, cur.be, {cur.wdata}});
          } else if (Tags::Line* l = tags.Find(cur.addr)) {
            hit = true;
            l->used = true;
            what = store ? "store hit" : "load hit";
            seen[way(l->way) + what]++;
            if (!store && store_addr / 8 == cur.addr / 8 && store_addr != 0)
              seen[way(l->way) + "load of the word in the store buffer"]++;
          } else {
            const uint64_t line = cur.addr / kLineBytes * kLineBytes;
            const bool again = !expect.empty() && expect[0].addr == line;
            expect.push_back({false, false, line, 0xFF, line_of(line)});
            const Tags::Line old = tags.Fill(cur.addr);
            const bool dirty = old.valid && old.dirty;
            if (old.valid) seen[way(old.way) + (dirty ? "dirty victim" : "clean victim")]++;
            if (dirty) gone = old.addr;
            if (dirty) expect.push_back({true, true, old.addr, 0xFF, line_of(old.addr)});
            if (dirty && store_addr / kLineBytes * kLineBytes == old.addr)
              seen["victim with a store in the store buffer"]++;
            what = dirty ? "miss, dirty victim" : "miss, clean victim";
            if (again && !when.empty())
              seen[when + (store ? "store to the old line" : "load of the old line")]++;
          }
          old_word = golden.Get(cur.addr);
          expect_load = old_word;
          if (store) golden.Put(cur.addr, cur.be, cur.wdata);
          if (store && c) tags.Find(cur.addr)->dirty = true;
        }
        if (!when.empty()) seen[when + what]++;
        store_addr = (store && c) ? cur.addr : 0;
        accept_cyc = cyc;
        have_req = false;
      }
      // Response for the outstanding request.
      if (dut->rsp_valid_o) {
        CHECK(pending, "response with nothing outstanding");
        if (fire) {
          CHECK(dut->req_fast_i, "response in the accept cycle without req_fast_i");
          CHECK(inflight.op != kOpClean && cache_en && Cacheable(inflight.addr),
                "phase %d same-cycle response to an uncached access", phase);
          ++n_fast;
        }
        // Only the bus is slow: a hit takes 2 cycles at most, a miss as
        // many after the last word (one more each with SRAM_OREG).
        if (hit) CHECK(cyc - accept_cyc <= 2, "phase %d hit after %ld cycles", phase, cyc - accept_cyc);
        else if (inflight.op != kOpClean && cache_en && Cacheable(inflight.addr))
          CHECK(cyc - fill_cyc <= 3, "phase %d miss answered %ld cycles after the line", phase,
                cyc - fill_cyc);
        pending = false;
      }
      if (dut->rsp_valid_o && (inflight.op == kOpLoad || inflight.op == kOpLook)) {
        CHECK(dut->rsp_rdata_o == expect_load,
              "phase %d load 0x%llx got 0x%016llx want 0x%016llx", phase,
              (unsigned long long)inflight.addr,
              (unsigned long long)dut->rsp_rdata_o,
              (unsigned long long)expect_load);
        ++checks;
      }
      if (dut->rsp_valid_o && inflight.op == kOpClean) {
        // Memory must now be up to date for every line.
        for (uint64_t l : lines) {
          for (int b = 0; b < kLineBytes; b += 8) {
            CHECK(busmem.Get(l + b) == golden.Get(l + b),
                  "phase %d clean: 0x%llx bus 0x%016llx golden 0x%016llx",
                  phase, (unsigned long long)(l + b),
                  (unsigned long long)busmem.Get(l + b),
                  (unsigned long long)golden.Get(l + b));
            ++checks;
          }
        }
        CHECK(expect.empty(), "phase %d clean: %zu transactions left", phase, expect.size());
      }
      // The bus against the front of the list.
      if (dut->bus_rsp_valid_i) {
        CHECK(!expect.empty() && expect[0].sent != 0, "answer to nothing");
        const bool line = !expect.empty() && !expect[0].write && expect[0].data.size() > 1;
        if (line && cyc == request_cyc + 1)
          seen["first word of the new line one cycle after the request"]++;
        if (line) fill_cyc = cyc;
        if (dut->bus_rsp_last_i && !expect.empty()) expect.pop_front();
      }
      if (br.fire) {
        Txn* t = expect.empty() ? nullptr : &expect[0];
        CHECK(t && t->sent < (t->write ? t->data.size() : 1) && br.write == t->write &&
                  br.addr == t->addr + 8 * t->sent && br.be == t->be &&
                  br.len == t->data.size() - 1 && (!t->write || br.wdata == t->data[t->sent]),
              "phase %d bus: %s 0x%llx len %d be %02x data 0x%016llx not expected", phase,
              br.write ? "write" : "read", (unsigned long long)br.addr, br.len, br.be,
              (unsigned long long)br.wdata);
        ++checks;
        // A line that is read must be up to date in memory, but for the
        // store that asks for it.
        if (t && !br.write && br.len != 0) {
          for (int b = 0; b < kLineBytes; b += 8) {
            const uint64_t a = br.addr + b;
            const bool own = inflight.op == kOpStore && a == (inflight.addr & ~7ull);
            CHECK(busmem.Get(a) == (own ? old_word : golden.Get(a)),
                  "phase %d refill of 0x%llx before its stores are in memory", phase,
                  (unsigned long long)a);
            ++checks;
          }
        }
        request_cyc = cyc;
        if (t) t->sent++;
      }
      dut->clk_i = 1;
      dut->eval();
      bus->Edge(br);
    }
  }
  if (n_fast == 0) seen.erase("look: answer");  // SRAM_OREG: never in the accept cycle
  for (const auto& [what, n] : seen) {
    if (what.rfind("way", 0) != 0) std::printf("  %-60s %ld\n", what.c_str(), n);
    CHECK(n != 0, "never happened: %s", what.c_str());
  }
  std::printf("dcache_tb: %ld checks, %ld loads, %ld stores, %ld cleans, %ld looks, %ld I/O, "
              "%ld same-cycle hits, %d errors\n",
              checks, n_load, n_store, n_clean, n_look, n_io, n_fast, g_errors);
  dut->final();
  if (const char* cov = std::getenv("COV_FILE")) context.coveragep()->write(cov);
  if (g_errors != 0) {
    std::printf("DCACHE TB FAIL\n");
    return 1;
  }
  std::printf("DCACHE TB PASS\n");
  return 0;
}
