/* Build inside Debian with cc -O2 -Wall -Wextra -o slop-count slop-count.c
 * Run as root on the single-hart F2 guest. Child output is untouched.
 *   SLOP_CLOCK_HZ=250000000 ./slop-count gcc 1 gcc -c example.c
 * stderr gets a SLOP_COUNT record after the command. The interval includes
 * starting and reaping it, kernel work, interrupts and other tasks on CPU 0.
 * Wall cycles use the optional supplied frequency. block_cycles come from
 * the independent Slopcore timer. PMU cycles bracket both timers. */
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <setjmp.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __linux__
#include <linux/perf_event.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#endif

extern char **environ;

static int positive(const char *s, uint64_t *n) {
  if (!*s || s[strspn(s, "0123456789")]) return 0;
  errno = 0;
  *n = strtoull(s, NULL, 10);
  return !errno && *n;
}

#if defined(__riscv) && __riscv_xlen == 64
/* Probe before counting. Older images may trap on the custom CSR.
 * Same four-pair calibration as sw/sdk/include/slop_time.h. */
static sigjmp_buf probe;
static void unsupported(int sig) { siglongjmp(probe, sig); }
static uint64_t calibrate(void) {
  struct sigaction saved, action = {.sa_handler = unsupported};
  sigemptyset(&action.sa_mask);
  if (sigaction(SIGILL, &action, &saved)) return UINT64_MAX;
  volatile uint64_t best = UINT64_MAX;
  if (!sigsetjmp(probe, 1)) {
    for (int i = 0; i < 4; i++) {
      uint64_t a, b;
      __asm__ volatile(".balign 8\n\tcsrr %0, 0xcc0\n\tcsrr %1, 0xcc0"
                       : "=&r"(a), "=r"(b) : : "memory");
      if (b - a < best) best = b - a;
    }
  } else {
    best = UINT64_MAX;
  }
  if (sigaction(SIGILL, &saved, NULL)) return UINT64_MAX;
  return best;
}
static inline uint64_t block_clock(void) {
  uint64_t v;
  __asm__ volatile(".balign 8\n\tcsrr %0, 0xcc0" : "=r"(v) : : "memory");
  return v;
}
#else
static uint64_t calibrate(void) { return UINT64_MAX; }
static uint64_t block_clock(void) { return 0; }
#endif

/* Two fixed counters and seven of the eight programmable counters.
 * See sw/linux/dts/slop-pmu.dtsi and docs/CSRS.md (mhpmevent). */
static const char *const names[] = {
    "cycles", "instructions", "branches", "direction_misses", "jump_misses",
    "icache_misses", "dcache_misses", "itlb_misses", "dtlb_misses"};
enum { N = sizeof names / sizeof names[0] };
static struct {
  uint64_t nr, enabled, running;
  struct { uint64_t value, id; } item[N];
} counts;
static const char *stage, *event;
static int error;
static void fail(const char *where, const char *what, int code) {
  stage = where;
  event = what;
  error = code;
}

#ifdef __linux__
static int fd[N], opened;
static uint64_t ids[N];
static void start(void) {
  static const uint64_t config[] = {
      PERF_COUNT_HW_CPU_CYCLES, PERF_COUNT_HW_INSTRUCTIONS, 1, 2, 4, 17, 20, 21, 22};
  _Static_assert(sizeof config / sizeof config[0] == N, "missing event");
  for (int i = 0; i < N; i++) {
    struct perf_event_attr a = {0};
    a.size = sizeof a;
    a.type = i < 2 ? PERF_TYPE_HARDWARE : PERF_TYPE_RAW;
    a.config = config[i];
    a.disabled = a.pinned = i == 0;
    a.read_format = PERF_FORMAT_GROUP | PERF_FORMAT_ID | PERF_FORMAT_TOTAL_TIME_ENABLED |
                    PERF_FORMAT_TOTAL_TIME_RUNNING;
    fd[i] = syscall(SYS_perf_event_open, &a, -1, 0, i ? fd[0] : -1, PERF_FLAG_FD_CLOEXEC);
    if (fd[i] < 0) return fail("open", names[i], errno);
    opened++;
    if (ioctl(fd[i], PERF_EVENT_IOC_ID, &ids[i])) return fail("id", names[i], errno);
  }
  if (ioctl(fd[0], PERF_EVENT_IOC_RESET, PERF_IOC_FLAG_GROUP)) return fail("reset", "group", errno);
  if (ioctl(fd[0], PERF_EVENT_IOC_ENABLE, PERF_IOC_FLAG_GROUP)) fail("enable", "group", errno);
}
static void stop(void) {
  if (ioctl(fd[0], PERF_EVENT_IOC_DISABLE, PERF_IOC_FLAG_GROUP)) return fail("disable", "group", errno);
  ssize_t got;
  do { got = read(fd[0], &counts, sizeof counts); } while (got < 0 && errno == EINTR);
  if (got != sizeof counts || counts.nr != N) return fail("read", "group", got < 0 ? errno : EIO);
  if (!counts.running || counts.running != counts.enabled) return fail("schedule", "group", EBUSY);
  for (int i = 0; i < N; i++) {
    if (counts.item[i].id != ids[i]) return fail("mismatch", names[i], EPROTO);
    if (i < 2 && !counts.item[i].value) return fail("zero", names[i], EIO);
  }
}
static void release(void) {
  while (opened) close(fd[--opened]);
}
#else
static void start(void) { fail("open", "group", ENOTSUP); }
static void stop(void) {}
static void release(void) {}
#endif

static uint64_t raw_ns(void) {
  struct timespec t;
  if (clock_gettime(CLOCK_MONOTONIC_RAW, &t)) return 0;
  return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

int main(int argc, char **argv) {
  const char *label = argc > 1 ? argv[1] : "";
  const char *hz = getenv("SLOP_CLOCK_HZ");
  uint64_t run, freq = 0;
  if (argc < 4 || !*label || label[strspn(label, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")] ||
      !positive(argv[2], &run) || (hz && (!positive(hz, &freq) || freq > UINT32_MAX))) {
    fputs("SLOP_COUNT status=invalid usage=slop-count_LABEL_RUN_CMD_[ARGS...]\n", stderr);
    return 2;
  }

  uint64_t cost = calibrate();
  start();
  if (stage) release();
  uint64_t before = raw_ns();
  uint64_t t0 = cost == UINT64_MAX ? 0 : block_clock();
  pid_t child;
  int status = 0;
  int rc = posix_spawnp(&child, argv[3], NULL, NULL, &argv[3], environ);
  const char *operation = "spawn";
  if (!rc) {
    pid_t result;
    do { result = waitpid(child, &status, 0); } while (result < 0 && errno == EINTR);
    if (result < 0) {
      operation = "wait";
      rc = errno;
    }
  }
  uint64_t ticks = cost == UINT64_MAX ? 0 : block_clock() - t0;
  uint64_t after = raw_ns();
  if (!stage) stop();
  release();

  int exited = !rc && WIFEXITED(status) ? WEXITSTATUS(status) : -1;
  int sig = !rc && WIFSIGNALED(status) ? WTERMSIG(status) : 0;
  if (!before || after <= before) fail("clock", "wall", EIO);
  if (rc) fail(operation, "command", rc);
  const char *state = exited ? "command_failed" : stage ? "unavailable" : "ok";

  /* Write one complete record, even on a failed exec or PMU setup. */
  char *line = NULL;
  size_t size = 0;
  FILE *out = open_memstream(&line, &size);
  if (!out) return 1;
  fprintf(out, "SLOP_COUNT label=%s run=%" PRIu64 " status=%s", label, run, state);
  if (before && after > before) {
    uint64_t ns = after - before;
    fprintf(out, " wall_ns=%" PRIu64, ns);
    if (freq) {
      uint64_t cycles = (uint64_t)((__uint128_t)ns * freq / 1000000000);
      fprintf(out, " clock_hz=%" PRIu64 " wall_cycles=%" PRIu64, freq, cycles);
    } else fputs(" clock_hz=NA wall_cycles=NA", out);
  }
  if (cost != UINT64_MAX && ticks > cost) fprintf(out, " block_cycles=%" PRIu64, ticks - cost);
  if (stage) fprintf(out, " stage=%s event=%s errno=%d", stage, event, error);
  if (exited) fprintf(out, " exit=%d signal=%d", exited, sig);
  if (!stage && !exited) {
    fprintf(out, " enabled_ns=%" PRIu64 " running_ns=%" PRIu64, counts.enabled, counts.running);
    for (int i = 0; i < N; i++) fprintf(out, " %s=%" PRIu64, names[i], counts.item[i].value);
  }
  fputc('\n', out);
  if (fclose(out)) return 1;
  ssize_t n;
  do { n = write(STDERR_FILENO, line, size); } while (n < 0 && errno == EINTR);
  free(line);
  return n < 0 || (size_t)n != size || stage || exited;
}
