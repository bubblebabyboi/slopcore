/* Native test of the accounting API. Define SLOP_PROCESS_CSR on Linux
 * running on Slopcore to also record hardware timestamps. */
#include "slop_process_time.h"

#include <assert.h>
#include <inttypes.h>
#include <stdio.h>
#include <time.h>
#ifdef SLOP_PROCESS_CSR
#include "slop_time.h"
#endif

static void test_counters(void) {
  struct rusage r = {0};
  r.ru_utime.tv_usec = 999900;
  r.ru_stime.tv_sec = 2;
  r.ru_nvcsw = 10;
  r.ru_nivcsw = 11;
  slop_process_time_t a = slop_process_usage_(&r);
  assert(a.valid && a.cpu_us == 2999900);
  r.ru_utime.tv_sec++;
  r.ru_utime.tv_usec = 10;
  r.ru_stime.tv_usec = 30;
  slop_process_time_t b = slop_process_usage_(&r);
  slop_process_time_t d = slop_process_delta(a, b);
  assert(d.valid && d.cpu_us == 140 && !slop_process_disturbed(d, 0, 0));
  assert(slop_process_disturbed(d, 1, 0));
  assert(slop_process_disturbed(d, 0, 1));
  assert(!slop_process_delta(b, a).valid);
  b.voluntary += 2;
  d = slop_process_delta(a, b);
  assert(d.voluntary == 2 && !d.involuntary && slop_process_disturbed(d, 0, 0));
  b.voluntary -= 2;
  b.involuntary++;
  d = slop_process_delta(a, b);
  assert(!d.voluntary && d.involuntary == 1 && slop_process_disturbed(d, 0, 0));
  b.involuntary = 0;
  assert(!slop_process_delta(a, b).valid);
  b = slop_process_usage_(NULL);
  assert(!slop_process_delta(a, b).valid && !slop_process_delta(b, a).valid);
  assert(slop_process_disturbed(b, 0, 0));
  r.ru_utime.tv_sec = INT64_MAX;
  assert(!slop_process_usage_(&r).valid);
  r.ru_utime.tv_sec = 0;
  r.ru_stime.tv_usec = 1000000;
  assert(!slop_process_usage_(&r).valid);
  r.ru_stime.tv_usec = 0;
  r.ru_nvcsw = -1;
  assert(!slop_process_usage_(&r).valid);
}

int main(void) {
  test_counters();
  const struct timespec wait = {0, 20000000};
  uint32_t interrupts = 0, traps = 0;
#ifdef SLOP_PROCESS_CSR
  (void)slop_time_hz();
  (void)slop_timer_cost();
#endif
  const slop_process_time_t before = slop_process_sample();
#ifdef SLOP_PROCESS_CSR
  const slop_timer_t start = slop_timer_start();
#endif
  const int rc = nanosleep(&wait, NULL);
#ifdef SLOP_PROCESS_CSR
  const slop_time_t wall = slop_timer_stop(start);
  interrupts = wall.interrupts;
  traps = wall.traps;
#endif
  const slop_process_time_t delta = slop_process_delta(before, slop_process_sample());
  if (rc || !delta.valid) return 1;
#ifdef SLOP_PROCESS_CSR
  printf("wall=%" PRIu64 " ns interrupts=%u traps=%u ", wall.ns, interrupts, traps);
#endif
  printf("process=%" PRIu64 " us voluntary=%" PRIu64 " involuntary=%" PRIu64 "\n",
         delta.cpu_us, delta.voluntary, delta.involuntary);
#ifdef __linux__
  /* Sleep should deschedule this thread. A trap alone cannot pass the check. */
  if (!delta.voluntary && !delta.involuntary) return 1;
#endif
  if ((delta.voluntary || delta.involuntary) &&
      !slop_process_disturbed(delta, interrupts, traps)) return 1;
  puts("PROCESS TIMER PASS");
  return 0;
}
