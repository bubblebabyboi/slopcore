/* The two ends of the RAM (issue #276): the first and the last byte and
 * the bytes next to them. Everything in the RAM must be cacheable and
 * nothing outside: the core may fetch, and later load, from a cacheable
 * address before it knows that the program wants it. Runs on
 * slop_fpga_top (128 MiB and the F2 map) and slop_soc_top.
 *
 * Whether an access was cached is read from the event counters: the first
 * access to a line counts one L1 miss, an uncached access none.
 *
 *  1. In the RAM: loads, stores and fetches at both ends are cached. At its
 *     end also atomics, a page table and vector loads and stores.
 *  2. A return with a changed ra behind a call in the last four bytes: the
 *     return stack names the address behind the RAM, and the wrong path
 *     must not reach the bus. slop_fpga_top would report a bus error.
 *  3. Outside, really executed: no access fault, as the bus has no way to
 *     report one (docs/CORE.md "Memory bus"). Reads give 0 and writes are
 *     lost, so a fetch is an illegal instruction and a walk a page fault.
 *     The FPGA bridge records the first one behind the RAM (--expect-err).
 *
 * MAILBOX: end of the RAM, 0 = 128 MiB. Bit 0: leave out 3.
 * Prints "RAM RANGE PASS" or "RAM RANGE FAIL". */
#include <stdint.h>

#define UART ((volatile uint8_t *)0x10000000UL)
#define MAILBOX ((volatile uint64_t *)0x80080000UL)
#define EVICT_BASE 0x80200000UL
#define BASE 0x80000000UL
#define NONE (~0ull)          /* trap.cause: nothing happened */
#define C_RET 0x8082u         /* c.jr ra */

static void putc_(char c) {
  while ((UART[5] & 0x20) == 0) {
  }
  UART[0] = (uint8_t)c;
}
static void puts_(const char *s) {
  while (*s) putc_(*s++);
}
static void puthex(uint64_t v) {
  puts_("0x");
  for (int i = 60; i >= 0; i -= 4) putc_("0123456789abcdef"[(v >> i) & 15]);
}
static int fails;
static void check(const char *what, uint64_t a, uint64_t got, uint64_t want) {
  if (got == want) return;
  fails++;
  puts_("RAM RANGE: ");
  puts_(what);
  puts_(" at ");
  puthex(a);
  puts_(" gives ");
  puthex(got);
  puts_(", expected ");
  puthex(want);
  puts_("\r\n");
}

/* A trap records its cause and goes on at the address in t2. */
struct {
  uint64_t cause, epc, tval;
} trap;
void on_trap(void);
/* Leave the first 16 KiB to startup and the preceding F2 payloads.
 * For example, f2_memtest jumps from BASE+0x5a into the first line.
 * The old warm-up trap handler crossed that PC. FENCE.I flushes the
 * I-cache but a surviving prediction can fill BASE before we count.
 * Keep the handler and the rest of the probe above those addresses. */
__asm__(".text\n.balign 16384\n"
        "on_trap:\n"
        "  la t0, trap\n"
        "  csrr t1, mcause\n  sd t1, 0(t0)\n"
        "  csrr t1, mepc\n  sd t1, 8(t0)\n"
        "  csrr t1, mtval\n  sd t1, 16(t0)\n"
        "  csrw mepc, t2\n"
        "  mret\n");
static void check_trap(const char *what, uint64_t a, uint64_t cause, uint64_t epc) {
  check(what, a, trap.cause, cause);
  if (cause != NONE) check("mepc", a, trap.epc, epc);
  trap.cause = NONE;
}

/* 12 instructions, so that the counters have everything older. */
#define SETTLE ".rept 12\n nop\n .endr\n"
/* Runs one access and counts the misses of one L1 (counter 3: I$, 4: D$). */
#define COUNTED(ctr, access) \
  SETTLE "csrr %[n], mhpmcounter" #ctr "\n la t2, 1f\n" access "\n1:\n" \
  SETTLE "csrr t0, mhpmcounter" #ctr "\n sub %[n], t0, %[n]\n"
#define CLOBBER "t0", "t1", "t2", "memory"

/* Keep all 24 lines in one eight-way set on both data caches.
 * A 4 KiB stride reaches four different sets on the 128 KiB cache,
 * leaving only six competitors per set. Preserve PA[13:6] instead. */
static void evict(uint64_t a) {
  for (int i = 0; i < 24; i++) (void)*(volatile uint64_t *)(EVICT_BASE + (a & 0x3FC0) + 16384u * (unsigned)i);
}
static uint64_t load(uint64_t a, uint64_t *misses) {
  uint64_t v = 0, n;
  evict(a);
  __asm__ volatile(COUNTED(4, "lbu %[v], 0(%[a])") : [v] "+r"(v), [n] "=&r"(n) : [a] "r"(a) : CLOBBER);
  *misses = n;
  return v;
}
static uint64_t store(uint64_t a, uint64_t v) {
  uint64_t n;
  evict(a);
  __asm__ volatile(COUNTED(4, "sb %[v], 0(%[a])") : [n] "=&r"(n) : [a] "r"(a), [v] "r"(v) : CLOBBER);
  return n;
}
/* Goes to a, where the code returns or traps. By MRET, as the core would
 * guess where a JALR goes and fetch other lines; the JAL tells the return
 * stack the right way back. Not inlined: fetch() needs the same code thrice. */
static uint64_t __attribute__((noinline)) call(uint64_t a) {
  uint64_t n;
  __asm__ volatile(COUNTED(3, "j 3f\n2: csrw mepc, %[a]\n li t0, 3 << 11\n csrs mstatus, t0\n mret\n"
                              "3: jal ra, 2b")
                   : [n] "=&r"(n) : [a] "r"(a) : "ra", CLOBBER);
  return n;
}
/* First a trap and a return here, so that only the line of a can miss. */
static uint64_t fetch(uint64_t a) {
  static const uint16_t __attribute__((aligned(64))) here[] = {0, C_RET};
  __asm__ volatile("fence.i" ::: "memory");
  call((uint64_t)&here[0]);
  call((uint64_t)&here[1]);
  trap.cause = NONE;
  return call(a);
}

static uint64_t amoadd(uint64_t a, uint64_t v) {
  uint64_t old = NONE;
  __asm__ volatile("la t2, 1f\n amoadd.d %0, %2, (%1)\n1:" : "+r"(old) : "r"(a), "r"(v) : CLOBBER);
  return old;
}
/* The value of the LR; *fail = result of the SC. */
static uint64_t lrsc(uint64_t a, uint64_t v, uint64_t *fail) {
  uint64_t old = NONE, f = NONE;
  __asm__ volatile("la t2, 1f\n lr.d %0, (%2)\n sc.d %1, %3, (%2)\n1:"
                   : "+&r"(old), "+&r"(f) : "r"(a), "r"(v) : CLOBBER);
  *fail = f;
  return old;
}
static void vcopy(uint64_t to, uint64_t from, uint64_t n) {
  __asm__ volatile(".option push\n .option arch, +v\n la t2, 1f\n"
                   "vsetvli t0, %2, e8, m1, ta, ma\n vle8.v v8, (%1)\n vse8.v v8, (%0)\n"
                   "1: .option pop" : : "r"(to), "r"(from), "r"(n) : CLOBBER);
}
/* A load in S-mode through the root page table at root. */
static uint64_t walk(uint64_t root, uint64_t va) {
  uint64_t v = NONE;
  __asm__ volatile("csrw satp, %1\n sfence.vma\n la t2, 1f\n"
                   "li t0, 3 << 11\n csrc mstatus, t0\n"
                   "li t0, (1 << 17) | (1 << 11)\n csrs mstatus, t0\n"   /* MPRV, MPP = S */
                   "ld %0, 0(%2)\n"
                   "1: li t0, 1 << 17\n csrc mstatus, t0\n csrw satp, zero\n sfence.vma"
                   : "+r"(v) : "r"((8ull << 60) | (root >> 12)), "r"(va) : CLOBBER);
  return v;
}
/* Eight calls from the last four bytes. The function called comes back to
 * another place, and a division keeps that address waiting. */
static void wrong_path(uint64_t end) {
  *(volatile uint32_t *)(end - 4) = 0x000300E7;   /* jalr ra, 0(t1) */
  __asm__ volatile("fence.i\n li t3, 8\n li t5, 7\n la t1, 2f\n la t0, 3f\n"
                   "1: jr %0\n"
                   ".balign 4\n"
                   "2: div t4, zero, t5\n add ra, t0, t4\n ret\n"
                   ".balign 4\n"
                   "3: addi t3, t3, -1\n bnez t3, 1b\n"
                   : : "r"(end - 4) : "ra", "t3", "t4", "t5", CLOBBER);
}

static uint8_t vin[32], vout[32];
static uint64_t has_vector;   /* misa.V: the core has the vector unit */

static void inside(uint64_t end) {
  const uint64_t edge[] = {BASE, end - 1};
  const uint64_t code[] = {BASE, end - 2};
  uint64_t n, v;
  for (int i = 0; i < 2; i++) {
    const uint8_t old = (uint8_t)load(edge[i], &n);
    check("misses of a load", edge[i], n, 1);
    check("misses of a store", edge[i], store(edge[i], old ^ 0x5Au), 1);
    v = load(edge[i], &n);
    check("load after store", edge[i], v, old ^ 0x5Au);
    store(edge[i], old);
    check_trap("trap of load, store", edge[i], NONE, 0);
  }
  for (int i = 0; i < 2; i++) {
    volatile uint16_t *p = (volatile uint16_t *)code[i];
    const uint16_t old = *p;
    *p = C_RET;
    check("misses of a fetch", code[i], fetch(code[i]), 1);
    check_trap("trap of a fetch", code[i], NONE, 0);
    check("misses of a warm fetch", code[i], call(code[i]), 0);
    *p = old;
    check_trap("trap of a warm fetch", code[i], NONE, 0);
  }

  const uint64_t a = end - 8;
  *(volatile uint64_t *)a = 1000;
  check("amoadd", a, amoadd(a, 1), 1000);
  check("lr", a, lrsc(a, 77, &v), 1001);
  check("sc", a, v, 0);
  evict(a);
  check("load after sc", a, *(volatile uint64_t *)a, 77);

  /* The last entry maps the first GiB of the RAM at the top of the VAs. */
  *(volatile uint64_t *)a = (BASE >> 2) | 0xCF;
  const uint64_t va = 0xFFFFFFFFC0000000ull + ((uint64_t)&vin - BASE);
  for (int i = 0; i < 32; i++) vin[i] = (uint8_t)(0xC1 + 3 * i);
  evict(a);
  check("load through the last entry", a, walk(end - 4096, va), *(uint64_t *)vin);
  check_trap("trap in the last page", end, NONE, 0);

  if (!has_vector) return;
  vcopy(end - 32, (uint64_t)vin, 32);
  evict(a);
  vcopy((uint64_t)vout, end - 32, 32);
  for (int i = 0; i < 32; i++) check("vector byte", end - 32 + (uint64_t)i, vout[i], vin[i]);
  check_trap("trap of a vector access", end, NONE, 0);
}

static void outside(uint64_t end) {
  /* Below the RAM first: it belongs to the device port, so the bridge must
   * record end as the first error. */
  const uint64_t edge[] = {BASE - 1, end};
  const uint64_t code[] = {end, BASE - 2};
  uint64_t n, v;
  store(end - 1, 0x3C);
  const uint8_t first = *(volatile uint8_t *)BASE;
  for (int i = 0; i < 2; i++) {
    v = load(edge[i], &n);
    check("load", edge[i], v, 0);
    check("misses of a load", edge[i], n, 0);
    check("misses of a store", edge[i], store(edge[i], 0xA5), 0);
    v = *(volatile uint8_t *)edge[i];
    check("load after store", edge[i], v, 0);
    check_trap("trap of load, store", edge[i], NONE, 0);
  }
  check("last byte", end - 1, load(end - 1, &n), 0x3C);
  check("first byte", BASE, load(BASE, &n), first);
  for (int i = 0; i < 2; i++) {
    /* Below the RAM the core fetches on, into the first line: one miss. */
    check("misses of a fetch", code[i], fetch(code[i]), (uint64_t)i);
    check_trap("trap of a fetch", code[i], 2, code[i]);
  }
  /* A 4-byte return, half of it outside: the zeros there complete it. */
  *(volatile uint16_t *)(end - 2) = 0x8067;
  check("misses of half a fetch", end - 2, fetch(end - 2), 1);
  check_trap("trap of half a fetch", end - 2, NONE, 0);

  check("amoadd", end, amoadd(end, 5), 0);
  check("lr", end, lrsc(end, 5, &v), 0);
  check("load after sc", end, *(volatile uint64_t *)end, 0);
  check_trap("trap of an atomic", end, NONE, 0);

  walk(end, 0xFFFFFFFFC0000000ull);
  check("mtval", end, trap.tval, 0xFFFFFFFFC0000000ull);
  check("trap of a page walk", end, trap.cause, 13);
  trap.cause = NONE;

  if (!has_vector) return;
  vcopy(end - 16, (uint64_t)vin, 32);   /* half of it outside */
  evict(end - 1);
  evict(end);
  vcopy((uint64_t)vout, end - 16, 32);
  for (int i = 0; i < 32; i++)
    check("vector byte", end - 16 + (uint64_t)i, vout[i], i < 16 ? vin[i] : 0);
  check_trap("trap of a vector load", end, NONE, 0);
}

int main(void) {
  const uint64_t end = *MAILBOX ? *MAILBOX & ~1ull : BASE + (128ull << 20);
  trap.cause = NONE;
  __asm__("csrr %0, misa" : "=r"(has_vector));
  has_vector = has_vector >> 21 & 1;
  /* Vector unit on, if there is one; the PMP allows everything in S-mode. */
  __asm__ volatile("csrw mtvec, %0\n csrs mstatus, %1\n"
                   "csrw mhpmevent3, %2\n csrw mhpmevent4, %3\n"
                   "csrw pmpaddr0, %4\n csrw pmpcfg0, %5"
                   : : "r"(on_trap), "r"(has_vector << 9), "r"(17ull), "r"(20ull), "r"(-1ll), "r"(0x1Full));
  puts_("RAM RANGE: end ");
  puthex(end);
  puts_(has_vector ? ", with vector accesses\r\n" : ", no vector unit\r\n");
  inside(end);
  wrong_path(end);
  if ((*MAILBOX & 1) == 0) outside(end);
  puts_(fails ? "RAM RANGE FAIL\r\n" : "RAM RANGE PASS\r\n");
  for (;;) __asm__ volatile("wfi");
}
