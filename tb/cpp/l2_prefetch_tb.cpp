// Next-line prefetch on the L2 (#178). Drive only the two mbus ports.
// Memory sees the writes of the L2, the reference sees those of the L1.
// Compare the answers beat by beat and both memories after each flush.
// Usage: l2_prefetch_tb [seed]
#include "Vslop_l2cache.h"
#include "mbus_model.h"
#include "verilated.h"

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <initializer_list>
#include <vector>

namespace {
using Word = uint64_t;
constexpr Word kBase = 0x80000000;
constexpr int kLines = 98;  // 0x1888 bytes of RAM. Only the first word of line 98 fits.
constexpr Word Address(int line) { return kBase + 64 * Word(line); }

struct Beat {
  Word data;
  bool last;
};
struct Hints {
  unsigned sent, used = 0, late = 0;
};
struct Bench {
  VerilatedContext context;
  Vslop_l2cache dut{&context};
  std::array<Word, 8 * (kLines + 2)> memory{}, golden{};
  std::deque<Beat> owed;
  std::vector<int> reads;
  unsigned cycle = 0, replies = 0, writes = 0, instructions = 0, singles = 0;
  bool block = false;
  MbusModel bus;

  explicit Bench(const MbusConfig& cfg)
      : bus(cfg,
            [&](Word a, uint8_t, bool, bool) { return memory.at((a - kBase) / 8); },
            [&](Word a, uint8_t, Word data) {
              const auto index = (a - kBase) / 8;
              Check(data == golden.at(index), "wrong word written back");
              memory.at(index) = data;
              ++writes;
            }) {
    for (size_t i = 0; i < memory.size(); ++i) golden[i] = memory[i] = (i + 1) * 0x9e3779b97f4a7c15ULL;
  }

  void Check(bool ok, const char* what) const {
    if (ok) return;
    std::fprintf(stderr, "L2 prefetch cycle %u: %s. Hits %llu, misses %llu, sent %llu, used %llu, late %llu, reads",
                 cycle, what, (unsigned long long)dut.hits_o, (unsigned long long)dut.misses_o,
                 (unsigned long long)dut.prefetched_o, (unsigned long long)dut.used_o, (unsigned long long)dut.late_o);
    for (int r : reads) std::fprintf(stderr, " %d", r);
    std::fprintf(stderr, "\n");
    std::exit(1);
  }

  bool Tick() {
    Check(++cycle < 20000, "timeout");
    const auto out = bus.Outputs();
    dut.m_req_ready_i = out.req_ready && !block;
    dut.m_rsp_valid_i = out.rsp_valid;
    dut.m_rsp_last_i = out.rsp_last;
    dut.m_rsp_rdata_i = out.rsp_rdata;
    dut.clk_i = 0;
    dut.eval();
    const bool accepted = dut.s_req_valid_i && dut.s_req_ready_o;
    MbusModel::Req m{};
    m.valid = dut.m_req_valid_o;
    m.fire = m.valid && dut.m_req_ready_i;
    m.addr = dut.m_req_addr_o;
    m.len = dut.m_req_len_o;
    m.be = dut.m_req_be_o;
    m.write = dut.m_req_write_o;
    m.wdata = dut.m_req_wdata_o;
    m.inst = dut.m_req_inst_o;
    m.last = dut.m_req_last_o;
    if (dut.rst_ni) {
      if (dut.flushed_o) Check(bus.Idle() && owed.empty() && !m.valid, "flushed with reads pending");
      if (dut.flush_i) Check(!dut.s_req_ready_o, "ready for a new request during flush");
      if (out.rsp_valid && out.rsp_last) ++replies;
      if (m.fire) {
        Check(m.addr >= kBase && m.addr < Address(kLines + 2) && m.be == 0xff, "invalid address or lanes");
        if (m.write) {
          Check(!m.inst && m.len == 7 && m.addr % 64 == 8 * (writes % 8), "malformed write-back");
        } else {
          Check(m.last && (m.len == 7 || m.len == 0) && m.addr % 64 == 0, "malformed read");
          reads.push_back(int((m.addr - kBase) / 64));
          instructions += m.inst;
          singles += m.len == 0;
        }
      }
      if (dut.s_rsp_valid_o) {
        Check(!owed.empty(), "extra L1 reply");
        Check(owed.front().data == dut.s_rsp_rdata_o && owed.front().last == bool(dut.s_rsp_last_o),
              "wrong data or last beat at L1");
        owed.pop_front();
      }
      if (accepted) {
        const auto index = (dut.s_req_addr_i - kBase) / 8;
        if (dut.s_req_write_i) golden.at(index) = dut.s_req_wdata_i;
        else for (unsigned b = 0; b <= dut.s_req_len_i; ++b)
          owed.push_back({golden.at(index + b), b == dut.s_req_len_i});
      }
    }
    dut.clk_i = 1;
    dut.eval();
    if (dut.rst_ni) bus.Edge(m);  // also checks stable offers under backpressure
    return accepted;
  }

  void Idle(int clocks) {
    while (clocks-- > 0) Tick();
  }

  void Reset() {
    Check(bus.Idle() && owed.empty() && golden == memory, "unfinished work before reset");
    reads.clear();
    replies = writes = instructions = singles = 0;
    dut.s_req_valid_i = dut.flush_i = dut.rst_ni = 0;
    dut.en_i = 1;
    Idle(2);
    dut.rst_ni = 1;
    Idle(12);  // eight sets to clear
  }

  void Read(int line, bool inst = false, bool single = false) {
    dut.s_req_valid_i = dut.s_req_last_i = 1;
    dut.s_req_write_i = 0;
    dut.s_req_inst_i = inst;
    dut.s_req_len_i = single ? 0 : 7;
    dut.s_req_be_i = 0xff;
    dut.s_req_addr_i = Address(line);
    while (!Tick()) {}
    dut.s_req_valid_i = 0;
  }

  void Write(int line) {
    dut.s_req_write_i = 1;
    dut.s_req_inst_i = 0;
    dut.s_req_len_i = 7;
    dut.s_req_be_i = 0xff;
    for (int b = 0; b < 8; ++b) {
      dut.s_req_valid_i = 1;
      dut.s_req_addr_i = Address(line) + 8 * b;
      dut.s_req_last_i = b == 7;
      dut.s_req_wdata_i = ~golden.at(line * 8 + b);
      while (!Tick()) {}
      dut.s_req_valid_i = 0;
      if (b == 3) Idle(2);
    }
  }

  void WaitFor(unsigned count) {
    while (reads.size() < count) Tick();
  }

  void Expect(std::initializer_list<int> lines, unsigned hits, unsigned misses, Hints hints,
              unsigned inst = 0, unsigned single = 0) {
    Idle(320);  // enough for four stalled bursts and a late hint
    Check(bus.Idle() && owed.empty(), "missing reply");
    Check(reads == std::vector<int>(lines) && instructions == inst && singles == single,
          "wrong memory traffic");
    Check(dut.hits_o == hits && dut.misses_o == misses, "wrong demand counters");
    Check(dut.prefetched_o == hints.sent && dut.used_o == hints.used && dut.late_o == hints.late,
          "wrong prefetch counters");
  }

  void Flush(unsigned dirty = 0) {
    dut.flush_i = 1;
    do Tick(); while (!dut.flushed_o);
    Idle(3);
    Check(memory == golden && writes == dirty * 8 && dut.wbacks_o == dirty, "dirty line lost or sent twice");
    dut.flush_i = 0;
    Idle(3);
  }

  void Run() {
    // No recursive prefetch. Only the first use of a prefetched line continues the stream.
    Reset();
    Read(0, true);
    WaitFor(2);
    Check(replies == 0, "hint did not overlap the miss");
    Expect({0, 1}, 0, 1, {1}, 2);
    Read(1);
    Idle(7);
    Check(owed.size() == 8, "early answer from prefetched line");
    Tick();
    Check(owed.size() == 7, "prefetched line missed normal hit latency");
    Expect({0, 1, 2}, 1, 1, {2, 1}, 2);
    Read(10);  // two newer lines in set 2 evict line 2
    Idle(180);
    Read(18);
    Idle(180);
    Read(1);
    Expect({0, 1, 2, 10, 11, 18, 19}, 2, 3, {4, 1}, 2);
    Flush();

    // Ask for a prefetched line before memory answers it. The hit waits,
    // gives exactly one answer and continues the stream.
    Reset();
    Read(4);
    WaitFor(2);
    Read(5);
    Check(replies == 0, "read did not overlap the prefetch");
    Expect({4, 5, 6}, 1, 1, {2, 1, 1});
    Flush();

    // A fill of the other way holds a prefetched hit in the same set.
    // Line 1 arrived on time, so only the used counter may advance.
    Reset();
    Read(0);
    Idle(180);
    Read(9);
    Read(1);
    Check(replies == 2, "did not wait for the other way");
    Expect({0, 1, 9, 2}, 1, 2, {2, 1});
    Flush();

    // Four fills in order. Only the first and third can answer the L1.
    Reset();
    Read(0);
    WaitFor(2);
    Read(2, true);
    WaitFor(4);
    Check(replies == 0, "mixed demand and prefetch reads did not overlap");
    Expect({0, 1, 2, 3}, 0, 2, {2}, 2);
    Flush();

    Reset();
    Read(4);
    WaitFor(2);
    Write(5);
    Check(replies == 0, "write did not overlap the prefetch");
    Read(5);
    Expect({4, 5}, 2, 1, {1});
    Flush(1);

    // Dirty ways of set 1 must survive the hint for line 1.
    Reset();
    Write(9);
    Write(17);
    Read(0);
    Expect({0}, 0, 3, {0});
    Check(writes == 0, "hint evicted a dirty line");
    Read(9);
    Read(17);
    Expect({0}, 2, 3, {0});
    Flush(2);

    // A cached target does not need another fetch. The last line of a
    // page and the last line of RAM cannot generate a hint.
    Reset();
    Read(63);
    Idle(180);
    Read(62);
    Idle(180);
    Read(kLines - 2);
    Idle(180);
    Read(kLines - 1);  // chaining stops here, even though one more word fits
    Idle(180);
    Read(kLines + 1);  // outside RAM
    Idle(180);
    Read(8, false, true);
    Expect({63, 62, kLines - 2, kLines - 1, kLines + 1, 8}, 1, 4, {1, 1}, 0, 1);
    Flush();

    // A demand arriving in the middle of the speculative lookup wins.
    Reset();
    Read(0);
    WaitFor(1);
    Idle(2);
    Read(63);
    Expect({0, 63}, 0, 2, {0});
    Flush();

    // Set 7 is already awaiting data when the hint for line 7 arrives.
    Reset();
    Read(63);
    Read(6);
    Expect({63, 6}, 0, 2, {0});
    Flush();

    // Four immediate demands leave no empty slot for a speculative read.
    Reset();
    for (int i : {0, 2, 4, 6}) Read(i);
    WaitFor(4);
    Check(replies == 0, "four demand reads did not overlap");
    Expect({0, 2, 4, 6}, 0, 4, {0});
    Flush();

    // A queued hint is cancellable. Once offered, even a stalled one
    // must be accepted and drained before the flush can finish.
    Reset();
    Read(20);
    WaitFor(1);
    Flush();
    Expect({20}, 0, 1, {0});
    Reset();
    Read(20);
    WaitFor(1);
    block = true;
    do Tick(); while (!dut.m_req_valid_o);
    Idle(2);
    dut.flush_i = 1;
    Idle(5);
    Check(dut.prefetched_o == 0, "counted a stalled prefetch before memory took it");
    block = false;
    Flush();
    Expect({20, 21}, 0, 1, {1});
    memory[21 * 8] ^= 0x1234;  // host changed RAM after the flush
    golden[21 * 8] = memory[21 * 8];
    Read(21);
    Expect({20, 21, 21, 22}, 0, 2, {2});
    Flush();
  }
};
}  // namespace

int main(int argc, char** argv) {
  MbusConfig cfg;
  cfg.lat_min = 38;
  cfg.lat_max = 54;
  cfg.gap_max = 3;
  cfg.ready_pct = 65;
  cfg.seed = argc > 1 ? std::strtoull(argv[1], nullptr, 0) : 1;
  Bench bench(cfg);
  bench.Run();
  std::printf("L2 PREFETCH TB PASS (%s)\n", cfg.Describe().c_str());
}
