// No analog clock model. Drive edges individually so loss of lock
// can happen between them, even while the input clock has stopped.
#include "Vmmcm_test.h"

#include <cstdio>
#include <cstdlib>
#include <initializer_list>

int main() {
  Vmmcm_test dut;
  int edge = 0;
  auto check = [&](bool released, bool reset) {
    dut.eval();
    // Bits 0 through 4 cover all five fixed profiles.
    constexpr int profiles = 0b11111;
    if (dut.wired != profiles || dut.core_n != (released ? profiles : 0) || dut.reset != (reset ? profiles : 0)) {
      std::fprintf(stderr, "Edge %d, wiring mask %d, release mask %d (expected %d), reset mask %d (expected %d)\n",
                   edge, dut.wired, dut.core_n, released ? profiles : 0, dut.reset, reset ? profiles : 0);
      std::exit(1);
    }
  };
  auto tick = [&](bool released, bool reset) {
    ++edge;
    dut.clk = 1;
    check(released, reset);
    dut.clk = 0;
    check(released, reset);
  };

  dut.clk = dut.grant = 0;
  dut.shell_n = dut.sdk_n = 1;
  dut.eval();
  dut.shell_n = 0;
  tick(false, true);
  if (dut.rtc_250 != (4u << 24) ||
      dut.rtc_254 != (1000000000ULL << 24) / 254605263 ||
      dut.rtc_266 != (1000000000ULL << 24) / 266666667 ||
      dut.rtc_300 != (1000000000ULL << 24) / 300000000 ||
      dut.rtc_322 != (1000000000ULL << 24) / 322265625) {
    std::fprintf(stderr, "Unexpected reset RTC increments %u, %u, %u, %u and %u\n",
                 dut.rtc_250, dut.rtc_254, dut.rtc_266, dut.rtc_300, dut.rtc_322);
    return 1;
  }
  dut.shell_n = 1;
  for (int i = 0; i < 3; ++i) tick(false, true);
  for (int i = 0; i < 8; ++i) tick(false, false);
  dut.sdk_n = 0;
  dut.grant = 1;
  for (int i = 0; i < 8; ++i) tick(false, false);  // SDK still holds reset
  dut.sdk_n = 1;
  tick(true, false);
  dut.sdk_n = 0;
  check(false, false);
  dut.sdk_n = 1;
  tick(true, false);

  // A brief dropout between edges, then sustained loss through a restart.
  for (bool brief : {true, false}) {
    dut.grant = 0;
    check(false, false);  // no clock edge
    dut.grant = brief;
    check(false, false);
    for (int i = 0; i < 2; ++i) tick(false, false);
    for (int i = 0; i < 4; ++i) tick(false, true);  // 16 ns
    tick(false, false);
    if (!brief) {
      for (int i = 0; i < 8; ++i) tick(false, false);
      dut.grant = 1;
    }
    for (int i = 0; i < 6; ++i) tick(false, false);
    tick(true, false);
  }
  dut.shell_n = 0;
  check(false, true);
  dut.final();
  std::puts("MMCM TEST PASS: 250, 254, 266, 300 and 322 profiles, RTC increments, wiring, SDK and Shell resets, lock loss and restart");
}
