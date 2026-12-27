/* micro_kernel: what an operating system uses much, in cycles per operation,
 * in S mode with Sv39 on. Each operation of the first table runs alone, and
 * between 16 ordinary instructions whose data are in one page or in four: then
 * the number is what it adds to them. Kernels: kernels.S. */
#include "micro.h"

typedef void kernel_t(void);
uint64_t in_s_mode(kernel_t *fn, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t sp);

#define OPS(X)                                                                 \
  X(k_base, 1) X(k_csrr_scratch, 1) X(k_csrr_sstatus, 1) X(k_csrr_time, 1)     \
  X(k_csrw_scratch, 1) X(k_csrw_sepc, 1) X(k_csrw_sie, 1) X(k_irq_off, 1)      \
  X(k_irq_save_restore, 1) X(k_user_access, 1) X(k_amoadd, 1)                  \
  X(k_amoadd_aqrl, 1) X(k_lrsc, 1) X(k_cmpxchg, 1) X(k_fence_rw_rw, 1)         \
  X(k_fence_w_w, 1) X(k_fence_r_rw, 1) X(k_fence_i, 0) X(k_sfence_one, 1)      \
  X(k_sfence_all, 1) X(k_ecall_m, 1) X(k_ebreak_s, 1) X(k_io_load, 1)          \
  X(k_io_store, 1) X(k_sd_ld, 1) X(k_sd_lw, 1) X(k_sb_ld, 1) X(k_sw_sw_ld, 1)

#define DECLARE(name, full) extern kernel_t name##_0, name##_1, name##_4;
OPS(DECLARE)
extern kernel_t k_stride, k_chase, k_fill, k_copy, k_calls, k_indirect, k_nothing;

static const struct {
  const char *name;
  kernel_t *k[3];
} ops[] = {
#define ROW(name, full) {#name, {name##_0, name##_1, name##_4}},
    OPS(ROW)};

#define PTES 512
#define SMALL 16 /* the first 32 MiB of RAM: 4 KiB pages */
static uint64_t root[PTES] __attribute__((aligned(4096)));
static uint64_t mid[2][PTES] __attribute__((aligned(4096)));
static uint64_t leaf[SMALL][PTES] __attribute__((aligned(4096)));
static uint8_t data[8][4096 + 64] __attribute__((aligned(4096)));
static uint8_t s_stack[4096] __attribute__((aligned(4096)));

#define RAM 0x80000000ull
#define BIG 0x40000000ull /* the same memory at RAM + BIG, in 2 MiB pages */
#define FLAGS 0xcfull     /* V R W X A D */

static uint64_t pte(uint64_t pa, uint64_t flags) { return (pa >> 12 << 10) | flags; }

static void map(void) {
  root[0] = pte(0, FLAGS); /* devices: 1 GiB */
  root[2] = pte((uint64_t)(uintptr_t)mid[0], 1);
  root[3] = pte((uint64_t)(uintptr_t)mid[1], 1);
  for (uint64_t i = 0; i < 64; i++) {
    mid[0][i] = i < SMALL ? pte((uint64_t)(uintptr_t)leaf[i], 1) : pte(RAM + (i << 21), FLAGS);
    mid[1][i] = pte(RAM + (i << 21), FLAGS);
  }
  for (uint64_t i = 0; i < SMALL * PTES; i++)
    leaf[i / PTES][i % PTES] = pte(RAM + (i << 12), FLAGS);
}

static uint64_t milli(uint64_t cycles, uint64_t n) { return (cycles * 1000 + n / 2) / n; }
static uint64_t run(kernel_t *k, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
  in_s_mode(k, 1, b, c, d, (uint64_t)(uintptr_t)(s_stack + sizeof s_stack));
  return in_s_mode(k, a, b, c, d, (uint64_t)(uintptr_t)(s_stack + sizeof s_stack));
}
static void one(const char *name, uint64_t cycles, uint64_t n) {
  uint64_t m = milli(cycles, n);
  slop_printf("KERNEL %s ops=%lu cycles=%lu cycles/op=%lu.%03lu\n", name, n, cycles, m / 1000,
               m % 1000);
}

int main(void) {
  const uint64_t trips = MICRO_ITERS / 8;
  uint64_t p[4], base[3] = {0, 0, 0};
  map();
  slop_csr_write(pmpaddr0, ~0ull);
  slop_csr_write(pmpcfg0, 0x1f);
  slop_csr_write(medeleg, 1u << 3);
  slop_csr_write(mcounteren, 7);
  slop_csr_write(satp, (8ull << 60) | ((uint64_t)(uintptr_t)root >> 12));
  __asm__ volatile("sfence.vma");
  for (int i = 0; i < 4; i++) p[i] = (uint64_t)(uintptr_t)data + i * (4096 + 64);

  for (unsigned i = 0; i < sizeof ops / sizeof ops[0]; i++) {
    uint64_t c[3];
    for (int v = 0; v < 3; v++) {
      uint64_t n = v ? trips * 8 : trips * 16;
      *(volatile uint64_t *)(uintptr_t)(p[3] + 4096 + 64) = 2;
      c[v] = milli(run(ops[i].k[v], trips, p[0], p[1], p[2]), n);
      if (i == 0) base[v] = c[v];
    }
    slop_printf("OP %s alone=%lu.%03lu with1=%lu.%03lu with4=%lu.%03lu", ops[i].name,
                 c[0] / 1000, c[0] % 1000, c[1] / 1000, c[1] % 1000, c[2] / 1000, c[2] % 1000);
    if (i != 0) {
      long d1 = (long)(c[1] - base[1]), d4 = (long)(c[2] - base[2]);
      slop_printf(" adds1=%ld adds4=%ld (thousandths)", d1, d4);
    }
    slop_printf("\n");
  }

  {
    const uint64_t far = RAM + (8ull << 21); /* not used by the program */
    static const uint64_t pages[] = {16, 48, 128, 1024, 3000};
    for (int i = 0; i < 5; i++)
      for (int big = 0; big < 2; big++) {
        uint64_t t = pages[i] >= 1024 ? 2 : 16;
        slop_printf("%s %lu pages of %s: ", "loads over", pages[i], big ? "2M" : "4K");
        one("stride", run(&k_stride, t, far + big * BIG, 4096 + 64, pages[i]), t * pages[i]);
        slop_printf("%s %lu pages of %s: ", "loads over", pages[i], big ? "2M" : "4K");
        one("chase", run(&k_chase, t, far + big * BIG, 4096 + 64, pages[i]), t * pages[i]);
      }
    one("fill_4K_hit", run(&k_fill, 16, far, 4096, 0), 16 * 512);
    one("fill_64K_miss", run(&k_fill, 2, far + BIG, 65536, 0), 2 * 8192);
    one("read_64K_miss_stride64", run(&k_stride, 2, far + BIG, 64, 1024), 2 * 1024);
    one("copy_4K_hit", run(&k_copy, 16, far, far + 8192, 4096), 16 * 512);
    one("copy_64K_miss", run(&k_copy, 2, far + BIG, far + BIG + 65536, 65536), 2 * 8192);
  }
  {
    static const uint64_t depth[] = {2, 4, 8, 12, 16, 24};
    for (int i = 0; i < 6; i++) {
      slop_printf("depth %lu ", depth[i]);
      one("calls", run(&k_calls, 64, depth[i], 0, 0), 64 * depth[i]);
    }
    for (uint64_t n = 1; n <= 16; n *= 4) {
      slop_printf("targets %lu ", n);
      one("indirect", run(&k_indirect, 1024, n, 0, 0), 1024);
    }
  }
  one("nothing", run(&k_nothing, 1, 0, 0, 0), 1);
  slop_pass();
}
