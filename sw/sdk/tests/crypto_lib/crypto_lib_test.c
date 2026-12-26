/* Tests slop_crypto_lib.h against answers from outside: cases.py writes a
 * file with published examples and with random cases computed by OpenSSL.
 * Each case is run in one call and in pieces, at random alignments, in place
 * and not, with guard bytes around each output. For GCM, every byte of the
 * tag and some of the rest are changed once.
 *
 * Secrets: what a function leaves on the stack must not depend on them, nor
 * how long it takes, nor which instructions it runs and which addresses it
 * uses. The time and the addresses (trace.py) are checked in a run of its
 * own, on bare metal without a file and with the caches off.
 *
 * On the SoC the file is loaded at CASES (make crypto-lib in sim/); on Linux
 * its name is the argument. */
#include "slop_crypto_lib.h"
#ifdef __linux__
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#define slop_printf printf
#else
#include "slop.h"
#define CASES 0x84000000
#endif

enum { END, SHA256, SHA384, SHA512, HMAC256, HMAC384, HMAC512, AES, CTR, GCM, CRC32, OPS };

typedef struct {
  char name[40];
  uint32_t op, key_len, iv_len, aad_len, in_len, out_len, tag_len;
  uint8_t data[]; /* key, iv, aad, in, out, tag; then up to a multiple of 8 */
} case_t;

#define MAX_LEN 4096
static const case_t *now;
static uint32_t calls;

static void failed(int line, const char *what) {
  slop_printf("%s: line %d: %s\n", now ? now->name : "no case", line, what);
#ifdef __linux__
  exit(1);
#else
  slop_fail("crypto_lib");
#endif
}
#define CHECK(cond) ((cond) ? (void)0 : failed(__LINE__, #cond))

static uint32_t below(uint32_t n) { /* xorshift64* */
  static uint64_t s = 0x9e3779b97f4a7c15;
  s ^= s >> 12;
  s ^= s << 25;
  s ^= s >> 27;
  return (uint32_t)((s * 0x2545f4914f6cdd1d) >> 33) % n;
}

/* ---------------- buffers ---------------- */
/* An input: a copy of the data at a random alignment. On Linux it ends where
 * the readable memory ends, so that reading further is a crash. */
enum { KEY, IV, AAD, IN, TAG, INPUTS };
static uint8_t *input(int which, const uint8_t *data, size_t len) {
#ifdef __linux__
  static uint8_t *mem[INPUTS];
  const size_t size = 2 * MAX_LEN;
  if (!mem[which]) {
    mem[which] = (uint8_t *)mmap(0, size + 4096, PROT_READ | PROT_WRITE,
                                 MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(mem[which] != MAP_FAILED && mprotect(mem[which] + size, 4096, PROT_NONE) == 0);
  }
  uint8_t *p = mem[which] + size - len - (below(2) ? 0 : below(8));
#else
  static uint64_t mem[INPUTS][MAX_LEN / 8 + 1];
  uint8_t *p = (uint8_t *)mem[which] + (below(3) ? below(8) : 0);
#endif
  if (len) memcpy(p, data, len);
  return p;
}

/* An output at a random alignment between guard bytes. */
static uint64_t out_mem[MAX_LEN / 8 + 4];
static uint8_t *out_buf;
static size_t out_len;
static uint8_t *output(size_t len) {
  memset(out_mem, 0xa5, (len + 31) & ~(size_t)7);
  out_buf = (uint8_t *)out_mem + 8 + (below(3) ? below(8) : 0);
  out_len = len;
  calls++;
  return out_buf;
}
static int untouched(const uint8_t *p, const uint8_t *end) {
  while (p < end && *p == 0xa5) p++;
  return p >= end;
}
#define GUARDS_OK()                          \
  (untouched((uint8_t *)out_mem, out_buf) && \
   untouched(out_buf + out_len, out_buf + out_len + 9))
#define CHECK_OUT(want) CHECK(memcmp(out_buf, want, out_len) == 0 && GUARDS_OK())

/* ---------------- one function for each kind of case ---------------- */
static size_t piece(size_t left) {
  static const uint32_t limit[4] = {4, 20, 150, 300};
  const size_t n = below(limit[below(4)]);
  return n < left ? n : left;
}

static void check_sha(int which, const uint8_t *msg, size_t len, const uint8_t *want, size_t size) {
  static void (*const one_call[3])(const void *, size_t, uint8_t *) = {slop_sha256, slop_sha384,
                                                                       slop_sha512};
  static void (*const init[3])(slop_sha2_t *) = {slop_sha256_init, slop_sha384_init,
                                                 slop_sha512_init};
  one_call[which](input(IN, msg, len), len, output(size));
  CHECK_OUT(want);
  for (int i = 0; i < 3; i++) {
    const uint8_t *p = input(IN, msg, len);
    slop_sha2_t s;
    init[which](&s);
    for (size_t n, left = len; left; left -= n, p += n) slop_sha2_update(&s, p, n = piece(left));
    slop_sha2_update(&s, NULL, 0);
    slop_sha2_final(&s, output(size));
    CHECK_OUT(want);
  }
}

static void check_hmac(int which, const uint8_t *key, size_t key_len, const uint8_t *msg,
                       size_t len, const uint8_t *want, size_t size) {
  static void (*const one_call[3])(const void *, size_t, const void *, size_t, uint8_t *) = {
      slop_hmac_sha256, slop_hmac_sha384, slop_hmac_sha512};
  static void (*const init[3])(slop_hmac_t *, const void *, size_t) = {
      slop_hmac_sha256_init, slop_hmac_sha384_init, slop_hmac_sha512_init};
  key = input(KEY, key, key_len);
  one_call[which](key, key_len, input(IN, msg, len), len, output(size));
  CHECK_OUT(want);
  slop_hmac_t start;
  init[which](&start, key, key_len);
  for (int i = 0; i < 3; i++) {
    const uint8_t *p = input(IN, msg, len);
    slop_hmac_t h = start;
    for (size_t n, left = len; left; left -= n, p += n) slop_hmac_update(&h, p, n = piece(left));
    slop_hmac_final(&h, output(size));
    CHECK_OUT(want);
  }
}

static void check_block(const slop_aes_key_t *k, const uint8_t *text, const uint8_t *want) {
  slop_aes_encrypt_block(k, input(IN, text, 16), output(16));
  CHECK_OUT(want);
  slop_aes_decrypt_block(k, out_buf, out_buf);
  CHECK_OUT(text);
  slop_aes_encrypt_block(k, out_buf, out_buf);
  CHECK_OUT(want);
  slop_aes_decrypt_block(k, input(IN, want, 16), output(16));
  CHECK_OUT(text);
}

static void check_ctr(const slop_aes_key_t *k, const uint8_t *iv, const uint8_t *text, size_t len,
                      const uint8_t *want) {
  uint8_t counter[16];
  slop_aes_ctr(k, input(IV, iv, 16), input(IN, text, len), output(len), len);
  CHECK_OUT(want);
  slop_aes_ctr(k, iv, out_buf, out_buf, len); /* in place, and back */
  CHECK_OUT(text);
  /* In pieces, as the header says: block n uses counter iv + n. */
  const uint8_t *p = input(IN, text, len);
  uint8_t *out = output(len);
  memcpy(counter, iv, 16);
  for (size_t n, left = len; left; left -= n, p += n, out += n) {
    const uint32_t blocks = below(9);
    n = 16 * blocks < left ? 16 * blocks : left;
    slop_aes_ctr(k, counter, p, out, n);
    for (uint32_t i = 0; i < blocks; i++)
      for (int j = 15; j >= 0 && ++counter[j] == 0; j--) {
      }
  }
  CHECK_OUT(want);
}

static void check_gcm(const slop_aes_key_t *k, const case_t *c, const uint8_t *iv,
                      const uint8_t *aad, const uint8_t *text, const uint8_t *want,
                      const uint8_t *tag) {
  const size_t len = c->in_len, aad_len = c->aad_len;
  uint8_t *iv_p = input(IV, iv, 12), *aad_p = input(AAD, aad, aad_len), got[17];
  const uint32_t shift = below(2);
  slop_aes_gcm_seal(k, iv_p, aad_p, aad_len, input(IN, text, len), len, output(len), got + shift);
  CHECK_OUT(want);
  CHECK(memcmp(got + shift, tag, 16) == 0);
  CHECK(slop_aes_gcm_open(k, iv_p, aad_p, aad_len, out_buf, len, got + shift, out_buf) == 1);
  CHECK_OUT(text);
  slop_aes_gcm_seal(k, iv_p, aad_p, aad_len, out_buf, len, out_buf, got);
  CHECK_OUT(want);
  CHECK(memcmp(got, tag, 16) == 0);

  uint8_t *in = input(IN, want, len), *tag_p = input(TAG, tag, 16), *out = output(len);
#define REFUSED(text_len, a_len) \
  CHECK(slop_aes_gcm_open(k, iv_p, aad_p, a_len, in, text_len, tag_p, out) == 0)
#define CHANGED(byte)                             \
  {                                               \
    const uint8_t bit = (uint8_t)(1 << below(8)); \
    uint8_t *const changed = &(byte);             \
    *changed ^= bit;                              \
    REFUSED(len, aad_len);                        \
    *changed ^= bit;                              \
  }
  CHECK(slop_aes_gcm_open(k, iv_p, aad_p, aad_len, in, len, tag_p, out) == 1);
  CHECK_OUT(text);
  out = output(len);
  for (int i = 0; i < 16; i++) CHANGED(tag_p[i]);
  CHANGED(iv_p[below(12)]);
  if (len) {
    CHANGED(in[0]);
    CHANGED(in[len - 1]);
    CHANGED(in[below((uint32_t)len)]);
    REFUSED(len - 1, aad_len);
  }
  if (aad_len) {
    CHANGED(aad_p[0]);
    CHANGED(aad_p[aad_len - 1]);
    CHANGED(aad_p[below((uint32_t)aad_len)]);
    REFUSED(len, aad_len - 1);
  }
  REFUSED(((size_t)1 << 36) - 31, aad_len); /* too long: refused before it is read */
  CHECK(untouched(out, out + len) && GUARDS_OK());
}

static void check_crc(const uint8_t *msg, size_t len, const uint8_t *want) {
  uint32_t crc = slop_crc32(0, input(IN, msg, len), len);
  CHECK(memcmp(&crc, want, 4) == 0);
  const uint8_t *p = input(IN, msg, len);
  crc = 0;
  for (size_t n, left = len; left; left -= n, p += n) crc = slop_crc32(crc, p, n = piece(left));
  CHECK(memcmp(&crc, want, 4) == 0);
  calls += 2;
}

static void check_cases(const case_t *c) {
  uint32_t count[OPS] = {0};
  for (; c->op != END; count[c->op]++) {
    const uint8_t *key = c->data, *iv = key + c->key_len, *aad = iv + c->iv_len;
    const uint8_t *in = aad + c->aad_len, *out = in + c->in_len, *tag = out + c->out_len;
    slop_aes_key_t k;
    now = c;
    CHECK(c->op < OPS && c->in_len <= MAX_LEN && c->aad_len <= MAX_LEN && c->key_len <= MAX_LEN);
    if (c->op >= AES && c->op <= GCM)
      slop_aes_init(&k, input(KEY, key, c->key_len), (int)c->key_len * 8);
    if (c->op <= SHA512)
      check_sha((int)c->op - SHA256, in, c->in_len, out, c->out_len);
    else if (c->op <= HMAC512)
      check_hmac((int)c->op - HMAC256, key, c->key_len, in, c->in_len, out, c->out_len);
    else if (c->op == AES)
      check_block(&k, in, out);
    else if (c->op == CTR)
      check_ctr(&k, iv, in, c->in_len, out);
    else if (c->op == GCM)
      check_gcm(&k, c, iv, aad, in, out, tag);
    else
      check_crc(in, c->in_len, out);
    c = (const case_t *)(((uintptr_t)tag + c->tag_len + 7) & ~(uintptr_t)7);
  }
  now = NULL;
  slop_printf("SHA-2 %u, HMAC %u, AES blocks %u, CTR %u, GCM %u, CRC-32 %u cases: ok\n",
              (unsigned)(count[SHA256] + count[SHA384] + count[SHA512]),
              (unsigned)(count[HMAC256] + count[HMAC384] + count[HMAC512]), (unsigned)count[AES],
              (unsigned)count[CTR], (unsigned)count[GCM], (unsigned)count[CRC32]);
  for (int i = 1; i < OPS; i++) CHECK(count[i] > 0);
}

/* ---------------- secrets ---------------- */
/* The same calls with different secrets: keys, texts and right or wrong tags. */
#define TEXT_LEN 203
static struct {
  uint8_t key[200], text[TEXT_LEN], sealed[TEXT_LEN], tag[16], wrong_tag[16], mac[64];
  slop_aes_key_t aes;
} secret;
static const uint8_t public_iv[16] = {1, 2, 3}, public_aad[20] = {4, 5, 6};
static uint8_t result[TEXT_LEN];
static volatile int verdict;

/* noinline: leaves nothing in registers that a function saves on its stack. */
static __attribute__((noinline)) void new_secrets(int variant) {
  uint8_t *p = secret.key;
  for (size_t i = 0; i < sizeof secret.key + TEXT_LEN; i++)
    p[i] = variant == 0 ? 0 : variant == 1 ? 0xff : (uint8_t)below(256);
  slop_aes_init(&secret.aes, secret.key, 256);
  slop_aes_gcm_seal(&secret.aes, public_iv, public_aad, 20, secret.text, TEXT_LEN, secret.sealed,
                    secret.tag);
  slop_hmac_sha512(secret.key, 32, secret.text, TEXT_LEN, secret.mac);
  memcpy(secret.wrong_tag, secret.tag, 16);
  secret.wrong_tag[variant * 5 % 16] ^= (uint8_t)(variant + 1); /* bytes 0, 5, 10, 15 ... */
}

#define OP(name, call) \
  static void op_##name(void) { call; }
OP(sha256, slop_sha256(secret.text, TEXT_LEN, result))
OP(sha384, slop_sha384(secret.text, TEXT_LEN, result))
OP(sha512, slop_sha512(secret.text, TEXT_LEN, result))
OP(hmac_sha256, slop_hmac_sha256(secret.key, 32, secret.text, TEXT_LEN, result))
OP(hmac_sha384, slop_hmac_sha384(secret.key, 32, secret.text, TEXT_LEN, result))
OP(hmac_long_key, slop_hmac_sha512(secret.key, 200, secret.text, TEXT_LEN, result))
OP(aes_init_128, slop_aes_init(&secret.aes, secret.key, 128))
OP(aes_init_192, slop_aes_init(&secret.aes, secret.key, 192))
OP(aes_init_256, slop_aes_init(&secret.aes, secret.key, 256))
OP(encrypt_block, slop_aes_encrypt_block(&secret.aes, secret.text, result))
OP(decrypt_block, slop_aes_decrypt_block(&secret.aes, secret.text, result))
OP(ctr, slop_aes_ctr(&secret.aes, public_iv, secret.text, result, TEXT_LEN))
OP(ctr_unaligned, slop_aes_ctr(&secret.aes, public_iv, secret.text + 1, result, TEXT_LEN - 1))
OP(gcm_seal, slop_aes_gcm_seal(&secret.aes, public_iv, public_aad, 20, secret.text, TEXT_LEN,
                               result, secret.tag))
OP(gcm_open, verdict = slop_aes_gcm_open(&secret.aes, public_iv, public_aad, 20, secret.sealed,
                                         TEXT_LEN, secret.tag, result))
OP(gcm_refuse, verdict = slop_aes_gcm_open(&secret.aes, public_iv, public_aad, 20, secret.sealed,
                                           TEXT_LEN, secret.wrong_tag, result))
OP(equal, verdict = slop_equal(secret.tag, secret.wrong_tag, 16))
OP(crc32, verdict = (int)slop_crc32(0, secret.text, TEXT_LEN))
#undef OP

static const struct {
  const char *name;
  void (*run)(void);
} ops[] = {
#define OP(name) {#name, op_##name}
    OP(sha256),        OP(sha384),        OP(sha512),       OP(hmac_sha256),   OP(hmac_sha384),
    OP(hmac_long_key), OP(aes_init_128),  OP(aes_init_192), OP(aes_init_256),  OP(encrypt_block),
    OP(decrypt_block), OP(ctr),           OP(ctr_unaligned), OP(gcm_seal),     OP(gcm_open),
    OP(gcm_refuse),    OP(equal),         OP(crc32)};
#define OP_COUNT (int)(sizeof ops / sizeof *ops)

/* Runs an operation on a stack full of one value and copies what it leaves
 * there. */
#define STACK 512 /* words */
static uint64_t left[STACK];
static __attribute__((noinline)) void run_on_painted_stack(void (*run)(void)) {
  volatile uint64_t *sp;
  __asm__ volatile("mv %0, sp" : "=r"(sp));
  for (int i = 1; i <= STACK; i++) sp[-i] = 0xa5a5a5a5a5a5a5a5;
  run();
  for (int i = 1; i <= STACK; i++) left[i - 1] = sp[-i];
}

static void check_stack(void) {
  static uint64_t first[OP_COUNT][STACK];
  static volatile int variant; /* not in a register, which run() could save */
  for (variant = 0; variant < 8; variant++) {
    new_secrets(variant);
    for (int i = 0; i < OP_COUNT; i++) {
      run_on_painted_stack(ops[i].run);
      if (variant == 0) memcpy(first[i], left, sizeof left);
      for (int j = 0; j < STACK; j++)
        if (left[j] != first[i][j]) {
          slop_printf("%s: 0x%lx on the stack, with other secrets 0x%lx, %d words deep\n",
                      ops[i].name, (unsigned long)left[j], (unsigned long)first[i][j], j + 1);
          failed(__LINE__, "secrets left on the stack");
        }
    }
  }
  slop_printf("Nothing about the secrets stays on the stack\n");
}

#ifndef __linux__
/* With the caches off, only the program decides how long it takes. mscratch:
 * tells trace.py which operation runs. */
static void check_time(void) {
  static slop_perf_t first[OP_COUNT];
  for (int variant = 0; variant < 4; variant++) {
    new_secrets(variant);
    for (int i = 0; i < OP_COUNT; i++) {
      slop_perf_t t;
      for (int j = 0; j < 3; j++) { /* twice for the branch predictor */
        const slop_perf_t start = slop_perf_now();
        slop_csr_write(mscratch, i + 1);
        ops[i].run();
        slop_csr_write(mscratch, 0);
        t = slop_perf_since(start);
      }
      if (variant == 0) first[i] = t;
      if (t.cycles != first[i].cycles || t.instret != first[i].instret) {
        slop_printf("%s: %lu cycles, %lu instructions; with other secrets %lu and %lu\n",
                    ops[i].name, (unsigned long)t.cycles, (unsigned long)t.instret,
                    (unsigned long)first[i].cycles, (unsigned long)first[i].instret);
        failed(__LINE__, "the time depends on the secrets");
      }
    }
  }
  slop_printf("Each function takes the same time with all secrets\n");
}
#endif

#ifdef __linux__
/* A wrong key size and a text above GCM's limit stop the program. */
static void check_stops(void) {
  for (int i = 0; i < 2; i++) {
    int status;
    if (fork() == 0) {
      if (i == 0)
        slop_aes_init(&secret.aes, secret.key, 512);
      else
        slop_aes_gcm_seal(&secret.aes, public_iv, NULL, 0, result, ((size_t)1 << 36) - 31, result,
                          secret.tag);
      _exit(0);
    }
    CHECK(wait(&status) > 0 && WIFSIGNALED(status) && WTERMSIG(status) == SIGTRAP);
  }
}

int main(int argc, char **argv) {
  FILE *f = argc == 2 ? fopen(argv[1], "rb") : NULL;
  if (!f) {
    printf("usage: crypto_lib_test cases.bin\n");
    return 2;
  }
  fseek(f, 0, SEEK_END);
  const size_t size = (size_t)ftell(f);
  case_t *cases = (case_t *)malloc(size);
  rewind(f);
  CHECK(fread(cases, 1, size, f) == size);
  check_stops();
#else
int main(void) {
  const case_t *cases = (const case_t *)CASES;
  if (cases->op == END) {
    check_time();
    return 0;
  }
#endif
  check_cases(cases);
#ifdef __OPTIMIZE__
  const int registers = 1;
#else
  const int registers = 0; /* every variable is on the stack */
#endif
  if (registers) check_stack();
  slop_printf("crypto_lib PASS (%u calls)\n", (unsigned)calls);
  return 0;
}
