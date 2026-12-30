// Arithmetic shared by slop_host and the host-only calibration tests (#119).
#ifndef SLOP_CLOCK_MEASURE_H
#define SLOP_CLOCK_MEASURE_H

#include <inttypes.h>
#include <stdio.h>

struct clk_point {
  uint64_t cyc;
  int64_t ns, half;     // midpoint and uncertainty of the counter read, in ns
  int64_t maxerror_us;  // reported by the host time service, negative if unknown
};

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
