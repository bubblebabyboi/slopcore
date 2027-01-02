// Host-side test of slop_host without an FPGA (#75).
//
//   test_slop_host BUILD/slop_host_mock
//
// BUILD/slop_host_mock is slop_host.c built against the SDK/CL mock
// (slop_host_mock.c; `make -C fpga/host test` builds and runs both). Runs
// the F2 Linux flow of the 100 MHz Debian trial (--linux --fw --image
// --dtb --load 0xC80000000=disk --save ... --console --on-reboot exit) on
// a fresh "AFI" (DDR4 not scrubbed yet, so slop_host scrubs before the
// loads) with:
//   1. relative paths from the image directory (trial run 1) -> the images
//      reach SoC memory, the guest's disk write comes back with --save
//   2. relative paths, the saved disk reloaded, DDR4 already scrubbed
//      (trial run 2) -> the guest finds its stamp
//   3. ../ paths from a subdirectory, a 62.5 MHz DTB at higher clocks
//      -> timebase-frequency rewritten to the exact core clock. Fixed
//      MMCM profiles do not accept a recipe change.
//   4. absolute paths from another directory (the trial's workaround)
//   5. relative paths from the wrong directory -- what the trial driver
//      did after sourcing aws-fpga's sdk_setup.sh from outside the
//      aws-fpga checkout, which left its shell in that checkout -> exit 3
//      before the FPGA is touched, the error names the directory
//   6. a --save into a missing directory -> exit 3 before the FPGA
//   7. SIGINT, SIGTERM, SIGHUP or a closed pipe during the run, also when
//      started in the background with SIGINT ignored -> result line, SoC
//      held in reset (or left in drop mode with --keep-running), no --save
//   8. a second slop_host on the same slot -> exit 3 before the FPGA
//   9. --l2 (#160), the write-back takes longer than 100,000 reads of STATUS
//      -> --save waits for it and has the guest's stamp
//  10. the write-back never ends -> exit 1, the old disk file is not touched
//  11. --l2 on an AFI without the cache -> exit 3, the SoC does not run
//  12. --save with --keep-running -> exit 3 before the FPGA is touched
//  13. Ctrl-] with --save -> the SoC is held first, then saved
//  14. a memory error during the run -> exit 1; the old disk file is not
//      touched, a file that does not exist yet gets what is in memory
//  15. the FPGA no longer answers, every register reads as all ones -> exit 3,
//      the old disk file is not touched
//  16. a DTB with vectors on an AFI without the vector unit -> exit 3, the SoC
//      does not run; on an AFI with it, or too old to tell -> Linux boots;
//      --info says which it is
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <ftw.h>
#include <inttypes.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define DISK_PA 0xC80000000ull
#define DTB_PA 0x83000000ull
#define STAMP_OFF 0x1000u
#define DISK "slop-debian-13-riscv64.ext4"
#ifdef __linux__
enum { LINUX = true };  // the real mmap build
#else
enum { LINUX = false };  // SV_TEST
#endif

struct data { uint8_t *p; size_t n; };

static const char *bin;                             // slop_host_mock
static char *top, *dir, *sub, *awsfpga;             // test, image, sub and aws-fpga directory
static char *stamp;
static const char *input = "/dev/null";              // stdin of slop_host
static pid_t running[2];                            // started and not reaped yet

// ---- small helpers -------------------------------------------------------
static void die(const char *what) {
  fprintf(stderr, "test_slop_host: %s: %s\n", what, strerror(errno));
  for (int k = 0; k < 2; k++)
    if (running[k]) kill(running[k], SIGKILL);
  exit(2);
}

static double now_s(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static char *vstr(const char *f, va_list ap) {
  char *s;
  if (vasprintf(&s, f, ap) < 0) die("vasprintf");
  return s;
}
static char *str(const char *f, ...) {
  va_list ap;
  va_start(ap, f);
  char *s = vstr(f, ap);
  va_end(ap);
  return s;
}

static bool exists(const char *path) { return access(path, F_OK) == 0; }

static void write_file(const char *path, struct data d) {
  FILE *f = fopen(path, "wb");
  if (!f || fwrite(d.p, 1, d.n, f) != d.n || fclose(f) != 0) die(path);
}
// The whole file and a 0 byte after it; empty if there is no file.
static struct data read_file(const char *path) {
  struct data d = {NULL, 0};
  struct stat st;
  FILE *f = fopen(path, "rb");
  if (f && fstat(fileno(f), &st) == 0) d.n = (size_t)st.st_size;
  if (!(d.p = calloc(1, d.n + 1))) die("calloc");
  if (f && fread(d.p, 1, d.n, f) != d.n) die(path);
  if (f) fclose(f);
  return d;
}
static bool same(struct data a, struct data b) { return a.n == b.n && !memcmp(a.p, b.p, a.n); }

static bool has(const char *text, const char *f, ...) {
  va_list ap;
  va_start(ap, f);
  char *what = vstr(f, ap);
  va_end(ap);
  const bool found = strstr(text, what);
  free(what);
  return found;
}
// Lines of text that begin with what.
static int count_lines(const char *text, const char *what) {
  int n = 0;
  for (const char *l = text; l && *l; l = strchr(l, '\n'), l += l != NULL) n += !strncmp(l, what, strlen(what));
  return n;
}
// The last n lines of text.
static const char *last_lines(const char *text, int n) {
  const char *p = text + strlen(text);
  if (p > text) p--;  // the newline that ends the last line
  while (p > text && (p[-1] != '\n' || --n > 0)) p--;
  return p;
}

// ---- results -------------------------------------------------------------
static const char *test_case;
static int n_checks, n_bad, case_bad;
static char *failed[256];

static void begin(const char *name) {
  test_case = name;
  case_bad = 0;
  puts(name);
}
static void check(bool ok, const char *f, ...) {
  va_list ap;
  va_start(ap, f);
  char *what = vstr(f, ap);
  va_end(ap);
  printf("  %s %s\n", ok ? "ok  " : "FAIL", what);
  fflush(stdout);
  n_checks++;
  if (ok) return;
  case_bad++;
  if (n_bad < 256) failed[n_bad++] = str("%s: %s", test_case, what);
}

// ---- running slop_host ---------------------------------------------------
struct args { char *v[40]; int n; };  // command line or environment, ends with NULL
static void add(struct args *a, const char *f, ...) {
  va_list ap;
  va_start(ap, f);
  if (a->n == 39) die("too many arguments");
  a->v[a->n++] = vstr(f, ap);
  va_end(ap);
}

struct text { char *p; size_t n; int fd; };  // what came through a pipe; fd -1: closed
struct run {
  pid_t pid;
  struct text out, err;
  char *log, *ev;  // MOCK_LOG and what is in it at the end
  int rc;          // exit status, or minus the signal that ended it
  double t0, s;
};

static void pipe_to(int fds[2]) {
  if (pipe(fds) != 0) die("pipe");
  fcntl(fds[0], F_SETFD, FD_CLOEXEC);
}

// Starts slop_host with the arguments a in directory cwd; env is added to
// the environment and the signal ignored (if not 0) is ignored.
static struct run start(const char *name, const char *cwd, struct args a, struct args env, int ignored) {
  struct run r = {.log = str("%s/mock-%s.log", top, name), .t0 = now_s()};
  int out[2], err[2];
  pipe_to(out);
  pipe_to(err);
  add(&env, "MOCK_LOG=%s", r.log);
  add(&env, "SLOP_LOCK_DIR=%s", top);
  fflush(stdout);
  if ((r.pid = fork()) < 0) die("fork");
  if (r.pid == 0) {
    signal(SIGPIPE, SIG_DFL);
    setrlimit(RLIMIT_CORE, &(struct rlimit){1, 1});  // no dump of the mock's 80 GB (0 still pipes it to a program)
    if (ignored) signal(ignored, SIG_IGN);
    unsetenv("MOCK_CLK_KHZ");  // use the mock's 100 MHz default unless this case overrides it
    for (int k = 0; k < env.n; k++) putenv(env.v[k]);
    const int null = open(input, O_RDONLY);
    if (null < 0 || dup2(null, 0) < 0 || dup2(out[1], 1) < 0 || dup2(err[1], 2) < 0 || chdir(cwd) != 0) _exit(98);
    close(null);
    close(out[1]);
    close(err[1]);
    execv(bin, a.v);
    _exit(99);
  }
  close(out[1]);
  close(err[1]);
  r.out = (struct text){calloc(1, 1), 0, out[0]};
  r.err = (struct text){calloc(1, 1), 0, err[0]};
  running[running[0] != 0] = r.pid;
  return r;
}

static void take(struct text *t) {
  char buf[4096];
  const ssize_t n = read(t->fd, buf, sizeof buf);
  if (n <= 0) {
    close(t->fd);
    t->fd = -1;
    return;
  }
  if (!(t->p = realloc(t->p, t->n + (size_t)n + 1))) die("realloc");
  for (ssize_t k = 0; k < n; k++) t->p[t->n++] = buf[k] ? buf[k] : '?';
  t->p[t->n] = 0;
}
// Reads until both pipes are closed, or with line until a whole line is in
// out. False if that takes longer than timeout seconds.
static bool read_pipes(struct run *r, double timeout, bool line) {
  const double end = now_s() + timeout;
  while ((r->out.fd >= 0 || r->err.fd >= 0) && !(line && strchr(r->out.p, '\n'))) {
    struct pollfd p[2] = {{r->out.fd, POLLIN, 0}, {r->err.fd, POLLIN, 0}};
    const double left = end - now_s();
    if (left <= 0) return false;
    if (poll(p, 2, (int)(left * 1000) + 1) < 0) die("poll");
    if (p[0].revents) take(&r->out);
    if (p[1].revents) take(&r->err);
  }
  return true;
}
// Waits for the end of the run, which is killed after timeout seconds.
static void finish(struct run *r, double timeout) {
  const double end = now_s() + timeout;
  bool in_time = read_pipes(r, timeout, false);
  int st;
  pid_t got;
  while ((got = waitpid(r->pid, &st, WNOHANG)) == 0) {
    if (now_s() >= end) in_time = false;
    if (!in_time) kill(r->pid, SIGKILL);
    usleep(5000);
  }
  if (got < 0) die("waitpid");
  if (!in_time) printf("       slop_host killed after %g s\n", timeout);
  running[running[0] != r->pid] = 0;
  read_pipes(r, 1, false);
  r->rc = WIFEXITED(st) ? WEXITSTATUS(st) : -WTERMSIG(st);
  r->s = now_s() - r->t0;
  r->ev = (char *)read_file(r->log).p;
}
static struct run run(const char *name, const char *cwd, struct args a, struct args env) {
  struct run r = start(name, cwd, a, env, 0);
  finish(&r, 120);
  return r;
}

// Ends a test case: shows the output of the run if a check failed.
static void end(const struct run *r) {
  if (!case_bad) return;
  printf("    --- slop_host stderr ---\n%s\n    --- UART ---\n%s\n    --- mock events ---\n%s\n",
         last_lines(r->err.p, 25), last_lines(r->out.p, 10), last_lines(r->ev, 5));
}

// ---- input files ---------------------------------------------------------
// Deterministic pseudo-random bytes.
static struct data pattern(size_t n, uint32_t x) {
  struct data d = {malloc(n), n};
  if (!d.p) die("malloc");
  for (size_t i = 0; i < n; i++) {
    if (i % 4 == 0) {
      x ^= x << 13;
      x ^= x >> 17;
      x ^= x << 5;
    }
    d.p[i] = (uint8_t)(x >> (8 * (i % 4)));
  }
  return d;
}

// Minimal flattened device tree: /cpus/timebase-frequency,
// /cpus/cpu@0/timebase-frequency, /chosen/rng-seed, with the offsets of
// the two timebase values and of the seed.
struct fdt { uint8_t p[512]; size_t n, tb_cpus, tb_cpu0, seed; };

static void put32(struct fdt *f, uint32_t v) {
  for (int b = 24; b >= 0; b -= 8) f->p[f->n++] = (uint8_t)(v >> b);
}
static uint32_t get32(const uint8_t *p) {
  return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static void put_node(struct fdt *f, const char *name) {
  put32(f, 1);
  strcpy((char *)f->p + f->n, name);
  f->n = (f->n + strlen(name) + 4) & ~(size_t)3;
}
// A property without its value: returns where that goes.
static size_t put_prop(struct fdt *f, uint32_t name, uint32_t len) {
  put32(f, 3);
  put32(f, len);
  put32(f, name);
  return f->n;
}
static void put_value(struct fdt *f, uint32_t name, const char *value, uint32_t len) {
  const size_t at = put_prop(f, name, len);
  memcpy(f->p + at, value, len);
  f->n = (at + len + 3) & ~(size_t)3;
}
static struct fdt make_fdt(uint32_t timebase, const char *isa, const char *last_extension) {
  static const char strings[] = "timebase-frequency\0rng-seed\0riscv,isa\0riscv,isa-extensions";
  struct fdt f = {.n = 40 + 16};  // header, empty reservation map
  put_node(&f, "");
  put_node(&f, "cpus");
  f.tb_cpus = put_prop(&f, 0, 4);
  put32(&f, timebase);
  put_node(&f, "cpu@0");
  f.tb_cpu0 = put_prop(&f, 0, 4);
  put32(&f, timebase);
  char list[64];
  put_value(&f, 28, isa, (uint32_t)strlen(isa) + 1);
  put_value(&f, 38, list, (uint32_t)snprintf(list, sizeof list, "i%cm%czicsr%c%s", 0, 0, 0, last_extension) + 1);
  put32(&f, 2);
  put32(&f, 2);
  put_node(&f, "chosen");
  f.seed = put_prop(&f, 19, 32);
  f.n += 32;
  put32(&f, 2);
  put32(&f, 2);
  put32(&f, 9);
  const uint32_t end = (uint32_t)f.n, size = end + sizeof strings;
  memcpy(f.p + end, strings, sizeof strings);
  f.n = 0;
  const uint32_t header[] = {0xD00DFEED, size, 56, end, 40, 17, 16, 0, sizeof strings, end - 56};
  for (size_t k = 0; k < 10; k++) put32(&f, header[k]);
  f.n = size;
  return f;
}

static struct fdt dtb100, dtb62;

// The device tree as slop_host put it into SoC memory (zeros if it was
// not saved).
static struct fdt saved_dtb(const char *name) {
  struct fdt f = dtb100;
  struct data d = read_file(str("%s/%s", dir, name));
  memset(f.p, 0, sizeof f.p);
  memcpy(f.p, d.p, d.n < f.n ? d.n : f.n);
  free(d.p);
  return f;
}

// ---- the Linux flow (cases 1 to 6) ---------------------------------------
static void linux_args(struct args *a, const char *prefix, const char *dtb, const char *disk_in,
                       const char *disk_out, const char *dtb_out) {
  add(a, "--linux");
  add(a, "--fw");
  add(a, "%sfw_jump.bin", prefix);
  add(a, "--image");
  add(a, "%sImage", prefix);
  add(a, "--dtb");
  add(a, "%s%s", prefix, dtb);
  add(a, "--console");
  add(a, "--on-reboot");
  add(a, "exit");
  add(a, "--load");
  add(a, "0x%llX=%s%s", DISK_PA, prefix, disk_in);
  add(a, "--save");
  add(a, "0x%llX=%s%s:17M", DISK_PA, prefix, disk_out);
  add(a, "--save");
  add(a, "0x%llX=%s%s:%zu", DTB_PA, prefix, dtb_out, dtb100.n);
}
static struct args expect(const char *disk_in, const char *host_flags) {
  struct args env = {0};
  add(&env, "MOCK_EXPECT=0x80000000=%s/fw_jump.bin;0x80200000=%s/Image;0x%llX=%s/%s", dir, dir, DISK_PA, dir,
      disk_in);
  add(&env, "MOCK_HOST_FLAGS=%s", host_flags);
  return env;
}

static void fresh_afi(struct data disk) {
  begin("1 relative paths, fresh AFI (trial run 1)");
  struct args a = {{"slop_host"}, 1}, env = expect(DISK, "0");
  linux_args(&a, "", "slop-f2-100.dtb", DISK, "slop-disk-saved.ext4", "dtb-in-memory.bin");
  add(&env, "MOCK_STAMP=0x%llX=%s", DISK_PA + STAMP_OFF, stamp);
  const struct run r = run("1", dir, a, env);
  check(r.rc == 0, "exit 0 (got %d, %.1f s)", r.rc, r.s);
  const char *scrub = strstr(r.err.p, "scrubbed DDR4 (64 GiB)"), *load = strstr(r.err.p, "loaded " DISK ":");
  check(scrub && load && scrub < load, "DDR4 scrubbed, then the relative --load loaded");
  check(has(r.err.p, "relative paths resolve against %s", dir), "working directory reported");
  check(count_lines(r.ev, "engine fill-zero") == 16, "scrub = 16 x 4 GiB engine fills");
  check(has(r.out.p, "MOCK SOC: images ok"), "fw, Image and disk intact in SoC memory at release");
  struct data want = {malloc(disk.n), disk.n}, saved = read_file(str("%s/slop-disk-saved.ext4", dir));
  memcpy(want.p, disk.p, disk.n);
  memcpy(want.p + STAMP_OFF, stamp, strlen(stamp));
  check(same(saved, want), "relative --save wrote the disk with the guest's stamp");
  free(want.p);
  free(saved.p);
  const struct fdt t = saved_dtb("dtb-in-memory.bin");
  check(get32(t.p + t.tb_cpus) == 100000000 && get32(t.p + t.tb_cpu0) == 100000000 &&
            has(r.err.p, "= the core clock"), "DTB timebase 100 MHz kept");
  static const uint8_t zeros[32];
  if (LINUX) check(memcmp(t.p + t.seed, zeros, 32) != 0, "/chosen/rng-seed filled");
  end(&r);
}

static void saved_disk(void) {
  begin("2 relative paths, saved disk, DDR4 already scrubbed (trial run 2)");
  struct args a = {{"slop_host"}, 1}, env = expect("slop-disk-saved.ext4", "1");
  linux_args(&a, "", "slop-f2-100.dtb", "slop-disk-saved.ext4", "slop-disk-saved2.ext4", "dtb-in-memory2.bin");
  add(&env, "MOCK_STAMP=0x%llX=%s-2", DISK_PA + STAMP_OFF, stamp);
  const struct run r = run("2", dir, a, env);
  check(r.rc == 0, "exit 0 (got %d, %.1f s)", r.rc, r.s);
  check(!has(r.err.p, "scrubbed") && !count_lines(r.ev, "engine"), "no second scrub");
  check(has(r.out.p, "MOCK SOC: stamp was '%s", stamp), "guest finds the stamp of run 1");
  struct data saved = read_file(str("%s/slop-disk-saved2.ext4", dir));
  const char *want = str("%s-2", stamp);
  check(saved.n >= STAMP_OFF + strlen(want) && !memcmp(saved.p + STAMP_OFF, want, strlen(want)),
        "second save has the new stamp");
  free(saved.p);
  end(&r);
}

static void other_clock(unsigned khz, unsigned hz, const char *dtb) {
  begin(str("3 ../ paths from a subdirectory, 62.5 MHz DTB on the %u Hz AFI", hz));
  struct args a = {{"slop_host"}, 1}, env = expect(DISK, "0");
  add(&env, "MOCK_CLK_KHZ=%u", khz);
  const char *saved = str("dtb-in-memory3-%u.bin", khz);
  linux_args(&a, "../", "slop-f2.dtb", DISK, "slop-disk-saved3.ext4", saved);
  const struct run r = run(str("3-%u", khz), sub, a, env);
  check(r.rc == 0, "exit 0 (got %d, %.1f s)", r.rc, r.s);
  check(has(r.out.p, "MOCK SOC: images ok"), "images intact");
  const struct fdt t = saved_dtb(saved);
  const uint32_t cpus = get32(t.p + t.tb_cpus), cpu0 = get32(t.p + t.tb_cpu0);
  check(cpus == hz && cpu0 == hz,
        "timebase-frequency rewritten to %u Hz in memory (got [%" PRIu32 ", %" PRIu32 "])", hz, cpus, cpu0);
  check(has(r.err.p, "the DTB for this clock is %s", dtb), "warning names the correct DTB");
  if (khz == 250000 || khz == 254605 || khz == 266667 || khz == 300000 || khz == 322266)
    check(has(r.err.p, "expected %.6f MHz", hz / 1e6), "the clock report gives the exact nominal frequency");
  check(same(read_file(str("%s/slop-f2.dtb", dir)), (struct data){dtb62.p, dtb62.n}), "the DTB file is unchanged");
  end(&r);
}

static void calibrate(unsigned khz, unsigned hz) {
  begin(str("3b --calibrate on a %u Hz clock that runs 50 ppm slow", hz));
  struct args a = {{"slop_host", "--calibrate", "2"}, 3}, env = expect(DISK, "1");
  const char *saved = str("dtb-in-memory3b-%u.bin", khz);
  linux_args(&a, "", "slop-f2-100.dtb", DISK, "slop-disk-saved3b.ext4", saved);
  add(&env, "MOCK_CLK_KHZ=%u", khz);
  add(&env, "MOCK_PPM=-50");
  const struct run r = run(str("3b-%u", khz), dir, a, env);
  check(r.rc == 0, "exit 0 (got %d, %.1f s)", r.rc, r.s);
  const struct fdt t = saved_dtb(saved);
  const int64_t cpus = get32(t.p + t.tb_cpus), cpu0 = get32(t.p + t.tb_cpu0);
  check(cpus == cpu0 && llabs((cpus - hz) * 1000000 + 50ll * hz) < 10ll * hz,
        "Linux gets the measured clock, 50 +- 10 ppm slow (got [%" PRId64 ", %" PRId64 "])", cpus, cpu0);
  const char *line = strstr(r.err.p, "calibrated core clock:");
  double measured, ppm;
  const bool reported = line && sscanf(line, "calibrated core clock: %lf Hz over %*f s (%lf ppm", &measured, &ppm) == 2;
  check(reported && has(r.err.p, "core clock during the run"), "both measurements printed");
  if (reported) {
    // Use the observed rate to check the reference, independent of host scheduling.
    const double error = ppm - (measured / hz - 1.0) * 1e6;
    check(error > -0.002 && error < 0.002, "ppm uses the exact nominal rate");
  }
  end(&r);
}

static void calibrated_info(void) {
  begin("3d --info --calibrate returns the interval, its rounded rate and uncertainty");
  struct args a = {{"slop_host", "--info", "--calibrate", "1"}, 4};
  struct args env = {{"MOCK_CLK_KHZ=250000", "MOCK_PPM=-50", "MOCK_VLENB=0"}, 3};
  const struct run r = run("3d", dir, a, env);
  check(r.rc == 0 && has(r.out.p, "\ndtb=slop-f2-250.dtb\n") &&
        !count_lines(r.ev, "release boot_pc") && !count_lines(r.ev, "hold"),
        "exit 0 with the nominal DTB and no guest restart");
  const char *line = strstr(r.out.p, "\ncore_clk_hz=");
  uint64_t cycles, ns;
  unsigned hz;
  char bound[32];
  const bool parsed = line && sscanf(line, "\ncore_clk_hz=%u\ncore_clk_cycles=%" SCNu64
    "\ncore_clk_interval_ns=%" SCNu64 "\ncore_clk_error_ppb=%31[^\n]", &hz, &cycles, &ns, bound) == 4;
  check(parsed && ns > 0 && cycles > 0 &&
        hz == ((unsigned __int128)cycles * 1000000000 + ns / 2) / ns,
        "whole-Hz rate agrees with both interval fields");
  if (parsed) {
    char *endptr;
    const uint64_t ppb = strtoull(bound, &endptr, 10);
    check(!strcmp(bound, "unknown") ? has(r.err.p, "error unknown") :
          LINUX && ppb && !*endptr &&
          has(r.err.p, "error below %" PRIu64 ".%03" PRIu64 " ppm", ppb / 1000, ppb % 1000),
          "machine and human clock bounds agree");
  }
  end(&r);
}

static void recipe_b(void) {
  begin("3c --recipe-b respects the AFI's clock source");
  struct args a = {{"slop_host", "--info", "--recipe-b", "5"}, 4};
  static const unsigned fixed_hz[] = {250000000, 254605263, 266666667, 300000000, 322265625};
  for (size_t k = 0; k < sizeof fixed_hz / sizeof *fixed_hz; k++) {
    struct args env = {0};
    add(&env, "MOCK_CLK_KHZ=%u", (fixed_hz[k] + 500) / 1000);
    const struct run fixed = run(str("3c-fixed-%zu", k), dir, a, env);
    check(fixed.rc == 3 && has(fixed.err.p, "--recipe-b") && has(fixed.err.p, "%.6f MHz", fixed_hz[k] / 1e6) &&
              !count_lines(fixed.ev, "clkgen recipe") && !count_lines(fixed.ev, "release"),
          "fixed %u Hz clock rejects the override before programming", fixed_hz[k]);
    end(&fixed);
  }
  const struct run old = run("3c-b1", dir, a, (struct args){{"MOCK_CLK_KHZ=62500"}, 1});
  check(old.rc == 0 && count_lines(old.ev, "clkgen recipe A1 B5 C0 H0") == 1 &&
            has(old.out.p, "\nbuild_clk_khz=62500\n") && has(old.out.p, "\ncore_clk_hz=100000000\n") &&
            has(old.out.p, "\ndtb=slop-f2-100.dtb\n"), "B1 accepts B5 and keeps its HBM clock");
  end(&old);
  const struct args legacy = {{"MOCK_VERSION=0x00030000", "MOCK_CLK_KHZ=0"}, 2};
  const struct run v3 = run("3c-v3", dir, a, legacy);
  check(v3.rc == 0 && count_lines(v3.ev, "clkgen recipe A1 B5 C0 H2") == 1 &&
            has(v3.out.p, "\ncore_clk_hz=100000000\n"), "v3 accepts B5 and uses the legacy H2 fallback");
  end(&v3);
}

static void absolute_paths(void) {
  begin("4 absolute paths from another directory (the trial's workaround)");
  struct args a = {{"slop_host"}, 1};
  linux_args(&a, str("%s/", dir), "slop-f2-100.dtb", DISK, "slop-disk-saved4.ext4", "dtb-in-memory4.bin");
  const struct run r = run("4", awsfpga, a, expect(DISK, "0"));
  check(r.rc == 0, "exit 0 (got %d, %.1f s)", r.rc, r.s);
  check(has(r.out.p, "MOCK SOC: images ok") && !has(r.err.p, "relative paths"), "images intact, no relative paths");
  end(&r);
}

static void wrong_directory(void) {
  begin("5 relative paths from the wrong directory (trial attempt 0)");
  struct args a = {{"slop_host"}, 1}, env = {{"MOCK_HOST_FLAGS=0"}, 1};
  linux_args(&a, "", "slop-f2-100.dtb", DISK, "slop-disk-saved5.ext4", "dtb-in-memory5.bin");
  const struct run r = run("5", awsfpga, a, env);
  check(r.rc == 3, "exit 3 (got %d)", r.rc);
  check(has(r.err.p, "cannot open " DISK ": No such file or directory "
                     "(relative to the working directory %s)", awsfpga),
        "error names the file and the working directory");
  check(!*r.ev, "nothing touched: no SDK call, no scrub");
  end(&r);
}

static void missing_save_directory(void) {
  begin("6 --save into a missing directory");
  struct args a = {{"slop_host"}, 1}, env = {{"MOCK_HOST_FLAGS=0"}, 1};
  linux_args(&a, "", "slop-f2-100.dtb", DISK, "nodir/saved.ext4", "dtb6.bin");
  const struct run r = run("6", dir, a, env);
  check(r.rc == 3 && has(r.err.p, "cannot create nodir/saved.ext4: No such file or directory "
                                  "(relative to the working directory %s)", dir),
        "exit 3 naming the path (got %d)", r.rc);
  check(!*r.ev, "nothing touched");
  end(&r);
}

// ---- a program that never ends (cases 7 and 8) ---------------------------
// Returns when the program is running, or after 20 s.
static struct run start_endless(const char *name, struct args more, int ignored) {
  struct args a = {{"slop_host", "--no-markers", "--timeout", "0", "--bin"}, 5};
  struct args env = {{"MOCK_HOST_FLAGS=1", "MOCK_RUN_ON=1"}, 2};
  add(&a, "%s/fw_jump.bin", dir);
  for (int k = 0; k < more.n; k++) add(&a, "%s", more.v[k]);
  struct run r = start(name, dir, a, env, ignored);
  read_pipes(&r, 20, true);
  return r;
}

static void ended_by(const char *name, int sig, bool keep_running, int ignored) {
  begin(str("7 %s during the run", name));
  const char *save = str("%s/%s.save", dir, name);
  struct args more = {0};
  if (keep_running) {
    add(&more, "--keep-running");
  } else {
    add(&more, "--save");
    add(&more, "0x80000000=%s:4096", save);
  }
  struct run r = start_endless(name, more, ignored);
  const char *eol = strchr(r.out.p, '\n'), *line = strstr(r.out.p, "running");
  const bool started = eol && line && line < eol;
  kill(r.pid, sig);
  finish(&r, 20);
  check(started && r.rc == 128 + sig, "exit %d (got %d)", 128 + sig, r.rc);
  check(has(r.err.p, "result: INTERRUPTED"), "result line printed");
  const char *want = keep_running ? "drop mode" : "hold";
  check(!strcmp(last_lines(r.ev, 1), str("%s\n", want)), "last action: %s", want);
  check(!exists(save), "nothing saved");
  end(&r);
}

static void second_slop_host(void) {
  begin("8 a second slop_host on the same slot");
  struct run first = start_endless("first", (struct args){0}, 0);
  struct args a = {{"slop_host", "--bin"}, 2};
  add(&a, "%s/fw_jump.bin", dir);
  struct run second = start("second", dir, a, (struct args){0}, 0);
  finish(&second, 60);
  check(second.rc == 3 && has(second.err.p, "another slop_host is using FPGA slot 0"),
        "exit 3 with the reason (got %d)", second.rc);
  check(!exists(second.log), "FPGA not touched");
  end(&second);
  kill(first.pid, SIGINT);
  finish(&first, 20);
  check(first.rc == 130, "the first one still ends normally");
  end(&first);
}

// ---- saving, with and without a second-level cache (cases 9 to 15) -------
static struct args save_args(const char *path) {
  struct args a = {{"slop_host", "--no-markers", "--bin"}, 3};
  add(&a, "%s/fw_jump.bin", dir);
  add(&a, "--save");
  add(&a, "0x%llX=%s:4096", DISK_PA, path);
  return a;
}
static struct args save_env(void) {
  struct args env = {{"MOCK_HOST_FLAGS=1"}, 1};
  add(&env, "MOCK_STAMP=0x%llX=%s", DISK_PA, stamp);
  return env;
}
static bool has_text(const char *path, const char *text) {
  struct data d = read_file(path);
  const bool ok = d.n == 4096 && !strcmp((char *)d.p, text);
  free(d.p);
  return ok;
}

static void slow_write_back(const char *disk) {
  begin("9 --l2, a write-back of 150,000 reads of STATUS");
  struct args a = save_args(disk), env = save_env();
  add(&a, "--l2");
  add(&env, "MOCK_L2_KIB=1024");
  add(&env, "MOCK_WRITE_BACK=150000");
  const struct run r = run("9", dir, a, env);
  check(r.rc == 0, "exit 0 (got %d, %.1f s)", r.rc, r.s);
  check(has(r.err.p, "second-level cache: 1024 KiB, on") && has(r.ev, "l2 on"), "the cache is switched on");
  check(!has(r.ev, "prefetch register read") && !has(r.err.p, "prefetches"), "old AFI skips prefetch counters");
  check(has_text(disk, stamp), "--save has what was still in the cache");
  end(&r);
}

static void prefetch_counters(const char *disk) {
  begin("9b --l2, prefetch counters");
  struct args a = save_args(disk), env = save_env();
  add(&a, "--l2");
  add(&env, "MOCK_L2_KIB=1024");
  add(&env, "MOCK_L2_PREFETCH=1");
  const struct run r = run("9b", dir, a, env);
  check(r.rc == 0 && has(r.err.p, "4294967303 prefetches, 73 used, 11 of them late"), "64-bit run deltas");
  end(&r);
}

static void endless_write_back(const char *disk) {
  begin("10 the write-back never ends");
  struct args a = save_args(disk), env = save_env();
  add(&a, "--l2");
  add(&env, "MOCK_L2_KIB=1024");
  add(&env, "MOCK_WRITE_BACK=-1");
  struct data before = read_file(disk);
  const struct run r = run("10", dir, a, env);
  check(r.rc == 1 && has(r.err.p, "nothing saved"), "exit 1 with the reason (got %d, %.1f s)", r.rc, r.s);
  struct data after = read_file(disk);
  check(before.n == 4096 && same(before, after), "the disk file is as it was");
  free(before.p);
  free(after.p);
  end(&r);
}

static void no_l2(const char *disk) {
  begin("11 --l2 on an AFI without the cache");
  struct args a = save_args(disk);
  add(&a, "--l2");
  const struct run r = run("11", dir, a, save_env());
  check(r.rc == 3 && has(r.err.p, "this AFI has no second-level cache"), "exit 3 with the reason (got %d)", r.rc);
  check(!has(r.ev, "release") && !has(r.ev, "hold"), "the SoC is not touched");
  end(&r);
}

static void save_keep_running(const char *disk) {
  begin("12 --save with --keep-running");
  struct args a = save_args(disk);
  add(&a, "--keep-running");
  const struct run r = run("12", dir, a, save_env());
  check(r.rc == 3 && has(r.err.p, "--save needs the SoC held in reset"), "exit 3 with the reason (got %d)", r.rc);
  check(!*r.ev, "FPGA not touched");
  end(&r);
}

static void detach_and_save(void) {
  begin("13 Ctrl-] with --save");
  const char *disk = str("%s/detached.save", dir);
  struct args a = save_args(disk), env = save_env();
  add(&a, "--console");
  add(&env, "MOCK_RUN_ON=1");
  add(&env, "MOCK_WRITE_BACK=1000");
  input = str("%s/ctrl-bracket", dir);
  write_file(input, (struct data){(uint8_t *)"\x1d", 1});
  const struct run r = run("13", dir, a, env);
  input = "/dev/null";
  check(r.rc == 4, "exit 4 (got %d)", r.rc);
  check(!strcmp(last_lines(r.ev, 1), "hold\n"), "the SoC is held");
  check(has_text(disk, stamp), "then its memory is saved");
  end(&r);
}

static void damaged_memory(const char *disk) {
  begin("14 a memory error during the run");
  const char *fresh = str("%s/damaged.save", dir);
  struct args a = save_args(disk), env = {{"MOCK_HOST_FLAGS=1", "MOCK_MEM_ERR=1"}, 2};
  add(&a, "--save");
  add(&a, "0x%llX=%s:4096", DISK_PA, fresh);
  add(&env, "MOCK_STAMP=0x%llX=damaged", DISK_PA);
  const struct run r = run("14", dir, a, env);
  check(r.rc == 1 && has(r.err.p, "memory error"), "exit 1 with the reason (got %d)", r.rc);
  check(has_text(disk, stamp), "the disk file is as it was");
  check(has_text(fresh, "damaged"), "a new file has what is in memory");
  end(&r);
}

static void lost_fpga(const char *disk) {
  begin("15 the FPGA no longer answers");
  struct args a = save_args(disk), env = {{"MOCK_HOST_FLAGS=1", "MOCK_GONE=1"}, 2};
  const struct run r = run("15", dir, a, env);
  check(r.rc == 3 && has(r.err.p, "the FPGA does not answer"), "exit 3 with the reason (got %d)", r.rc);
  check(has_text(disk, stamp), "the disk file is as it was");
  end(&r);
}

// An AFI without the vector unit, one with it and one too old to tell.
static void vectors(const char *what, struct fdt dtb) {
  begin(str("16 a DTB with vectors, %s", what));
  write_file(str("%s/vector.dtb", dir), (struct data){dtb.p, dtb.n});
  static const char *const afi[] = {"MOCK_VLENB=0", "MOCK_VLENB=64", "MOCK_VERSION=0x00040001"};
  for (int k = 0; k < 3; k++) {
    struct args a = {{"slop_host"}, 1}, env = expect(DISK, "1");
    linux_args(&a, "", "vector.dtb", DISK, "slop-disk-saved16.ext4", "dtb-in-memory16.bin");
    add(&env, "%s", afi[k]);
    const struct run r = run(str("16-%d", k), dir, a, env);
    if (k == 0)
      check(r.rc == 3 && !count_lines(r.ev, "release") &&
                has(r.err.p, "vector.dtb is for a core with vectors, but this AFI has no vector unit") &&
                has(r.err.p, "use the slop-f2-100.dtb that"),
            "%s: refused, the SoC does not run (got %d)", afi[k], r.rc);
    else
      check(r.rc == 0 && has(r.out.p, "MOCK SOC: images ok"), "%s: boots (got %d)", afi[k], r.rc);
    end(&r);
  }
}

static void vector_info(void) {
  begin("16 --info names the core clock, vector unit and DTB");
  static const struct {
    unsigned khz;
    const char *caps;
    unsigned bits;
    const char *dtb;
    bool legacy;
  } want[] = {
      {100000, "MOCK_VLENB=0", 0, "slop-f2-100.dtb", false},
      {100000, "MOCK_VLENB=16", 128, "slop-f2-100-v.dtb", false},
      {100000, "MOCK_VERSION=0x00040001", 512, "slop-f2-100-v.dtb", true},
      {250000, "MOCK_VLENB=0", 0, "slop-f2-250.dtb", false},
      {250000, "MOCK_VLENB=16", 128, "slop-f2-250-v.dtb", false},
      {254605, "MOCK_VLENB=0", 0, "slop-f2-254.dtb", false},
      {254605, "MOCK_VLENB=16", 128, "slop-f2-254-v.dtb", false},
      {266667, "MOCK_VLENB=0", 0, "slop-f2-266.dtb", false},
      {266667, "MOCK_VLENB=16", 128, "slop-f2-266-v.dtb", false},
      {300000, "MOCK_VLENB=0", 0, "slop-f2-300.dtb", false},
      {300000, "MOCK_VLENB=16", 128, "slop-f2-300-v.dtb", false},
      {322266, "MOCK_VLENB=0", 0, "slop-f2-322.dtb", false},
      {322266, "MOCK_VLENB=16", 128, "slop-f2-322-v.dtb", false}};
  for (size_t k = 0; k < sizeof want / sizeof *want; k++) {
    struct args a = {{"slop_host", "--info"}, 2}, env = {0};
    add(&env, "MOCK_CLK_KHZ=%u", want[k].khz);
    add(&env, "%s", want[k].caps);
    const struct run r = run(str("16-info-%zu", k), dir, a, env);
    const unsigned hz = want[k].khz == 254605 ? 254605263 :
                        want[k].khz == 266667 ? 266666667 :
                        want[k].khz == 322266 ? 322265625 : want[k].khz * 1000;
    check(r.rc == 0 && has(r.out.p, "\ncore_clk_khz=%u\n", want[k].khz) &&
              !has(r.out.p, "\ncore_clk_error_ppb=") &&
              has(r.out.p, "\ncore_clk_hz=%u\n", hz) && has(r.err.p, "timebase-frequency must be %u Hz", hz) &&
              has(r.out.p, "\nvector_bits=%u\n", want[k].bits) && has(r.out.p, "\ndtb=%s\n", want[k].dtb) &&
              has(r.err.p, "WARNING") == want[k].legacy && !count_lines(r.ev, "clkgen recipe"),
          "%u kHz, %s gives %s (got %d)", want[k].khz, want[k].caps, want[k].dtb, r.rc);
    end(&r);
  }
}

// ---- main ----------------------------------------------------------------
static int remove_one(const char *path, const struct stat *st, int type, struct FTW *ftw) {
  (void)st;
  (void)type;
  (void)ftw;
  return remove(path);
}
static char *make_dir(const char *parent, const char *name) {
  char *path = str("%s/%s", parent, name);
  if (mkdir(path, 0755) != 0) die(path);
  return path;
}

int main(int argc, char **argv) {
  if (argc != 2 || !(bin = realpath(argv[1], NULL))) {
    fprintf(stderr, "usage: %s BUILD/slop_host_mock\n", argv[0]);
    return 2;
  }
  const char *tmp = getenv("TMPDIR");
  if (!mkdtemp(top = str("%s/slop-host-test-XXXXXX", tmp ? tmp : "/tmp"))) die(top);
  top = realpath(top, NULL);
  dir = make_dir(top, "os73");          // the trial's image directory
  sub = make_dir(dir, "sub");
  awsfpga = make_dir(top, "aws-fpga");  // where sdk_setup.sh leaves the shell
  stamp = str("slop-persist-%lld", (long long)time(NULL));
  const struct data disk = pattern(17 << 20, 3);                          // >= 16 MiB: copy threads, mmap
  write_file(str("%s/fw_jump.bin", dir), pattern(277840, 1));             // not a multiple of 64
  write_file(str("%s/Image", dir), pattern(15470592 / 8 + 12, 2));        // 1.9 MB, padded
  write_file(str("%s/" DISK, dir), disk);
  dtb100 = make_fdt(100000000, "rv64imafdc_zicsr_zkne", "zcb");
  dtb62 = make_fdt(62500000, "rv64imafdc_zicsr_zkne", "zcb");
  write_file(str("%s/slop-f2-100.dtb", dir), (struct data){dtb100.p, dtb100.n});
  write_file(str("%s/slop-f2.dtb", dir), (struct data){dtb62.p, dtb62.n});

  printf("slop_host host test: %s (%s)\n", bin, LINUX ? "Linux host build" : "SV_TEST seam");
  fresh_afi(disk);
  saved_disk();
  other_clock(100000, 100000000, "slop-f2-100.dtb");
  other_clock(250000, 250000000, "slop-f2-250.dtb");
  other_clock(254605, 254605263, "slop-f2-254.dtb");
  other_clock(266667, 266666667, "slop-f2-266.dtb");
  other_clock(300000, 300000000, "slop-f2-300.dtb");
  other_clock(322266, 322265625, "slop-f2-322.dtb");
  calibrate(100000, 100000000);
  calibrate(250000, 250000000);
  calibrate(254605, 254605263);
  calibrate(266667, 266666667);
  calibrate(300000, 300000000);
  calibrate(322266, 322265625);
  recipe_b();
  calibrated_info();
  absolute_paths();
  wrong_directory();
  missing_save_directory();
  ended_by("SIGINT", SIGINT, false, 0);
  ended_by("SIGINT-background", SIGINT, false, SIGINT);
  ended_by("SIGTERM", SIGTERM, false, 0);
  ended_by("SIGHUP", SIGHUP, false, 0);
  ended_by("SIGPIPE", SIGPIPE, false, 0);
  ended_by("SIGINT-keep-running", SIGINT, true, 0);
  second_slop_host();
  const char *l2_disk = str("%s/l2-disk.save", dir);
  slow_write_back(l2_disk);
  prefetch_counters(l2_disk);
  endless_write_back(l2_disk);
  no_l2(l2_disk);
  save_keep_running(l2_disk);
  detach_and_save();
  damaged_memory(l2_disk);
  lost_fpga(l2_disk);
  vectors("in riscv,isa-extensions", make_fdt(100000000, "rv64imafdc_zicsr", "zve32x"));
  vectors("as zve64d in riscv,isa", make_fdt(100000000, "rv64imafdc_zicsr_zve64d", "zcb"));
  vectors("as v in riscv,isa", make_fdt(100000000, "rv64imafdcv_zicsr", "zcb"));
  vector_info();
  nftw(top, remove_one, 16, FTW_DEPTH | FTW_PHYS);

  printf("\n%d/%d checks passed\n", n_checks - n_bad, n_checks);
  if (n_bad) {
    puts("FAILED:");
    for (int k = 0; k < n_bad; k++) printf("  %s\n", failed[k]);
    return 1;
  }
  puts("SLOP HOST TESTS PASS");
  return 0;
}
