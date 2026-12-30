/* Compare identical retired instructions at identical PCs with different
 * rates of wrong direction guesses. See README.md for the interpretation. */
#include "slop_events.h"

extern slop_perf_t k_recovery(uint64_t trips, uint64_t mask, uint64_t seed, uint64_t stripes);

static const uint8_t events[SLOP_MAX_EVENTS] = {
    SLOP_MHPMEVENT_EVENT_BRANCH,     SLOP_MHPMEVENT_EVENT_BRANCHMISS,
    SLOP_MHPMEVENT_EVENT_ICACHEMISS, SLOP_MHPMEVENT_EVENT_EXCEPTION,
    SLOP_MHPMEVENT_EVENT_INTERRUPT,
};

typedef struct {
  uint64_t cycles, misses;
} sample_t;

_Static_assert(MICRO_ITERS > 0, "need a positive trip count");

/* Use the same PCs to warm the entire counter window, including the
 * instructions after the call. ICacheMiss counts speculative fetches too. */
__attribute__((noinline, noclone))
static slop_perf_t measure(slop_events_t *e, uint64_t trips, uint64_t mask, uint64_t seed) {
  const uint64_t stripes = 0xaaaaaaaaaaaaaaaaUL;
  slop_events_start(e, events, sizeof events);
  const slop_perf_t p = k_recovery(trips, mask, seed, stripes);
  slop_events_stop(e);
  return p;
}

static sample_t sample(uint64_t mask, uint64_t seed) {
  slop_events_t e;
  measure(&e, 256, mask, seed);
  const slop_perf_t p = measure(&e, MICRO_ITERS, mask, seed);

  slop_printf("RECOVERY seed=%lx mask=%08lx cycles=%lu instret=%lu branches=%lu "
              "misses=%lu imiss=%lu exceptions=%lu interrupts=%lu\n",
              seed, mask, p.cycles, p.instret, e.count[0], e.count[1], e.count[2], e.count[3], e.count[4]);
  /* Ten setup instructions, 62 pairs, and the loop counter and branch.
   * The two instret snapshots span both rdcycle instructions. */
  SLOP_CHECK(p.instret == 136UL * MICRO_ITERS + 3);
  SLOP_CHECK(e.count[0] == 63UL * MICRO_ITERS && e.count[1] <= e.count[0]);
  SLOP_CHECK(!e.count[2] && !e.count[3] && !e.count[4]);
  return (sample_t){p.cycles, e.count[1]};
}

int main(void) {
  const uint64_t seeds[] = {0x129da5UL, 0x631e7bUL};
  const uint64_t masks[] = {0x00010000UL, 0x01010100UL, 0xfffffffeUL};
  for (int s = 0; s < 2; s++) {
    const sample_t base = sample(0, seeds[s]);
    for (int i = 0; i < 3; i++) {
      const uint64_t mask = masks[s ? 2 - i : i];
      const sample_t p = sample(mask, seeds[s]);
      SLOP_CHECK(p.misses > base.misses && p.cycles > base.cycles);
      const uint64_t dc = p.cycles - base.cycles, dm = p.misses - base.misses;
      slop_printf("RECOVERY seed=%lx mask=%08lx extra_cycles=%lu extra_misses=%lu cycles_per_extra_miss=",
                  seeds[s], mask, dc, dm);
      slop_print_fixed((double)dc / (double)dm, 3);
      slop_putc('\n');
    }
  }
  return 0;
}
