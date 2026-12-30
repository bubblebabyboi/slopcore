// Arithmetic shared by slop_host and the host-only calibration tests (#119).
#ifndef SLOP_CLOCK_MEASURE_H
#define SLOP_CLOCK_MEASURE_H

#include <inttypes.h>
#include <stdbool.h>
#include <stdio.h>

struct clk_stamp {
  int64_t ns, maxerror_us, unit_ns;
};

// adjtimex supplies the timestamp and time-service error in one response.
// STA_NANO affects only the timestamp fraction here. Both error fields
// are always in microseconds.
static inline bool clk_stamp_from_timex(struct clk_stamp *stamp, int64_t sec, int64_t fraction,
                                        bool nano, int64_t maxerror_us, int64_t precision_us) {
  const int unit = nano ? 1 : 1000;
  const __int128 ns = (__int128)sec * 1000000000 + (__int128)fraction * unit;
  if (fraction < 0 || fraction >= 1000000000 / unit || ns < 0 || ns > INT64_MAX ||
      maxerror_us < 0 || precision_us < 0 || maxerror_us > INT64_MAX - precision_us)
    return false;
  *stamp = (struct clk_stamp){.ns = (int64_t)ns, .maxerror_us = maxerror_us + precision_us, .unit_ns = unit};
  return true;
}

struct clk_point {
  uint64_t cyc;
  int64_t ns, half;     // midpoint and uncertainty of the counter read, in ns
  int64_t maxerror_us;  // host error plus clock precision, negative if unknown
};

// Choose the tightest counter read, keeping the uncertainty from that
// read's own timestamps. Each side must fit within the reported radius.
static inline void clk_consider(struct clk_point *best, struct clk_stamp a, uint64_t cycles,
                                struct clk_stamp b) {
  if (b.ns < a.ns) return;
  const __int128 span = (__int128)b.ns - a.ns;
  const __int128 half = (span + 1) / 2 + (a.unit_ns > b.unit_ns ? a.unit_ns : b.unit_ns);
  if (half >= best->half) return;
  const int64_t error = a.maxerror_us < 0 || b.maxerror_us < 0 ? -1 :
                        a.maxerror_us > b.maxerror_us ? a.maxerror_us : b.maxerror_us;
  *best = (struct clk_point){.cyc = cycles, .ns = (int64_t)(a.ns + span / 2),
                             .half = (int64_t)half, .maxerror_us = error};
}

struct clk_measurement {
  uint64_t cycles, ns;
  uint32_t hz;          // nearest whole Hz for the DTB and the SDK, zero if invalid
  uint64_t error_ppb;   // strict upper bound, zero means unknown
};

static inline struct clk_measurement clk_measure(struct clk_point p, struct clk_point q) {
  typedef unsigned __int128 wide;
  const wide billion = 1000000000;
  struct clk_measurement m = {0};
  if (q.ns <= p.ns) return m;
  m.ns = (uint64_t)q.ns - (uint64_t)p.ns;
  m.cycles = q.cyc - p.cyc;  // unsigned difference across a counter wrap
  const wide scaled = m.cycles * billion;
  const wide rounded = (scaled + m.ns / 2) / m.ns;
  if (!rounded || rounded > UINT32_MAX) return m;
  m.hz = (uint32_t)rounded;

  if (p.half < 0 || q.half < 0 || p.maxerror_us < 0 || q.maxerror_us < 0) return m;
  const wide err = (wide)p.half + q.half + ((wide)p.maxerror_us + q.maxerror_us) * 1000;
  if (err >= m.ns || m.cycles <= 1) return m;

  // Allow one tick for counter quantization. For C in cycles +/- 1 and
  // T in ns +/- err, |C*1e9 - hz*T| <= residual + 1e9 + hz*err. Use
  // lower bounds on both C*1e9 and hz*T to cover relative error in rate
  // and in time. Round up strictly for the "error below" report.
  const wide nominal = rounded * m.ns;
  const wide residual = nominal > scaled ? nominal - scaled : scaled - nominal;
  const wide low = rounded * (m.ns - err), ticks = scaled - billion;
  const wide bound = (residual + billion + rounded * err) * billion / (low < ticks ? low : ticks) + 1;
  if (bound <= UINT64_MAX) m.error_ppb = (uint64_t)bound;
  return m;
}

static inline void clk_write_info(FILE *out, struct clk_measurement m) {
  fprintf(out, "core_clk_cycles=%" PRIu64 "\ncore_clk_interval_ns=%" PRIu64 "\n", m.cycles, m.ns);
  if (m.error_ppb) fprintf(out, "core_clk_error_ppb=%" PRIu64 "\n", m.error_ppb);
  else fputs("core_clk_error_ppb=unknown\n", out);
}
#endif
