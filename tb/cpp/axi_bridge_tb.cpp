// Unit testbench for slop_mbus_axi4 (issues #52, #178): a randomized
// mbus master (the role of slop_soc_top's mem_* port) against the
// AXI4 slave model (tb/cpp/axi4_slave_model.h) with seeded random
// latency, R gaps and AW/W/AR backpressure, for any AXI data width
// the build selects (-GAXI_DATA_W=..., -DAXI_DW_BYTES=...).
//
// Traffic, like the L1 caches + uncached accesses: single-beat
// reads (random lanes, random req_inst), 8-beat line-burst reads,
// single-beat writes with random byte enables, 8-beat line write-
// backs (each beat with its own address, random strobes, random
// bubbles between beats), plus random quiesce_i pulses and resets of
// bridge and slave in the middle of everything. The mix changes every
// 200 transactions, and most of them go to a few lines, of which some
// differ only in the address bits that the bridge does not compare.
// Line reads and written lines come while line reads are open, single beats
// only when no answer is owed.
// Checks, in every cycle against a model of what is open:
//   - every read beat equals the reference memory, which has a write
//     as soon as the bridge has taken it; the slave has it only with
//     the B. A word that is written after the read was taken may come old or new;
//   - beat counts and rsp_last (len+1 read beats, one ack of a single
//     write, none of a line);
//   - answers in the order of the requests, none without a request or
//     in the cycle the request completes (mbus rule);
//   - each word of an R beat in the cycle after the one before, RREADY
//     with the last one: no gap between two lines. The zeros of a read
//     outside of the window right after the answers before them;
//   - req_ready in idle: high if less than 4 reads or writes are open
//     and the AR, or AW and W, of the last one have left; low while
//     quiesce_i is high, or a read outside of the window is not answered;
//   - ARVALID in the cycle after the request, or after the last B for
//     which the read has to wait, and not earlier;
//   - idle_o exactly when no answer is owed and no write is open.
//     Then the AXI side is silent and memory has every write;
//   - AR/AW address = AXI_BASE + window offset, ARPROT[2] = inst;
//   - errors: out-of-window requests (about 4%, above and below the
//     window: no AXI transaction, zero read beats, writes dropped), and
//     bad codes and foreign IDs on B and R. err_o, the count and the
//     captured address and information are right in every cycle, also
//     with several errors in one cycle and with err_clr_i;
//   - the AXI rules in the slave model.
// A run whose B come late must have met every situation counted in its
// last line.
//
// Usage: axi_bridge_tb [--txns N] [--quiesce PCT] [axi options]
// Exit 0 on PASS, 1 on a data/protocol mismatch, 4 on an AXI rule.
#include "Vslop_mbus_axi4.h"
#include "verilated.h"
#include "axi4_slave_model.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <random>
#include <set>
#include <vector>

#ifndef AXI_DW_BYTES
#define AXI_DW_BYTES 8
#endif

namespace {
// Must match the build's -G overrides (sim/Makefile axibridge).
constexpr uint64_t kMemBase = 0x80000000ULL;  // MEM_BASE
constexpr uint64_t kWindow = 0x100000ULL;     // MEM_SIZE
constexpr uint64_t kAxiBase = 0x400000ULL;    // AXI_BASE
constexpr int kDw = AXI_DW_BYTES;
constexpr size_t kOpen = 4;                   // OPEN, writes and reads

int g_fail = 0;
void Fail(uint64_t cyc, const char* msg) {
  std::fprintf(stderr, "AXI BRIDGE TB FAIL at cycle %llu: %s\n",
               static_cast<unsigned long long>(cyc), msg);
  if (++g_fail > 10) std::exit(1);
}

enum Kind { RD1, RDL, WR1, WRL };
struct Request {
  Kind kind = RD1;
  uint64_t offset = 0;     // of the first beat in the window
  bool inst = false;
  bool outside = false;    // of the window
  int beats = 1;           // request beats of a write, answer beats of a read
  bool line() const { return kind == RDL || kind == WRL; }
  bool write() const { return kind == WR1 || kind == WRL; }
  int answered = 0;        // beats of a read
  std::vector<uint64_t> words[8];   // what each of them may be: more than one if it is written meanwhile
};
// What err_* must show.
struct Errors {
  bool on = false;
  uint64_t addr = 0;
  uint32_t info = 0, count = 0;
  void Add(uint64_t a, uint32_t i) {
    if (!on) {
      addr = a;
      info = i;
    }
    on = true;
    count++;
  }
};
uint32_t Info(const Request& r, bool outside, uint32_t id, uint8_t resp) {
  return 1u << 31 | uint32_t(r.write()) << 30 | uint32_t(outside) << 29 | uint32_t(id != 0) << 28 |
         uint32_t(resp) << 26 | (r.line() ? 7u : 0u) << 16 | id;
}
unsigned long long U(uint64_t v) { return v; }
}  // namespace

int main(int argc, char** argv) {
  AxiConfig cfg;
  uint64_t txns = 20000;
  int quiesce_pct = 2;
  for (int i = 1; i < argc; ++i) {
    if (const int n = cfg.Parse(argc, argv, i)) {
      i += n - 1;
    } else if (std::strcmp(argv[i], "--txns") == 0 && i + 1 < argc) {
      txns = std::strtoull(argv[++i], nullptr, 0);
    } else if (std::strcmp(argv[i], "--quiesce") == 0 && i + 1 < argc) {
      quiesce_pct = std::atoi(argv[++i]);
    } else if (argv[i][0] != '+') {
      std::fprintf(stderr, "axi_bridge_tb: unknown option %s\n", argv[i]);
      return 2;
    }
  }
  std::mt19937_64 rng(cfg.seed * 7919 + 17);
  auto rnd = [&](uint64_t n) { return n ? rng() % n : 0; };

  // AXI memory (the model's) and the reference image of the window.
  std::vector<uint8_t> mem(kWindow);
  for (auto& b : mem) b = uint8_t(rng());
  std::vector<uint8_t> ref = mem;
  std::set<uint64_t> written;                 // lines since the last comparison
  Axi4SlaveModel axi(cfg, kDw, kAxiBase, &mem);

  VerilatedContext ctx;
  ctx.commandArgs(argc, argv);
  const std::unique_ptr<Vslop_mbus_axi4> dut{new Vslop_mbus_axi4{&ctx}};
  auto reset = [&] {
    dut->rst_ni = 0;
    dut->quiesce_i = 0;
    dut->req_valid_i = 0;
    dut->err_clr_i = 0;
    AxiDrive(AxiS{}, dut.get(), kDw);
    for (int i = 0; i < 4; ++i) {
      dut->clk_i = uint8_t(i & 1);
      dut->eval();
    }
    dut->rst_ni = 1;
  };
  dut->clk_i = 0;
  reset();

  // The master: lines come beside reads of lines, a single beat is alone.
  Request req;
  bool chosen = false;     // req is the next request, or the write in progress until its last beat or ack
  bool offering = false;   // a beat is on the request channel
  int sent = 0;            // beats of req
  std::deque<Request> owed;  // reads whose answer is not complete
  uint64_t wdata = 0;
  uint8_t be = 0xFF;
  int idle_gap = 0, max_gap = 3, bubbles = 1;
  bool quiesce = false, clear = false;
  unsigned weight[4] = {1, 1, 1, 1};
  uint64_t hot = 0;        // the lines most requests go to are around this one

  // What is open.
  std::deque<Request> open;             // writes that are taken, without their B
  std::deque<Request> coming;           // reads of the window without their RLAST
  Request last, last_read;              // the last request and the last read that were taken
  int words = 0;                        // of the last R beat, still to be handed on
  size_t read_waits = 0;                // the read waits for so many of them, from the oldest on
  bool ar_due = false;                  // the AR of the read has not left
  bool outside_due = false;             // the error of the last request counts now
  Errors err;

  uint64_t cyc = 0, done = 0, count[4] = {}, last_done = 0;
  uint64_t n_quiesce = 0, n_outside = 0, n_clear = 0, n_reset = 0, n_compare = 0;
  // Situations.
  uint64_t s_waits = 0, s_waits_single = 0, s_b_now = 0, s_near = 0, s_full = 0, s_held = 0,
           s_errors = 0, s_beside = 0, s_reset = 0, s_reads_full = 0, s_reads_held = 0, s_no_gap = 0,
           s_outside_between = 0, s_reads_reset = 0, s_write_beside = 0, s_old = 0, s_new = 0;
  char msg[200];

  auto word = [&](const std::vector<uint8_t>& m, uint64_t a) {
    uint64_t v = 0;
    for (int k = 0; k < 8; ++k) v |= uint64_t(m[(a & ~uint64_t(7)) + k]) << (8 * k);
    return v;
  };

  // At the end the master stops, and idle_o has to come.
  bool idle = false;
  uint64_t mix = ~uint64_t(0), begun = 0;
  while (done < txns || !idle) {
    if (cyc - last_done > 5000) {
      std::fprintf(stderr, "AXI BRIDGE TB FAIL: nothing moves any more at cycle %llu (%llu/%llu txns)\n",
                   U(cyc), U(done), U(txns));
      return 1;
    }
    // ---- Stimuli ----
    if (done / 200 != mix && !chosen) {
      mix = done / 200;
      static const unsigned kMix[][4] = {{1, 1, 1, 1}, {1, 4, 1, 14}, {1, 9, 1, 9}, {3, 3, 1, 9}, {1, 9, 1, 1}};
      std::copy_n(kMix[rnd(5)], 4, weight);
      hot = rnd(kWindow / 64) * 64;
      max_gap = rnd(2) ? 0 : 3;
      bubbles = int(rnd(3));
    }
    if (rnd(1000) < uint64_t(quiesce_pct) * 10) {
      quiesce = !quiesce;
      if (quiesce) n_quiesce++;
    }
    if (quiesce && rnd(12) == 0) quiesce = false;
    if (done >= txns) quiesce = true;
    if (!chosen && idle_gap > 0) {
      idle_gap--;
    } else if (!chosen && begun < txns) {
      unsigned pick = unsigned(rnd(weight[0] + weight[1] + weight[2] + weight[3]));
      int k = 0;
      while (pick >= weight[k]) pick -= weight[k++];
      req = Request{};
      req.kind = Kind(k);
      req.beats = req.line() ? 8 : 1;
      req.offset = rnd(5) == 0 ? rnd(kWindow / 64) * 64
                               : (hot ^ (rnd(4) << 6) ^ (rnd(4) == 0 ? uint64_t(1) << 18 : 0));
      if (!req.line()) req.offset += 8 * rnd(8);
      req.outside = rnd(100) < 4;
      if (req.outside) {
        // The first line above the window or the last one below it, any one just above, far above or below.
        const uint64_t r = rnd(6);
        if (r < 2) req.offset = (r == 0 ? kWindow : uint64_t(0) - 64) + req.offset % 64;
        else req.offset += r < 4 ? kWindow : r == 4 ? (uint64_t(1) << 40) : uint64_t(0) - 2 * kWindow;
      }
      req.inst = !req.write() && rnd(2);
      chosen = true;
      begun++;
      sent = 0;
    }
    // Offer the next request beat (writes may bubble between beats).
    const bool all_sent = sent == (req.write() ? req.beats : 1);
    const bool alone = !req.line() || (!owed.empty() && !owed.back().line());
    if (chosen && !all_sent && !offering && (owed.empty() || !alone) &&
        (sent == 0 || rnd(4) >= uint64_t(bubbles))) {
      offering = true;
      wdata = rng();
      be = rnd(2) ? 0xFF : uint8_t(rnd(255) + 1);
    }
    clear = rnd(100) == 0;

    // ---- One cycle ----
    dut->quiesce_i = quiesce;
    dut->err_clr_i = clear;
    // Without req_valid the rest of the request means nothing.
    const bool noise = !offering;
    const bool write = noise ? rnd(2) : req.write();
    dut->req_valid_i = offering;
    dut->req_addr_i = kMemBase + (noise ? hot ^ (rnd(4) << 6) : req.offset + (req.write() ? 8 * uint64_t(sent) : 0));
    dut->req_write_i = write;
    dut->req_len_i = (noise ? rnd(2) != 0 : req.line()) ? 7 : 0;
    dut->req_wdata_i = noise ? rng() : wdata;
    dut->req_be_i = be;
    dut->req_last_i = noise ? rnd(2) : (!req.write() || sent == req.beats - 1);
    dut->req_inst_i = noise ? rnd(2) : req.inst;
    AxiS s = axi.Outputs();
    // Some answers of the slave are errors, the data are right all the same.
    static const uint32_t kId[8] = {0, 0, 0, 0, 0, 0, 1, 0x8001};
    static const uint8_t kResp[8] = {0, 0, 0, 0, 2, 3, 0, 2};
    if (s.bvalid) {
      const uint64_t h = (axi.b_count() * 0x9E3779B97F4A7C15ULL) >> 40;
      if (h % 2 == 0) s.bid = kId[h / 2 % 8], s.bresp = kResp[h / 2 % 8];
    }
    if (s.rvalid) {
      const uint64_t h = ((axi.r_beats() + 77) * 0x9E3779B97F4A7C15ULL) >> 40;
      if (h % 2 == 0) s.rid = kId[h / 2 % 8], s.rresp = kResp[h / 2 % 8];
    }
    AxiDrive(s, dut.get(), kDw);
    dut->clk_i = 0;
    dut->eval();
    const AxiM m = AxiSample(dut.get(), kDw);
    const bool fire = offering && dut->req_ready_o;
    const bool rsp = dut->rsp_valid_o;
    idle = dut->idle_o;

    // ---- Checks ----
    const bool writing = chosen && req.write() && sent > 0;
    const bool zeros = !owed.empty() && owed.back().outside;  // the last of them is to be answered with 0
    if (!writing) {
      const bool room = req.write() ? open.size() < kOpen && !m.awvalid && !m.wvalid : coming.size() < kOpen && !ar_due;
      if (offering && bool(dut->req_ready_o) != (!quiesce && !zeros && room))
        Fail(cyc, dut->req_ready_o ? "req_ready although there is no room or quiesce_i is high" : "req_ready low");
      if (quiesce && dut->req_ready_o) Fail(cyc, "req_ready while quiesced and idle");
      s_full += offering && req.write() && open.size() == kOpen;
      s_held += quiesce && !open.empty();
      s_reads_full += offering && !req.write() && coming.size() == kOpen;
      s_reads_held += quiesce && coming.size() > 1;
    }
    if (idle != (!writing && owed.empty() && open.empty())) Fail(cyc, idle ? "idle_o too early" : "idle_o missing");
    if (idle) {
      if (m.arvalid || m.awvalid || m.wvalid || !axi.Idle()) Fail(cyc, "idle_o with AXI traffic");
      if (quiesce && !written.empty()) {
        // This is when the host may read.
        n_compare++;
        for (uint64_t line : written)
          if (!std::equal(&mem[line], &mem[line] + 64, &ref[line])) Fail(cyc, "idle_o before memory has a write");
        written.clear();
      }
    }
    if (bool(dut->err_o) != err.on || dut->err_count_o != err.count ||
        (err.on && (dut->err_addr_o != err.addr || dut->err_info_o != err.info)) ||
        (!err.on && dut->err_info_o != 0)) {
      std::snprintf(msg, sizeof msg, "error %d addr 0x%llx info 0x%08x count %u, want %d 0x%llx 0x%08x %u", dut->err_o,
                    U(dut->err_addr_o), unsigned(dut->err_info_o), unsigned(dut->err_count_o), err.on, U(err.addr),
                    err.info, err.count);
      Fail(cyc, msg);
    }
    if (m.arvalid != (ar_due && read_waits == 0))
      Fail(cyc, m.arvalid ? "ARVALID before the B of a write to the same place, or without a read" : "ARVALID missing");
    if (m.arvalid && (m.araddr != kAxiBase + (last_read.offset & ~uint64_t(last_read.line() ? 63 : 7)) ||
                      ((m.arprot >> 2) & 1) != last_read.inst || m.arid != 0 ||
                      m.arlen != (last_read.line() ? 64 / kDw - 1 : 0) ||
                      (1 << m.arsize) != (last_read.line() ? kDw : 8)))
      Fail(cyc, "AR");
    if (m.awvalid && s.awready) {
      // The AW of a line may leave after its last beat, when the next request is there.
      const Request& w = writing ? req : open.empty() ? req : open.back();
      if (!w.write() || w.outside || m.awid != 0 ||
          m.awaddr != kAxiBase + (w.offset & ~uint64_t(w.line() ? 63 : 7)) ||
          m.awlen != (w.line() ? 64 / kDw - 1 : 0) || (1 << m.awsize) != (w.line() ? kDw : 8))
        Fail(cyc, "AW");
    }
    if (!m.bready) Fail(cyc, "BREADY low");
    if (m.rready != (!coming.empty() && words <= 1)) Fail(cyc, m.rready ? "RREADY without room" : "RREADY low");
    const bool beat = words > 0 || (zeros && coming.empty());
    if (rsp && !beat && !(writing && all_sent)) {
      Fail(cyc, "response without a request / before the request completed");
    } else if (!rsp && beat) {
      Fail(cyc, "no response although a word is here");
    } else if (beat) {
      const Request& q = owed.front();
      const uint64_t a = q.offset + 8 * uint64_t(q.answered);
      const std::vector<uint64_t>& may = q.words[q.answered];
      const uint64_t want = q.outside ? 0 : may.back();
      if (may.size() > 1 && may.front() != want) (dut->rsp_rdata_o == want ? s_new : s_old)++;
      if (dut->rsp_rdata_o != want && std::count(may.begin(), may.end(), dut->rsp_rdata_o) == 0) {
        std::snprintf(msg, sizeof msg, "read beat %d at +0x%llx: got 0x%016llx want 0x%016llx", q.answered, U(a),
                      U(dut->rsp_rdata_o), U(want));
        Fail(cyc, msg);
      }
      if (dut->rsp_last_o != (q.answered == q.beats - 1)) Fail(cyc, "rsp_last on wrong read beat");
    } else if (rsp && !dut->rsp_last_o) {
      Fail(cyc, "write ack without rsp_last");
    }
    if (rsp && writing && req.kind == WR1 && !req.outside && !open.empty())
      Fail(cyc, "ack of a single write before its B");

    // ---- The edge ----
    dut->clk_i = 1;
    dut->eval();
    axi.Edge(m);

    // ---- What is open now ----
    if (clear) err = Errors{}, n_clear++;
    const bool b_fire = s.bvalid && m.bready;
    const bool r_fire = s.rvalid && m.rready;
    const bool b_bad = b_fire && (s.bid != 0 || s.bresp != 0);
    const bool r_bad = r_fire && (s.rid != 0 || s.rresp != 0);
    if (b_fire && open.empty()) {
      Fail(cyc, "B without a write");
    } else if (b_fire) {
      if (b_bad) err.Add(kMemBase + open.front().offset, Info(open.front(), false, s.bid, s.bresp));
      s_beside += !owed.empty();
      open.pop_front();
      if (read_waits > 0) read_waits--;
    }
    if (outside_due) err.Add(kMemBase + last.offset, Info(last, true, 0, 3));
    if (r_bad && !coming.empty()) err.Add(kMemBase + coming.front().offset, Info(coming.front(), false, s.rid, s.rresp));
    s_errors += b_bad && (r_bad || outside_due);
    outside_due = false;
    if (m.arvalid && s.arready) ar_due = false;

    auto finish = [&](const Request& q) {
      done++;
      last_done = cyc;
      n_outside += q.outside;
      count[q.kind]++;
    };
    const bool complete = beat && owed.front().answered == owed.front().beats - 1;
    if (words > 0) words--;
    if (beat) owed.front().answered++;
    if (complete) {
      finish(owed.front());
      owed.pop_front();
    } else if (rsp && !beat && writing) {
      finish(req);
      chosen = false;
      idle_gap = int(rnd(uint64_t(max_gap) + 1));
    }
    if (r_fire && coming.empty()) {
      Fail(cyc, "R without a read");
    } else if (r_fire) {
      s_no_gap += complete;
      words = coming.front().line() ? kDw / 8 : 1;
      if (s.rlast) coming.pop_front();
    }
    if (fire) {
      const uint64_t a = req.offset + (req.write() ? 8 * uint64_t(sent) : 0);
      if (sent == 0) {
        outside_due = req.outside;
        last = req;
      }
      if (req.write() && !req.outside) {
        for (int k = 0; k < 8; ++k)
          if ((be >> k) & 1) ref[(a & ~uint64_t(7)) + k] = uint8_t(wdata >> (8 * k));
        written.insert(a & ~uint64_t(63));
        for (Request& q : owed)
          if (!q.outside && a - q.offset < 64) q.words[(a - q.offset) / 8].push_back(word(ref, a));
        s_write_beside += sent == 0 && !owed.empty();
      }
      offering = false;
      sent++;
      if (req.write() && sent == req.beats) {
        if (!req.outside) open.push_back(req);
        if (req.line()) {
          finish(req);
          chosen = false;
          idle_gap = int(rnd(uint64_t(max_gap) + 1));
        }
      }
      if (!req.write() && !req.outside) {
        // The write that came last among those it has to wait for.
        ar_due = true;
        read_waits = 0;
        bool same = false;
        for (size_t i = 0; i < open.size(); ++i) {
          if (req.line() && ((open[i].offset ^ req.offset) & 0x3FFC0) != 0) continue;
          read_waits = i + 1;
          same |= (open[i].offset ^ req.offset) < 64;
        }
        s_b_now += b_fire;
        s_waits += read_waits != 0 && same && req.line();
        s_waits_single += read_waits != 0 && !req.line();
        s_near += read_waits != 0 && !same && req.line();
        coming.push_back(req);
      }
      if (!req.write()) {
        last_read = req;
        for (int k = 0; k < req.beats && !req.outside; ++k)
          req.words[k].assign(1, word(ref, req.offset + 8 * uint64_t(k)));
        s_outside_between += req.outside && !owed.empty();
        owed.push_back(req);
        chosen = false;
        idle_gap = int(rnd(uint64_t(max_gap) + 1));
      }
    }
    cyc++;
    // Bridge and slave are reset together, whatever they are doing.
    if (done < txns && rnd(8000) == 0) {
      n_reset++;
      s_reset += writing && !open.empty();
      s_reads_reset += !coming.empty();
      begun = done;
      axi.Reset();
      reset();
      ref = mem;
      written.clear();
      open.clear();
      err = Errors{};
      coming.clear();
      owed.clear();
      chosen = offering = quiesce = ar_due = outside_due = false;
      read_waits = 0;
      words = 0;
    }
  }
  dut->final();
  if (mem != ref) {
    std::fprintf(stderr, "AXI BRIDGE TB FAIL: final memory differs from reference\n");
    return 1;
  }
  if (g_fail) return 1;
  std::printf("AXI BRIDGE TB PASS [%d-bit AXI, %s]: %llu txns (%llu rd1, %llu rd-line, "
              "%llu wr1, %llu wr-line, %llu quiesce pulses, %llu out-of-window, %llu error clears, %llu resets, "
              "memory compared %llu times) in %llu cycles; %s\n",
              kDw * 8, cfg.Describe().c_str(), U(done), U(count[RD1]), U(count[RDL]), U(count[WR1]), U(count[WRL]),
              U(n_quiesce), U(n_outside), U(n_clear), U(n_reset), U(n_compare), U(cyc), axi.Stats().c_str());
  std::printf("  a line read waits for its write %llu, for another line %llu, a single read waits %llu, a B comes "
              "while a read is taken %llu or open %llu, 4 writes open %llu cycles, quiesced with writes open %llu "
              "cycles, two errors in a cycle %llu, reset with writes open %llu\n"
              "  4 reads open %llu cycles, quiesced with reads open %llu cycles, two reads without a gap %llu, a read "
              "outside of the window behind others %llu, reset with reads open %llu\n"
              "  a line is written while reads are open %llu, a word written meanwhile comes old %llu or new %llu\n",
              U(s_waits), U(s_near), U(s_waits_single), U(s_b_now), U(s_beside), U(s_full), U(s_held), U(s_errors),
              U(s_reset), U(s_reads_full), U(s_reads_held), U(s_no_gap), U(s_outside_between), U(s_reads_reset),
              U(s_write_beside), U(s_old), U(s_new));
  if (txns >= 20000 && cfg.wlat_max >= 40 &&
      (!s_waits || !s_near || !s_waits_single || !s_b_now || !s_beside || !s_full || !s_held || !s_errors || !s_reset ||
       !s_reads_full || !s_reads_held || !s_no_gap || !s_outside_between || !s_reads_reset || !s_write_beside || !s_old || !s_new)) {
    std::fprintf(stderr, "AXI BRIDGE TB FAIL: one of these never came\n");
    return 1;
  }
  return 0;
}
