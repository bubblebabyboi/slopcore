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
    if (!dut.wired || dut.core_n != released || dut.reset != reset) {
      std::fprintf(stderr, "Edge %d, wiring OK %d, core released %d (expected %d), MMCM reset %d (expected %d)\n",
                   edge, dut.wired, dut.core_n, released, dut.reset, reset);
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
  if (dut.rtc_inc != (1000000000ULL << 24) / 322265625) {
    std::fprintf(stderr, "Unexpected reset RTC increment %u\n", dut.rtc_inc);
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
  std::puts("MMCM TEST PASS: wiring, SDK and Shell resets, lock loss and restart");
}
