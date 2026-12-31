/* Optional process-wide accounting for the Linux timer (#123).
 * Sample outside the two Slopcore timer reads. The getrusage calls
 * must not themselves appear in the block's hardware trap count. */
#ifndef SLOP_PROCESS_TIME_H
#define SLOP_PROCESS_TIME_H

#include <stdint.h>
#include <sys/resource.h>

typedef struct {
  uint64_t cpu_us;       /* user + system CPU time across all threads */
  uint64_t voluntary;    /* switches away while waiting */
  uint64_t involuntary;  /* switches away on preemption */
  int valid;
} slop_process_time_t;

static inline slop_process_time_t slop_process_usage_(const struct rusage *u) {
  slop_process_time_t p = {0, 0, 0, 0};
  if (!u || u->ru_nvcsw < 0 || u->ru_nivcsw < 0 ||
      u->ru_utime.tv_sec < 0 || u->ru_stime.tv_sec < 0 ||
      u->ru_utime.tv_usec < 0 || u->ru_utime.tv_usec >= 1000000 ||
      u->ru_stime.tv_usec < 0 || u->ru_stime.tv_usec >= 1000000)
    return p;
  /* Two nonnegative signed time_t values fit in a uint64_t. */
  const uint64_t seconds = (uint64_t)u->ru_utime.tv_sec + (uint64_t)u->ru_stime.tv_sec;
  const uint64_t us = (uint64_t)u->ru_utime.tv_usec + (uint64_t)u->ru_stime.tv_usec;
  if (seconds > (UINT64_MAX - us) / 1000000) return p;
  p.cpu_us = seconds * 1000000 + us;
  p.voluntary = (uint64_t)u->ru_nvcsw;
  p.involuntary = (uint64_t)u->ru_nivcsw;
  p.valid = 1;
  return p;
}

static inline slop_process_time_t slop_process_sample(void) {
  struct rusage u;
  return slop_process_usage_(getrusage(RUSAGE_SELF, &u) == 0 ? &u : 0);
}

/* Both samples must come from the same process. An unavailable or
 * backwards counter invalidates the interval, even if the rest look OK. */
static inline slop_process_time_t slop_process_delta(slop_process_time_t a,
                                                     slop_process_time_t b) {
  slop_process_time_t d = {0, 0, 0, 0};
  if (!a.valid || !b.valid || a.cpu_us > b.cpu_us ||
      a.voluntary > b.voluntary || a.involuntary > b.involuntary)
    return d;
  d.cpu_us = b.cpu_us - a.cpu_us;
  d.voluntary = b.voluntary - a.voluntary;
  d.involuntary = b.involuntary - a.involuntary;
  d.valid = 1;
  return d;
}

/* Pass interrupts and traps from slop_timer_stop. Reject unknown samples. */
static inline int slop_process_disturbed(slop_process_time_t d,
                                         uint32_t interrupts, uint32_t traps) {
  return !d.valid || d.voluntary || d.involuntary || interrupts || traps;
}

#endif
