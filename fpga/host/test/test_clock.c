// Pure arithmetic and --info serialization. No FPGA, SDK or host clock.
#include "../clock_measure.h"
#include <assert.h>
#include <string.h>

static void check_info(struct clk_measurement m, const char *text) {
  FILE *out = tmpfile();
  assert(out);
  clk_write_info(out, m);
  rewind(out);
  char buf[256] = {0};
  assert(fread(buf, 1, sizeof buf, out) == strlen(text));
  assert(!strcmp(buf, text));
  assert(!fclose(out));
}

static void stamps(void) {
  // The error increases then drops during the sampling loop. The narrow
  // middle reading must keep its own bound even when the last one is lower.
  struct clk_stamp a, b;
  struct clk_point best = {.half = INT64_MAX};
  assert(clk_stamp_from_timex(&a, 2, 123456, false, 5, 1));
  assert(clk_stamp_from_timex(&b, 2, 123458, false, 6, 1));
  clk_consider(&best, a, 1, b);
  assert(best.ns == 2123457000 && best.half == 2000 && best.maxerror_us == 7);
  assert(clk_stamp_from_timex(&a, 2, 123459000, true, 4000, 1));
  assert(clk_stamp_from_timex(&b, 2, 123459031, true, 3000, 1));
  clk_consider(&best, a, 2, b);
  assert(clk_stamp_from_timex(&a, 2, 123460, false, 1, 1));
  assert(clk_stamp_from_timex(&b, 2, 123460, false, 1, 1));
  clk_consider(&best, a, 3, b);
  assert(best.cyc == 2 && best.ns == 2123459015 && best.half == 17 && best.maxerror_us == 4001);

  best.half = INT64_MAX;
  assert(clk_stamp_from_timex(&b, 2, 123460011, true, 100, 0));
  clk_consider(&best, b, 4, a);  // backwards time
  assert(best.half == INT64_MAX);
  clk_consider(&best, a, 5, b);
  assert(best.half == 1006 && best.maxerror_us == 100);  // microseconds on the first side
  b.maxerror_us = -1;
  best.half = INT64_MAX;
  clk_consider(&best, a, 6, b);
  assert(best.maxerror_us < 0);
  assert(!clk_stamp_from_timex(&a, 2, 1000000, false, 0, 1));
  assert(!clk_stamp_from_timex(&a, 2, 1000000000, true, 0, 1));
  assert(!clk_stamp_from_timex(&a, 2, 1, true, -1, 1));
  assert(!clk_stamp_from_timex(&a, 2, 1, true, INT64_MAX, 1));
  assert(!clk_stamp_from_timex(&a, INT64_MAX, 1, true, 0, 1));
}

// Check all corners of the uncertainty interval directly in both units.
// No division or floating-point rounding in the reference comparison.
static void corners(uint64_t cycles, int64_t ns, int64_t error) {
  struct clk_point a = {0}, b = {.cyc = cycles, .ns = ns, .half = error};
  const struct clk_measurement m = clk_measure(a, b);
  assert(m.error_ppb);
  for (int i = -1; i <= 1; i += 2)
    for (int j = -1; j <= 1; j += 2) {
      const __int128 x = (__int128)(cycles + i) * 1000000000;
      const __int128 y = (__int128)m.hz * (ns + j * error);
      const __int128 diff = (x > y ? x - y : y - x) * 1000000000;
      assert(diff < x * m.error_ppb && diff < y * m.error_ppb);
    }
}

int main(void) {
  stamps();
  // Synthetic counts at the two reported rates in the 250 MHz clock
  // record. The actual endpoint uncertainties were not saved. Use unequal
  // ones here so doubling the last endpoint would fail.
  struct clk_point a = {.cyc = UINT64_MAX - 17, .ns = 100, .half = 5, .maxerror_us = 4000};
  struct clk_point b = {.cyc = a.cyc + 29999965164, .ns = a.ns + 120000000000,
                        .half = 13, .maxerror_us = 3000};
  struct clk_measurement m = clk_measure(a, b);
  assert(m.hz == 249999710 && m.error_ppb == 58339);
  b.cyc = a.cyc + 149999834340;
  b.ns = a.ns + 600000000000;
  m = clk_measure(a, b);
  assert(m.hz == 249999724 && m.error_ppb == 11668);
  check_info(m, "core_clk_cycles=149999834340\ncore_clk_interval_ns=600000000000\n"
                "core_clk_error_ppb=11668\n");
  a.maxerror_us = -1;
  m = clk_measure(a, b);
  assert(m.hz == 249999724 && !m.error_ppb);
  check_info(m, "core_clk_cycles=149999834340\ncore_clk_interval_ns=600000000000\n"
                "core_clk_error_ppb=unknown\n");
  a.maxerror_us = 4000;
  b.maxerror_us = -1;
  assert(!clk_measure(a, b).error_ppb);

  a = (struct clk_point){0};
  b = (struct clk_point){.cyc = 25, .ns = 100};
  assert(clk_measure(a, b).error_ppb == 41666667);  // one tick out of 24
  b.half = 100;
  assert(!clk_measure(a, b).error_ppb);            // no positive lower bound
  b = (struct clk_point){.cyc = 1, .ns = 4};
  assert(!clk_measure(a, b).error_ppb);
  assert(!clk_measure(b, a).hz && !clk_measure(a, a).hz);
  b = (struct clk_point){.cyc = 500000001, .ns = 2000000000};
  m = clk_measure(a, b);
  assert(m.hz == 250000001 && m.error_ppb == 5);   // half Hz, rounds up
  b = (struct clk_point){.cyc = 250000001, .ns = 1000000004};
  assert(clk_measure(a, b).error_ppb == 5);       // exactly 4 ppb, strictly below 5
  b = (struct clk_point){.cyc = UINT64_MAX, .ns = 1};
  assert(!clk_measure(a, b).hz);
  a.ns = INT64_MIN;
  b.ns = INT64_MAX;
  assert(clk_measure(a, b).hz == 1000000000);
  a.maxerror_us = INT64_MAX;
  assert(!clk_measure(a, b).error_ppb);

  for (int64_t n = 2; n < 512; n++)
    for (int64_t err = 0; err < 4 * n; err += n - 1)
      corners(n, 4 * n + n % 3, err);
  corners(149999834340, 600000000000, 7000018);
  corners(250000001, 1000000004, 0);
  puts("Clock calibration tests passed");
}
