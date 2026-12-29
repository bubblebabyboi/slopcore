// Unit testbench for slop_icache (L1 I$, read-only).
//
// Build geometry (sim/Makefile): 4 sets of 32-byte lines and 1, 2, 4
// or 8 ways (WAYS), and the size that the core has (SETS, LINE_BYTES);
// cacheable C0 = 64 ways from 0x1000 on, C1 = [2^55, 2^56); I/O fetches
// elsewhere are single beats.
//
// Random fetch streams (aligned 32-bit words, both halves of
// each bus word) over a conflict-heavy line pool and I/O
// addresses, under several bus timing profiles. Memory is
// rewritten at random points ("code modified + D$ cleaned"),
// always immediately followed by an inval_i pulse (FENCE.I),
// sometimes while a refill is in flight. Checks:
//   - a fetch accepted after the last modify+inval returns the
//     current memory word; one accepted before it may return
//     the old or the new word (it was in flight);
//   - after an inval that hit a refill in flight, the refilled
//     line is not left valid (the next fetch sees new data);
//   - one response per request, never in the accept cycle;
//   - a hit accepts the next cacheable request in the cycle it
//     answers, and never an uncached one;
//   - a model of the tags (Tags, below) says before every lookup
//     whether it hits and which line has to go for a miss. Every
//     lookup is compared with it, so a wrong victim, a line that
//     survives inval_i or reset in one of the ways, or a refill of
//     a line that is there is found;
//   - code as large as the cache misses once for each line and then no more;
//   - I/O fetches are single beats with the exact address and
//     lanes, line refills are aligned full-line bursts of the line
//     that was missing.
// At the end it fails if a way never hit or never had to give up a line.
#include "Vslop_icache.h"
#include "verilated.h"
#include "verilated_cov.h"
#include "mbus_model.h"

#include <cstdint>
#include <cstdio>
#include <map>
#include <memory>
#include <random>
#include <string>
#include <vector>

namespace {
#ifndef SETS
#define SETS 4
#define LINE_BYTES 32
#endif
constexpr int kSets = SETS, kWays = WAYS, kLineBytes = LINE_BYTES;
constexpr uint64_t kC0Base = 0x1000, kC0Size = 64 * kSets * kLineBytes;
// C1 is the upper half of the 56-bit PA space so random lines
// in it toggle every tag bit.
constexpr uint64_t kC1Base = 0x0080000000000000ULL, kC1Size = 0x0080000000000000ULL;
bool Cacheable(uint64_t a) {
  return (a >= kC0Base && a - kC0Base < kC0Size) ||
         (a >= kC1Base && a - kC1Base < kC1Size);
}

// Which lines the cache holds. An empty way is filled first, else the first
// way that was not used since its bit was cleared. If there is none, all bits
// of the set are cleared and way 0 is filled.
struct Tags {
  struct Line { bool valid = false, used = false; uint64_t addr = 0; };
  Line line[kSets][kWays];
  Line* Set(uint64_t a) { return line[a / kLineBytes % kSets]; }
  int Find(uint64_t a) {  // the way, or -1
    for (int w = 0; w < kWays; w++)
      if (Set(a)[w].valid && Set(a)[w].addr == a / kLineBytes * kLineBytes) return w;
    return -1;
  }
  int Victim(uint64_t a) {
    Line* set = Set(a);
    int w = 0;
    while (w < kWays && set[w].valid) w++;
    if (w < kWays) return w;
    for (w = 0; w < kWays && set[w].used;) w++;
    if (w < kWays) return w;
    for (int i = 0; i < kWays; i++) set[i].used = false;
    return 0;
  }
};

int g_errors = 0;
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
  const std::unique_ptr<Vslop_icache> dut{new Vslop_icache{&context}};
  std::mt19937_64 rng(777);
  auto rnd = [&](uint64_t n) { return rng() % n; };

  uint64_t version = 1;
  auto word_of = [&](uint64_t a, uint64_t v) {
    // Deterministic contents per (address, version).
    uint64_t x = (a & ~7ull) * 0x9E3779B97F4A7C15ULL ^ (v * 0xC2B2AE3D27D4EB4FULL);
    return x ^ (x >> 29);
  };
  // More lines for a set than there are ways.
  std::vector<uint64_t> lines_fixed;
  for (int i = 0; i < 2 * kWays + 2; ++i) lines_fixed.push_back(kC0Base + uint64_t(i) * kSets * kLineBytes);
  for (int i = 0; i < kWays + 2; ++i) lines_fixed.push_back(kC1Base + kLineBytes + uint64_t(i) * kSets * kLineBytes);
  // The same tags in the other half of the sets.
  for (int i = 0; i < kWays + 2; ++i) lines_fixed.push_back(kC0Base + (uint64_t(i) * kSets + kSets / 2) * kLineBytes);
  const std::vector<uint64_t> io_fixed = {0x0, 0x900, kC0Base + kC0Size, 0x80001000ULL, 0x10000000};

  long checks = 0, n_fetch = 0, n_inval = 0, n_kill = 0, n_io = 0, n_b2b = 0;
  std::map<std::string, long> seen;
  for (int w = 0; w < kWays; w++)
    for (const char* what : {"hit", "victim"}) seen["way " + std::to_string(w) + ": " + what] = 0;
  auto way = [&](int w, const char* what) -> long& { return seen["way " + std::to_string(w) + ": " + what]; };
  // The last phase goes twice through code as large as the cache.
  constexpr int kSweep = 10, kAll = kSets * kWays;
  long sweep_misses = 0;
  for (int phase = 0; phase <= kSweep; ++phase) {
    MbusConfig cfg;
    cfg.seed = 900 + phase;
    switch (phase % 5) {
      case 0: break;
      case 1: cfg.lat_min = 1; cfg.lat_max = 10; cfg.gap_max = 2; break;
      case 2: cfg.lat_min = 2; cfg.lat_max = 4; cfg.ready_pct = 40; break;
      case 3: cfg.lat_min = 1; cfg.lat_max = 2; cfg.gap_max = 4; cfg.ready_pct = 70; break;
      default: cfg.lat_min = 6; cfg.lat_max = 15; break;
    }
    // Per-phase pools: the fixed lines plus random lines far up
    // in C1, and random I/O addresses (incl. PA bits 63:56 set).
    std::vector<uint64_t> lines = lines_fixed, io = io_fixed;
    for (int i = 0; i < 4; ++i) {
      lines.push_back(kC1Base | (rng() & (kC1Size - 1) & ~uint64_t(kLineBytes - 1)));
    }
    io.push_back((rng() & (kC1Base - 1) & ~uint64_t(7)) | 0x100000);
    io.push_back((rng() | (1ULL << 63)) & ~uint64_t(31));
    const bool cache_en = phase != 4;
    bool bad_beat = false;
    uint64_t io_expect_addr = 0;
    bool io_expect = false;
    MbusModel bus(
        cfg,
        [&](uint64_t a, uint8_t be, bool inst, bool burst) {
          if (!inst) bad_beat = true;
          if (!burst) {
            const uint8_t want = (io_expect_addr & 4) ? 0xF0 : 0x0F;
            if (!io_expect || a != io_expect_addr || be != want) bad_beat = true;
          }
          return word_of(a, version);
        },
        [&](uint64_t, uint8_t, uint64_t) { bad_beat = true; });

    dut->clk_i = 0;
    dut->rst_ni = 0;
    dut->cache_en_i = cache_en;
    dut->inval_i = 0;
    dut->req_valid_i = 0;
    dut->req_spec_i = 0;
    dut->bus_req_ready_i = 0;
    dut->bus_rsp_valid_i = 0;
    dut->eval();
    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;
    dut->rst_ni = 1;
    dut->eval();

    bool have_req = false, pending = false;
    uint64_t req_addr = 0, inflight_addr = 0, inflight_ver = 0;
    int ops_left = phase == kSweep ? 2 * kAll : 3000, idle = 0;
    Tags tags, last;                 // in this cycle and in the one before
    int fill_way = -1;               // of the refill under way, -1: none
    bool killed = false;             // inval_i came during it
    long cyc = 0;
    while (ops_left > 0 || have_req || pending) {
      if (++cyc > 2000000) {
        CHECK(false, "phase %d hang", phase);
        break;
      }
      if (!have_req && ops_left > 0 && idle == 0) {
        if (phase == kSweep) {
          req_addr = kC0Base + uint64_t(2 * kAll - ops_left) % kAll * kLineBytes + 4 * rnd(kLineBytes / 4);
        } else if (rnd(12) == 0) {
          req_addr = io[rnd(io.size())] + 4 * rnd(4);
        } else {
          req_addr = lines[rnd(lines.size())] + 4 * rnd(kLineBytes / 4);
        }
        have_req = true;
        --ops_left;
        idle = int(rnd(3));
      } else if (idle > 0) {
        --idle;
      }
      const Tags now_tags = tags;
      // Code modification + FENCE.I, sometimes mid-refill.
      bool inval = false;
      if (phase != kSweep && rnd(150) == 0) {
        ++version;
        inval = true;
        ++n_inval;
      }
      dut->inval_i = inval;
      dut->req_valid_i = have_req;
      dut->req_addr_i = req_addr;
      const bool spec = rnd(3) == 0;
      dut->req_spec_i = spec;
      dut->clk_i = 0;
      MbusDrive(&bus, dut.get());
      dut->eval();
      if (inval && pending && !dut->rsp_valid_o) ++n_kill;

      // The lookup of the last cycle missed: the victim is chosen from what
      // was there then.
      if (dut->miss_o) {
        CHECK(pending && last.Find(inflight_addr) < 0, "phase %d missed 0x%llx, which is there",
              phase, (unsigned long long)inflight_addr);
        fill_way = last.Victim(inflight_addr);
        if (phase == kSweep) ++sweep_misses;
        if (last.Set(inflight_addr)[fill_way].valid) way(fill_way, "victim")++;
        for (int w = 0; w < kWays; w++)
          tags.Set(inflight_addr)[w].used = last.Set(inflight_addr)[w].used;
        tags.Set(inflight_addr)[fill_way].valid = false;
        killed = false;
      }
      if (fill_way >= 0) {
        killed = killed || inval;
        if (dut->bus_rsp_valid_i && dut->bus_rsp_last_i) {
          if (!killed) tags.Set(inflight_addr)[fill_way] = {true, false, inflight_addr / kLineBytes * kLineBytes};
          fill_way = -1;
        }
      }
      if (dut->rsp_valid_o) {
        CHECK(pending, "response with nothing outstanding");
        const uint64_t w_now = word_of(inflight_addr, version);
        const uint64_t w_then = word_of(inflight_addr, inflight_ver);
        const uint64_t got64 = dut->rsp_rdata_o;
        const int sh = (inflight_addr & 4) ? 32 : 0;
        const uint32_t got = uint32_t(got64 >> sh);
        const bool wide = cache_en && Cacheable(inflight_addr);
        CHECK(bool(dut->rsp_wide_o) == wide, "phase %d fetch 0x%llx wide %d want %d", phase,
              (unsigned long long)inflight_addr, int(dut->rsp_wide_o), int(wide));
        if (wide) {
          const int w = tags.Find(inflight_addr);
          CHECK(w >= 0, "phase %d hit 0x%llx, which is not there", phase, (unsigned long long)inflight_addr);
          if (w >= 0) {
            tags.Set(inflight_addr)[w].used = true;
            way(w, "hit")++;
          }
          // The other word too, from one version.
          bool ok = false;
          for (uint64_t v = inflight_ver; v <= version; ++v) {
            ok = ok || got64 == word_of(inflight_addr, v);
          }
          CHECK(ok, "phase %d fetch 0x%llx doubleword 0x%016llx", phase,
                (unsigned long long)inflight_addr, (unsigned long long)got64);
        }
        const uint32_t now = uint32_t(w_now >> sh), then = uint32_t(w_then >> sh);
        if (inflight_ver == version) {
          CHECK(got == now, "phase %d fetch 0x%llx got 0x%08x want 0x%08x",
                phase, (unsigned long long)inflight_addr, got, now);
        } else {
          // Any version current while it was in flight.
          bool ok = false;
          for (uint64_t v = inflight_ver; v <= version; ++v) {
            ok = ok || got == uint32_t(word_of(inflight_addr, v) >> sh);
          }
          CHECK(ok,
                "phase %d in-flight fetch 0x%llx got 0x%08x (0x%08x/0x%08x)",
                phase, (unsigned long long)inflight_addr, got, then, now);
        }
        ++checks;
        pending = false;
      }
      const bool fire = have_req && dut->req_ready_o;
      if (dut->rsp_valid_o && have_req) {
        const bool want = dut->rsp_wide_o && cache_en && Cacheable(req_addr);
        CHECK(fire == want, "phase %d request 0x%llx during a response: ready %d want %d", phase,
              (unsigned long long)req_addr, int(fire), int(want));
        if (fire) ++n_b2b;
      }
      if (fire) {
        CHECK(!pending, "accept while outstanding");
        CHECK(!spec || (cache_en && Cacheable(req_addr)), "speculative uncached fetch accepted");
        pending = true;
        inflight_addr = req_addr;
        // A request accepted in the same cycle as inval_i is
        // looked up after it: it must see the new version.
        inflight_ver = version;
        io_expect = !(cache_en && Cacheable(req_addr));
        io_expect_addr = req_addr;
        if (io_expect) ++n_io;
        ++n_fetch;
        have_req = false;
      }
      const MbusModel::Req br = MbusSample(dut.get());
      if (br.fire && br.len != 0 &&
          (br.addr != inflight_addr / kLineBytes * kLineBytes || br.len != kLineBytes / 8 - 1 ||
           fill_way < 0 || !cache_en || !Cacheable(br.addr))) {
        bad_beat = true;
      }
      if (inval)
        for (auto& set : tags.line)
          for (Tags::Line& l : set) l.valid = false;
      last = now_tags;
      dut->clk_i = 1;
      dut->eval();
      bus.Edge(br);
    }
    CHECK(!bad_beat, "phase %d illegal bus beat", phase);
  }
  std::printf("icache_tb: %ld checks, %ld fetches, %ld invals (%ld during a miss), %ld I/O, %ld back to back, %d errors\n",
              checks, n_fetch, n_inval, n_kill, n_io, n_b2b, g_errors);
  CHECK(n_b2b > 1000, "only %ld back-to-back requests", n_b2b);
  CHECK(sweep_misses == kAll, "%ld misses in two passes over %d lines", sweep_misses, kAll);
  for (const auto& [what, n] : seen) CHECK(n != 0, "never happened: %s", what.c_str());
  dut->final();
  if (const char* cov = std::getenv("COV_FILE")) context.coveragep()->write(cov);
  if (g_errors != 0) {
    std::printf("ICACHE TB FAIL\n");
    return 1;
  }
  std::printf("ICACHE TB PASS\n");
  return 0;
}
