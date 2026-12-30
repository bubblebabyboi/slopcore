/* Run the same timed instruction sequences on bare metal and Linux (#115).
 * Warm each sequence and summarize 20 samples. A disturbance can
 * add time. No clean sample may finish in fewer cycles than the dependency
 * chain. Require at least one exact undisturbed sample for each length. */
#include "slop_time.h"

#define CHAIN(n)                                                           \
  static __attribute__((noinline)) int chain##n(uint64_t hz) {              \
    unsigned exact = 0, disturbed = 0;                                      \
    uint64_t best = UINT64_MAX;                                            \
    for (int i = 0; i < 24; ++i) {                                         \
      uint64_t x = 0;                                                      \
      SLOP_KEEP(x);                                                        \
      slop_timer_t t = slop_timer_start();                                 \
      __asm__ volatile(".option push\n.option norvc\n.rept " #n            \
                       "\naddi %0, %0, 1\n.endr\n.option pop" : "+r"(x));    \
      const slop_time_t r = slop_timer_stop(t);                            \
      if (x != n || r.cycles > UINT64_MAX / 1000000000ULL ||      \
          r.ns != r.cycles * 1000000000ULL / hz) return 1;                 \
      if (i < 4) continue;                                                 \
      if (r.interrupts || r.traps) { ++disturbed; continue; }              \
      if (r.cycles == n) ++exact;                                          \
      if (r.cycles < best) best = r.cycles;                                \
    }                                                                      \
    SLOP_TIME_PRINTF("TIMER_PAIR adds=%u best=%lu ns=%lu exact=%u "        \
                     "disturbed=%u runs=20\n", n, (unsigned long)best,      \
                     (unsigned long)slop_cycles_to_ns(best), exact,        \
                     disturbed);                                           \
    return best != n || !exact;                                            \
  }

CHAIN(0)
CHAIN(1)
CHAIN(25)
CHAIN(100)
CHAIN(1000)

int main(void) {
  const uint64_t hz = slop_time_hz();
  SLOP_TIME_PRINTF("TIMER_PAIR hz=%lu cost=%lu\n", (unsigned long)hz,
                   (unsigned long)slop_timer_cost());
  if (!hz) return 1;
  int failed = chain0(hz);
  failed |= chain1(hz);
  failed |= chain25(hz);
  failed |= chain100(hz);
  failed |= chain1000(hz);
  SLOP_TIME_PRINTF("TIMER_PAIR %s\n", failed ? "FAIL" : "PASS");
  return failed;
}
