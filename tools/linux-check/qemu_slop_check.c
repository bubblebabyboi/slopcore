// Automated acceptance run for Slopcore Debian (issue #70), QEMU or F2.
//
// Boots scripts/qemu_slop_boot.sh (or any console command, e.g. slop_host
// on an F2 with --cmd) in a pseudo terminal, waits for SLOP_LINUX_BOOT_OK
// and the login prompt, logs in over the serial console and runs the
// checks from docs/LINUX.md: gcc hello, malloc, numactl --hardware (two
// nodes), --membind=1 placement in node 1, two vector programs (--vector),
// sudo, a file written to the pmem disk surviving a reboot, then poweroff.
// Writes the console transcript and a summary with timings.
//
//   make -C tools/linux-check                 # from the repository root
//   build/linux-check/qemu_slop_check [--log FILE] [--fresh] [--icount] [--vector]
//   build/linux-check/qemu_slop_check --cmd 'sudo slop_host ... --console'
//       --scale 40 --no-reboot --label F2     # F2: reboot reloads the disk
//   build/linux-check/qemu_slop_check --cmd '...' --persist-check STAMP
//
// QEMU timings are not FPGA timings. Every wait has a time limit (times
// --scale). Exit status: 0 all checks passed, 1 a check failed or the
// console did not get there, 2 wrong options, 128 + N ended by signal N.
// Nothing started here is left running.
#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <getopt.h>
#include <poll.h>
#include <regex.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <util.h>
#else
#include <pty.h>
#endif

#define PROMPT "SLOPPS> "
#define PASSWORD "slop"
#define SUDO_PASSWORD "\\[sudo\\] password for slop: "
#define ANY "(.|\n)*"  // also across lines
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))

// What the options say.
static const char *label = "QEMU", *release_pat, *persist_stamp;
static double scale;
static char *stamp;
static bool no_reboot;
static bool vector;                 // the core must have the vector unit; else it must not

static double start_s;
static FILE *log_file;
static pid_t child;                 // leads the process group of the console command
static int console = -1;            // our end of its terminal
static volatile sig_atomic_t stop_sig;

static char *buf;                   // console output not consumed yet, ends with 0
static size_t buf_len, buf_size;
static size_t scanned;              // start of the first line expect() has not searched to its end
static char *before, *after;        // what the last expect() skipped and matched

static struct { char *text; double t; } marks[256];
static struct { char *name; bool ok; } results[64];
static size_t n_marks, n_results;

// ---- small helpers -------------------------------------------------------
static double clock_s(clockid_t id) {
  struct timespec ts;
  clock_gettime(id, &ts);
  return ts.tv_sec + ts.tv_nsec * 1e-9;
}
static double now_s(void) { return clock_s(CLOCK_MONOTONIC) - start_s; }

static void die(const char *what) {
  fprintf(stderr, "qemu_slop_check: %s: %s\n", what, strerror(errno));
  exit(1);
}
__attribute__((format(printf, 1, 2))) static char *str(const char *f, ...) {
  char *s;
  va_list ap;
  va_start(ap, f);
  if (vasprintf(&s, f, ap) < 0) die("vasprintf");
  va_end(ap);
  return s;
}

static void mark(char *text) {
  marks[n_marks].text = text;
  marks[n_marks].t = now_s();
  fprintf(stderr, "[%8.1f s] %s\n", marks[n_marks++].t, text);
}
static void result(bool ok, char *name, char *text) {
  results[n_results].name = name;
  results[n_results++].ok = ok;
  mark(str("%s: %s", ok ? "PASS" : "FAIL", text));
}

static regex_t compile(const char *pat, int flags) {
  regex_t re;
  const int e = regcomp(&re, pat, REG_EXTENDED | REG_NEWLINE | flags);
  if (e) {
    char why[128];
    regerror(e, &re, why, sizeof why);
    fprintf(stderr, "qemu_slop_check: pattern '%s': %s\n", pat, why);
    exit(2);
  }
  return re;
}

// ---- the end -------------------------------------------------------------
// Ends whatever still runs in the console's terminal: closing it hangs up
// (once: slop_host then holds the SoC in reset, a second signal would kill it
// before that), and 10 s later what is left is killed.
static void stop_console(void) {
  if (child <= 0) return;
  close(console);
  const double kill_at = now_s() + 10;
  bool killed = false;
  while (waitpid(child, NULL, WNOHANG) == 0 || (kill(-child, 0) != 0 ? errno : 0) != ESRCH) {
    if (killed && now_s() > kill_at + 5) {
      fprintf(stderr, "qemu_slop_check: cannot end process group %d\n", (int)child);
      break;
    }
    if (!killed && now_s() > kill_at) {
      kill(-child, SIGKILL);
      killed = true;
    }
    usleep(20000);
  }
  child = 0;
}

static int summary(void) {
  size_t bad = 0;
  printf("\nSummary (%s%s):\n", label, strcmp(label, "QEMU") ? "" : ", not FPGA timings");
  for (size_t k = 0; k < n_marks; k++) printf("  %8.1f s  %s\n", marks[k].t, marks[k].text);
  for (size_t k = 0; k < n_results; k++) bad += !results[k].ok;
  printf("%zu/%zu checks passed\n", n_results - bad, n_results);
  if (bad) {
    const char *sep = "FAILED: ";
    for (size_t k = 0; k < n_results; k++)
      if (!results[k].ok) {
        printf("%s%s", sep, results[k].name);
        sep = ", ";
      }
    putchar('\n');
    return 1;
  }
  for (const char *c = label; *c; c++) putchar(toupper((unsigned char)*c));
  puts(" SLOP DEBIAN CHECK PASS");
  return 0;
}

// The run cannot go on.
static void give_up(char *why) {
  result(false, why, why);
  const size_t n = strlen(before);  // the last lines show where it hangs
  fprintf(stderr, "--- end of the console output ---\n%s\n---\n", before + (n > 1000 ? n - 1000 : 0));
  stop_console();
  summary();
  exit(stop_sig ? 128 + stop_sig : 1);
}

// ---- the console ---------------------------------------------------------
static void on_signal(int sig) { stop_sig = sig; }

static void start_console(char *const cmd[]) {
  struct winsize size = {.ws_row = 50, .ws_col = 160};
  // macOS refuses a terminal now and then when many are opened at once.
  for (int k = 0; (child = forkpty(&console, NULL, NULL, &size)) < 0; k++) {
    if (k == 20) die("forkpty");
    usleep(50000);
  }
  if (child == 0) {
    signal(SIGHUP, SIG_DFL);  // also under nohup
    execvp(cmd[0], cmd);
    die(cmd[0]);
  }
  atexit(stop_console);
  struct sigaction old, sa = {.sa_handler = on_signal};  // interrupts poll()
  sigaction(SIGINT, &sa, NULL);
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGHUP, &sa, &old);
  if (old.sa_handler == SIG_IGN) sigaction(SIGHUP, &old, NULL);  // nohup
}

// Appends the next output of the console to buf. False when it has ended.
static bool read_console(void) {
  char in[4096];
  const ssize_t n = read(console, in, sizeof in);
  if (n <= 0) return false;  // Linux: EIO
  fwrite(in, 1, (size_t)n, log_file);
  fflush(log_file);
  if (buf_len + (size_t)n + 1 > buf_size) {
    buf_size = 2 * buf_size + sizeof in;
    if (!(buf = realloc(buf, buf_size))) die("realloc");
  }
  for (ssize_t k = 0; k < n; k++) buf[buf_len++] = in[k] ? in[k] : '?';
  buf[buf_len] = 0;
  return true;
}

// Moves the first `skip` bytes of buf to before, the `len` after them to after.
static void consume(size_t skip, size_t len) {
  free(before);
  free(after);
  if (!(before = strndup(buf, skip)) || !(after = strndup(buf + skip, len))) die("strndup");
  buf_len -= skip + len;
  memmove(buf, buf + skip + len, buf_len + 1);
  scanned = 0;
}

enum { END = -1, TIMEOUT = -2 };
// Waits until one of the patterns (each within one line) comes: returns the
// index of the first in the output, END if the console ended, or TIMEOUT.
static int expect_any(const char *const *pats, int n, double timeout) {
  regex_t re[4];
  int found = TIMEOUT;
  bool ended = false;
  const double deadline = now_s() + timeout * scale;
  for (int k = 0; k < n; k++) re[k] = compile(pats[k], 0);
  for (;;) {
    regmatch_t m, first = {0};
    for (int k = 0; k < n; k++)
      if (regexec(&re[k], buf + scanned, 1, &m, 0) == 0 && (found < 0 || m.rm_so < first.rm_so)) {
        found = k;
        first = m;
      }
    if (found >= 0) {
      consume(scanned + (size_t)first.rm_so, (size_t)(first.rm_eo - first.rm_so));
      break;
    }
    const char *line = strrchr(buf + scanned, '\n');
    if (line) scanned = (size_t)(line + 1 - buf);
    if (ended) {
      found = END;
      break;
    }
    const double left = deadline - now_s();
    if (left <= 0) break;
    struct pollfd p = {.fd = console, .events = POLLIN};
    const int ready = poll(&p, 1, left < 1 ? (int)(left * 1000) + 1 : 1000);
    if (stop_sig) {
      consume(buf_len, 0);
      give_up(str("ended by signal %d", (int)stop_sig));
    }
    // It also ends when only something in the background still holds the terminal.
    ended = ready > 0 ? !read_console() : waitpid(child, NULL, WNOHANG) != 0;
  }
  if (found < 0) consume(buf_len, 0);
  for (int k = 0; k < n; k++) regfree(&re[k]);
  return found;
}
// The same, but the run ends here if none of them comes; what says in words
// what they are.
static int expect(const char *const *pats, int n, double timeout, const char *what) {
  const int i = expect_any(pats, n, timeout);
  if (i == END) give_up(str("the console ended before the %s", what));
  if (i == TIMEOUT) give_up(str("no %s within %g s", what, timeout * scale));
  return i;
}
static void expect1(const char *pat, double timeout, const char *what) { expect(&pat, 1, timeout, what); }

static void send_text(const char *text) {
  usleep(50000);  // a program that has just asked for a password drops earlier input
  const size_t n = strlen(text);
  if (write(console, text, n) != (ssize_t)n) mark(str("cannot type on the console: %s", strerror(errno)));
}
static void send_line(const char *text) {
  char *line = str("%s\n", text);
  send_text(line);
  free(line);
}

// ---- the guest -----------------------------------------------------------
static void log_in(const char *user, double boot_timeout) {
  if (release_pat) {  // host loads the images first (F2)
    expect1(release_pat, 1800, "start of the SoC");
    mark(str("SoC released (host: %s)", release_pat));
    release_pat = NULL;
  }
  expect1("SLOP_LINUX_BOOT_OK[^\r\n]*[\r\n]", boot_timeout, "boot marker");
  mark(str("boot marker: %.*s", (int)strcspn(after, "\r\n"), after));
  expect1("slop login: ", 600, "login prompt");
  mark(str("login prompt"));
  send_line(user);
  expect1("Password: ", 120, "password prompt");
  send_line(PASSWORD);
  // slop-resize asks the terminal for its size (CPR); answer it.
  static const char *const shell[] = {"slop@slop[^[:space:]]*~[^[:space:]]*\\$ ",
                                      "root@slop[^[:space:]]*~[^[:space:]]*# ", "\033\\[6n"};
  while (expect(shell, 3, 600, "shell after the login") == 2) send_text("\033[50;160R");
  mark(str("logged in as %s", user));
  send_line("export PS1='" PROMPT "'; stty cols 160 rows 50");
  expect1(PROMPT, 60, "new shell prompt");  // in the command
  expect1(PROMPT, 60, "new shell prompt");
}

// Length of the terminal control sequence at s (colours, bracketed paste,
// titles, keypad), 0 if there is none.
static size_t control_len(const char *s) {
  if (s[0] != 27 || !s[1]) return 0;
  if (strchr("=>78", s[1])) return 2;
  if (s[1] == ']') return strchr(s, 7) ? (size_t)(strchr(s, 7) - s) + 1 : 0;
  if (s[1] != '[') return 0;
  size_t n = 2;
  n += strspn(s + n, "0123456789;?");
  n += strspn(s + n, " !\"#$%&'()*+,-./");
  return s[n] >= '@' && s[n] <= '~' ? n + 1 : 0;
}

// Runs a command and returns its output (valid until the next one). With a
// pattern, its result is the check `name`.
static const char *sh(const char *cmd, double timeout, const char *pattern, const char *name) {
  char *what = str("end of '%s'", cmd);
  send_line(cmd);
  expect1(PROMPT, timeout, what);
  free(what);
  char *to = before;
  for (const char *s = before; *s;) {
    const size_t n = control_len(s);
    if (n) s += n;
    else if (*s == '\r') s++;
    else *to++ = *s++;
  }
  *to = 0;
  if (pattern) {
    regex_t re = compile(pattern, REG_NOSUB);
    result(regexec(&re, before, 0, NULL, 0) == 0, str("%s", name), str("%s", name));
    regfree(&re);
  }
  return before;
}

// The console must end by itself after a power-off.
static void expect_power_off(double timeout) {
  const bool ok = expect_any(NULL, 0, timeout) == END && strstr(before, "reboot: Power down");
  result(ok, str("poweroff ends the run (test finisher 0x5555)"), str("poweroff"));
}
static void power_off(void) {
  send_line("poweroff");
  mark(str("poweroff requested"));
  expect_power_off(600);
}

// Guest wall clock (date) vs host wall clock, for the timebase check.
struct clocks { double guest, host; };
static struct clocks read_clocks(const char *tag) {
  const double h0 = clock_s(CLOCK_REALTIME);
  const char *out = sh("date -u +%s.%N", 300, NULL, NULL);
  struct clocks c = {.host = (h0 + clock_s(CLOCK_REALTIME)) / 2};
  // The last line is the answer.
  size_t end = strlen(out);
  while (end && out[end - 1] == '\n') end--;
  size_t line = end;
  while (line && out[line - 1] != '\n') line--;
  char *rest;
  c.guest = strtod(out + line, &rest);
  if (rest == out + line || rest != out + end) {
    c.guest = 0;
    mark(str("clock %s: no answer", tag));
  } else {
    mark(str("clock %s: guest %.3f host %.3f offset %+.3f s", tag, c.guest, c.host, c.guest - c.host));
  }
  return c;
}

static void write_persist_file(void) {
  char *cmd = str("echo slop-persist-%s > ~/persist.txt && sync && cat ~/persist.txt", stamp);
  char *pattern = str("^slop-persist-%s$", stamp);
  sh(cmd, 300, pattern, "write file on pmem disk");
  free(cmd);
  free(pattern);
}
static void read_persist_file(const char *want, const char *name) {
  char *pattern = str("^slop-persist-%s$", want);
  sh("cat /home/slop/persist.txt", 300, pattern, name);
  free(pattern);
}

enum { ALWAYS, VECTOR, NO_VECTOR };  // when a step runs
struct step { const char *cmd; double timeout; const char *pattern, *name; int when; };
static const struct step SYSTEM[] = {
    {"uname -a; . /etc/os-release; echo \"$PRETTY_NAME\"; cat /etc/slop-release", 300,
     "6\\.12\\.[0-9]+-slop .*riscv64" ANY "Debian GNU/Linux 13", "kernel 6.12 + Debian 13"},
    {"cat /proc/cpuinfo; nproc; cat /proc/device-tree/model; echo", 300, "zve64d", "cpu isa has zve64d", VECTOR},
    {"cat /proc/cpuinfo; nproc; cat /proc/device-tree/model; echo", 300, "^isa[[:space:]]+: rv64[^v]*$",
     "cpu isa has no vectors", NO_VECTOR},
    {"systemctl is-system-running --wait; systemctl --failed --no-legend", 300, "^running",
     "systemd running, no failed units"},
    {"findmnt -n /; df -h /; ls -l /dev/pmem0; cat /sys/block/pmem0/size", 300,
     "/dev/pmem0[[:space:]]+ext4[[:space:]]+rw", "root on /dev/pmem0 (ext4, rw)"},
    {"free -h; free -m; cat /sys/devices/system/node/online", 300, "^0-1$", "nodes 0-1 online"},
    {"numactl --hardware", 300, "available: 2 nodes \\(0-1\\)" ANY "node 1 size: 16[0-9][0-9][0-9] MB",
     "numactl --hardware: 2 nodes, node 1 = 16 GiB"},
    {"cd ~/examples && rm -f a.out && time (gcc hello.c && ./a.out)", 300, "^Hello from slop on riscv64",
     "gcc hello.c && ./a.out"},
    {"gcc --version | head -1; ld --version | head -1; ldd --version | head -1", 300, "gcc .*14\\.",
     "gcc 14 / binutils / glibc versions"},
    {"make", 600, "rvv_vadd", "make examples"},
    {"./malloc_test 512", 600, "^MALLOC OK", "malloc test"},
    {"./numa_hbm 256", 600, "^NUMA OK \\(2 nodes\\)", "numa_hbm (libnuma onnode 0 and 1)"},
    {"./memwhere 1024", 600, "node 0: 1024 MiB$", "default malloc lands in node 0"},
    {"numactl --membind=1 ./memwhere 1024", 600, "node 1: 1024 MiB$", "numactl --membind=1 lands in node 1"},
    {"numactl --interleave=0,1 ./memwhere 1024", 600, "node 0: 512 MiB node 1: 512 MiB$",
     "numactl --interleave=0,1 splits"},
    {"grep -E 'MemTotal|MemUsed' /sys/devices/system/node/node1/meminfo", 300, NULL, NULL},
    {"./rvv_vadd", 300, "VLEN = 512 bits" ANY "^RVV OK", "RVV Zve64d user program", VECTOR},
    {"./rvv_vadd", 300, "^this core has no vector unit", "RVV program says that there is no unit", NO_VECTOR},
    {"./autovec && echo \"vector insns: $(objdump -d autovec | grep -cE '\\sv(le64|se64|fmacc|fmadd|fadd)\\.')\"",
     300, "^autovec sum 58705920 " ANY "vector insns: [1-9]", "gcc auto-vectorized Zve64d program", VECTOR},
};
static const struct step TOOLS[] = {
    {"time python3 -c 'import platform, sys; print(platform.machine(), sys.version.split()[0])'", 300,
     "riscv64 3\\.", "python3"},
    {"git --version; gdb --version | head -1; strace -V | head -1; vim --version | head -1; "
     "file /bin/bash; man -w printf", 300, "ELF 64-bit LSB pie executable, UCB RISC-V", "GNU tools present"},
    {"systemd-analyze; systemd-analyze blame --no-pager | head -15", 300, "Startup finished", "systemd-analyze"},
    {"ndctl list -N 2>/dev/null; ls /dev/rtc0 && cat /sys/class/rtc/rtc0/name; date -u", 300, NULL, NULL},
};
// With --icount guest time = 16 ns per instruction (62.5 MHz at IPC 1).
static const struct step ICOUNT[] = {
    {"cat /proc/uptime", 600, NULL, NULL},
    {"systemd-analyze; systemd-analyze blame --no-pager | head -25", 1200, "Startup finished",
     "systemd-analyze (icount)"},
    {"time (gcc -O2 -o /tmp/h examples/hello.c && /tmp/h)", 1200, "Hello from slop", "gcc hello (icount)"},
    {"time python3 -c 'print(42)'", 1200, "^42$", "python3 start (icount)"},
};
static void run_steps(const struct step *s, size_t n) {
  for (size_t k = 0; k < n; k++)
    if (s[k].when != (vector ? NO_VECTOR : VECTOR)) sh(s[k].cmd, s[k].timeout, s[k].pattern, s[k].name);
}

static void check_debian(void) {
  log_in("slop", 900);
  const struct clocks c0 = read_clocks("after login");
  run_steps(SYSTEM, COUNT(SYSTEM));
  send_line("sudo -k; sudo id");
  expect1(SUDO_PASSWORD, 120, "password question of sudo");
  send_line(PASSWORD);
  expect1(PROMPT, 120, "end of 'sudo id'");
  result(strstr(before, "uid=0(root)"), str("sudo"), str("sudo"));
  run_steps(TOOLS, COUNT(TOOLS));

  // Timebase: `sleep 10` must take 10 s of host wall time (plus exec
  // overhead), and the guest clock must not drift against the host's.
  const double h = now_s();
  sh("sleep 10", 300, NULL, NULL);
  const double dt = now_s() - h;
  result(9.9 <= dt && dt <= 13.0, str("sleep 10 took %.2f s host wall time", dt),
         str("sleep 10 = %.2f s of host wall time", dt));
  const struct clocks c1 = read_clocks("end");
  const double guest = c1.guest - c0.guest, host = c1.host - c0.host, drift = (guest - host) / host * 100;
  result(c0.guest > 0 && c1.guest > 0 && -0.5 < drift && drift < 0.5,
         str("guest clock drift %+.3f %% over %.0f s", drift, host),
         str("guest clock %.1f s vs host %.1f s (drift %+.3f %%)", guest, host, drift));

  write_persist_file();
  if (no_reboot) {
    static const char *const ask[] = {SUDO_PASSWORD};
    send_line("sudo poweroff");
    mark(str("poweroff requested"));
    // Without a question the console ends here, and what it said is in before.
    const int i = expect_any(ask, 1, 1200);
    if (i == 0) {
      send_line(PASSWORD);
      expect_power_off(1200);
    } else {
      result(i == END && strstr(before, "reboot: Power down"), str("poweroff ends the run (test finisher 0x5555)"),
             str("poweroff"));
    }
    return;
  }

  // Reboot through the test finisher (0x7777); QEMU resets in place.
  static const char *const restart[] = {"reboot: Restarting system", SUDO_PASSWORD};
  send_line("sudo reboot");
  mark(str("reboot requested"));
  if (expect(restart, 2, 300, "restart") == 1) send_line(PASSWORD);
  log_in("root", 900);
  read_persist_file(stamp, "file survived reboot");
  sh("journalctl --list-boots --no-pager | tail -3", 300, NULL, NULL);
  power_off();
}

static void check_persistence(void) {
  log_in("root", 900);
  read_persist_file(persist_stamp, "file survived power-off, save and reload");
  sh("systemd-analyze; journalctl --list-boots --no-pager | tail -3", 600, NULL, NULL);
  power_off();
}

static void check_icount(void) {
  log_in("slop", 900);
  run_steps(ICOUNT, COUNT(ICOUNT));
  send_line("sudo poweroff");
  expect1(SUDO_PASSWORD, 120, "password question of sudo");
  send_line(PASSWORD);
  if (expect_any(NULL, 0, 1200) != END) give_up(str("no power-off within %g s", 1200 * scale));
  mark(str("powered off"));
}

// ---- options -------------------------------------------------------------
static void usage(FILE *to) {
  fputs("usage: qemu_slop_check [options]    (from the repository root)\n"
        "  --log FILE         console transcript (default build/debian/qemu-check.log)\n"
        "  --fresh            recreate the QEMU disk from the built image\n"
        "  --icount           instruction-counting QEMU (62.5 MHz at IPC 1)\n"
        "  --vector           the core has the vector unit: check that Linux uses it.\n"
        "                     Without this option the unit must not be there\n"
        "  --cmd CMD          console command to run instead of QEMU (shell string,\n"
        "                     e.g. slop_host --console ...)\n"
        "  --scale X          timeout multiplier (default 1, with --icount 20)\n"
        "  --label NAME       platform name in the summary (default QEMU)\n"
        "  --release PATTERN  extended regular expression the console command prints\n"
        "                     when the SoC starts (e.g. 'SoC released' for slop_host);\n"
        "                     times are then also measured from it\n"
        "  --no-reboot        skip the reboot round (poweroff after the checks)\n"
        "  --stamp TEXT       content tag of the file written to the disk\n"
        "  --persist-check STAMP  only log in as root, check ~slop/persist.txt, power off\n", to);
}

int main(int argc, char **argv) {
  static const struct option opts[] = {
      {"log", required_argument, NULL, 'l'},       {"fresh", no_argument, NULL, 'f'},
      {"icount", no_argument, NULL, 'i'},          {"cmd", required_argument, NULL, 'c'},
      {"scale", required_argument, NULL, 's'},     {"label", required_argument, NULL, 'n'},
      {"release", required_argument, NULL, 'r'},   {"no-reboot", no_argument, NULL, 'b'},
      {"vector", no_argument, NULL, 'v'},
      {"stamp", required_argument, NULL, 't'},     {"persist-check", required_argument, NULL, 'p'},
      {"help", no_argument, NULL, 'h'},            {NULL, 0, NULL, 0}};
  const char *log_path = "build/debian/qemu-check.log", *cmd = NULL;
  bool fresh = false, icount = false;
  char *rest;
  stamp = str("%lld", (long long)time(NULL));
  for (int o; (o = getopt_long(argc, argv, "h", opts, NULL)) != -1;) {
    switch (o) {
      case 'l': log_path = optarg; break;
      case 'f': fresh = true; break;
      case 'i': icount = true; break;
      case 'c': cmd = optarg; break;
      case 's':
        scale = strtod(optarg, &rest);
        if (*rest || !(scale > 0)) {
          fprintf(stderr, "qemu_slop_check: --scale needs a number above 0, not '%s'\n", optarg);
          return 2;
        }
        break;
      case 'n': label = optarg; break;
      case 'r': release_pat = optarg; break;
      case 'b': no_reboot = true; break;
      case 'v': vector = true; break;
      case 't': stamp = optarg; break;
      case 'p': persist_stamp = optarg; break;
      case 'h': usage(stdout); return 0;
      default: usage(stderr); return 2;
    }
  }
  if (optind < argc) {
    usage(stderr);
    return 2;
  }
  if (scale == 0) scale = icount ? 20 : 1;
  if (release_pat) compile(release_pat, 0);  // a wrong pattern ends here, before the boot
  if (!(log_file = fopen(log_path, "wb"))) die(log_path);
  if (!(buf = calloc(1, buf_size = 4096))) die("calloc");

  char *qemu[6] = {"bash", "scripts/qemu_slop_boot.sh"};
  int n = 2;
  if (fresh) qemu[n++] = "--fresh";
  if (icount) qemu[n++] = "--icount";
  if (vector) qemu[n++] = "--vector";
  char *const given[] = {"bash", "-c", (char *)cmd, NULL};
  start_s = clock_s(CLOCK_MONOTONIC);
  start_console(cmd ? given : qemu);
  if (persist_stamp) check_persistence();
  else if (icount) check_icount();
  else check_debian();
  stop_console();
  return summary();
}
