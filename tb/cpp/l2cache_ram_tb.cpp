// Check the L2 data port on every clock. A read takes exactly LAT edges and
// the last response must stay visible through writes and disabled cycles.
#include "Vslop_l2_ram.h"
#include "verilated.h"

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <optional>
#include <vector>

int main() {
  VerilatedContext context;
  context.randReset(2);
  context.randSeed(37);
  Vslop_l2_ram dut{&context};
  using Line = std::array<uint32_t, 16>;
  std::vector<Line> memory(L2_RAM_DEPTH);
  std::deque<std::optional<Line>> pipe(L2_RAM_LAT - 1);
  std::optional<Line> response;
  unsigned cycle = 0;
  auto tick = [&](unsigned addr, uint64_t mask, bool enable = true) {
    ++cycle;
    dut.en_i = enable;
    dut.addr_i = addr;
    dut.we_i = mask;
    for (unsigned w = 0; w < 16; ++w)
      dut.wdata_i[w] = (cycle * 16 + w) * 0x9e3779b9u;

    // Snapshot at issue. A following write may change this same line before
    // the read completes. Ignore the undefined output until the first reply.
    pipe.emplace_back();
    if (enable && !mask) pipe.back() = memory[addr];
    if (enable && mask) {
      for (unsigned b = 0; b < 64; ++b) {
        if (!(mask >> b & 1)) continue;
        const uint32_t bits = 0xffu << (8 * (b % 4));
        auto& word = memory[addr][b / 4];
        word = (word & ~bits) | (dut.wdata_i[b / 4] & bits);
      }
    }
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    if (pipe.front()) response = pipe.front();
    pipe.pop_front();
    if (!response) return;
    for (unsigned w = 0; w < 16; ++w) {
      if (dut.rdata_o[w] != (*response)[w]) {
        std::fprintf(stderr, "L2 RAM LAT=%d cycle %u word %u: got %08x expected %08x\n",
                     L2_RAM_LAT, cycle, w, dut.rdata_o[w], (*response)[w]);
        std::exit(1);
      }
    }
  };

  // All addresses, including both sides of every cascaded memory boundary.
  for (unsigned a = 0; a < L2_RAM_DEPTH; ++a) tick(a, UINT64_MAX);
  for (unsigned a = L2_RAM_DEPTH; a > 0; --a) tick(a - 1, 0);
  for (int i = 0; i < 2 * L2_RAM_LAT; ++i) tick(0, UINT64_MAX);
  for (unsigned b = 0; b < 64; ++b) {
    const unsigned a = b % 2 ? L2_RAM_DEPTH - 1 : 0;
    tick(a, 0);
    tick(a, uint64_t{1} << b);
    tick(a, 0);
    tick(a, UINT64_MAX, false);
    tick(a, 0);
    tick(a, 0xaaaaaaaaaaaaaaaaULL);
    tick(a, 0x5555555555555555ULL);
    tick(a, 0);
  }
  for (int i = 0; i < 2 * L2_RAM_LAT; ++i) tick(1, 0, false);
  dut.final();
  std::printf("L2 RAM PASS: %d lines, LAT=%d, %u cycles\n", L2_RAM_DEPTH, L2_RAM_LAT, cycle);
}
