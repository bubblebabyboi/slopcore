/* Speed of slop_crypto_lib.h against the same work in plain C (c_crypto.h).
 * Each function on 64 B, 1 KiB and 8 or 64 KiB, aligned and in the caches as
 * far as it fits. Run by the performance harness: README.md. */
#include "c_crypto.h"
#include "c_crypto_lib.h"
#include "slop.h"
#include "slop_crypto_lib.h"

#ifndef BENCH_ITERATIONS
#define BENCH_ITERATIONS 4
#endif

uint32_t c_round_table[4][256];
uint8_t c_sbox[256];
static uint32_t crc_table[8][256];

static void make_tables(void) {
  uint8_t p = 1, q = 1; /* p runs through the powers of 3, q through their inverses */
  do {
    p = (uint8_t)(p ^ p << 1 ^ (p >> 7) * 0x1b);
    q ^= (uint8_t)(q << 1);
    q ^= (uint8_t)(q << 2);
    q ^= (uint8_t)(q << 4);
    q ^= (uint8_t)((q >> 7) * 9);
    const unsigned x = q ^ q << 1 ^ q << 2 ^ q << 3 ^ q << 4;
    c_sbox[p] = (uint8_t)(x ^ x >> 8 ^ 0x63);
  } while (p != 1);
  c_sbox[0] = 0x63;
  for (int i = 0; i < 256; i++) {
    const uint32_t s = c_sbox[i], s2 = (s << 1 ^ (s >> 7) * 0x1b) & 0xff;
    const uint32_t column = s2 | s << 8 | s << 16 | (s2 ^ s) << 24;
    c_round_table[0][i] = column;
    for (int row = 1; row < 4; row++) c_round_table[row][i] = c_ror32(column, 32 - 8 * row);
    uint32_t crc = (uint32_t)i;
    for (int bit = 0; bit < 8; bit++) crc = crc >> 1 ^ (crc & 1) * 0xedb88320;
    crc_table[0][i] = crc;
  }
  for (int i = 0; i < 256; i++)
    for (int n = 1; n < 8; n++) {
      const uint32_t before = crc_table[n - 1][i];
      crc_table[n][i] = before >> 8 ^ crc_table[0][before & 0xff];
    }
}

/* CRC-32 with tables, 8 bytes at a time. */
static uint32_t c_crc32_tables(const uint64_t *data, size_t len) {
  uint32_t crc = ~0u;
  for (; len; len -= 8) {
    const uint64_t x = *data++ ^ crc;
    crc = 0;
#pragma GCC unroll 8
    for (int i = 0; i < 8; i++) crc ^= crc_table[7 - i][x >> 8 * i & 0xff];
  }
  return ~crc;
}

/* GCM with the usual tables for GHASH: 4 bits of the hash at a time, in the
 * standard's bit order (x^0 is the top bit). */
typedef unsigned __int128 u128;
static u128 h_table[16];
static uint64_t reduce_table[16];

static u128 times_x(u128 a) { return a >> 1 ^ (u128)((a & 1) * 0xe100000000000000) << 64; }
static u128 load_be(const uint64_t *p) {
  return (u128)__builtin_bswap64(p[0]) << 64 | __builtin_bswap64(p[1]);
}

static void c_gcm_init(const c_aes_key_t *k) {
  uint64_t h[2] = {0, 0};
  c_aes_encrypt_block(k, (uint8_t *)h, (uint8_t *)h);
  h_table[8] = load_be(h);
  for (int i = 4; i > 0; i /= 2) h_table[i] = times_x(h_table[2 * i]);
  for (int i = 3; i < 16; i++) h_table[i] = h_table[i & -i] ^ h_table[i & (i - 1)];
  for (unsigned i = 0; i < 16; i++) {
    u128 r = i;
    for (int bit = 0; bit < 4; bit++) r = times_x(r);
    reduce_table[i] = (uint64_t)(r >> 64);
  }
}
static u128 ghash_mul(u128 y) {
  u128 z = 0;
  for (int i = 0; i < 128; i += 4)
    z = z >> 4 ^ (u128)reduce_table[z & 15] << 64 ^ h_table[y >> i & 15];
  return z;
}
static void c_gcm_seal_tables(const c_aes_key_t *k, const uint8_t iv[12], const uint64_t *in,
                              size_t len, uint64_t *out, uint64_t tag[2]) {
  uint64_t counter[2] = {0, 0};
  u128 y = 0;
  memcpy(counter, iv, 12);
  ((uint8_t *)counter)[15] = 2;
  c_aes_ctr(k, (uint8_t *)counter, in, out, len);
  for (size_t i = 0; i < len; i += 16) y = ghash_mul(y ^ load_be(out + i / 8));
  y = ghash_mul(y ^ 8 * len);
  ((uint8_t *)counter)[15] = 1;
  c_aes_encrypt_block(k, (uint8_t *)counter, (uint8_t *)tag);
  tag[0] ^= __builtin_bswap64((uint64_t)(y >> 64));
  tag[1] ^= __builtin_bswap64((uint64_t)y);
}

#define MAX_LEN CRYPTO_LAST_BYTES
static uint64_t in[MAX_LEN / 8], out[MAX_LEN / 8 + 2], c_out[MAX_LEN / 8 + 2];
static const uint8_t key[32] = {1, 2, 3, 4, 5}, iv[16] = {6, 7, 8};
static slop_aes_key_t k128, k256;
static c_aes_key_t c128, c256;

/* One function, for each length: the plain C, then the library. */
#define MEASURE(id, call)                                      \
  {                                                            \
    call; /* warm up */                                        \
    slop_perf_begin_id(id);                                    \
    for (int run = 0; run < BENCH_ITERATIONS; run++) call;     \
    slop_perf_end_id(id);                                      \
  }
#define COMPARE(number, plain, library)                                  \
  for (unsigned size = 0; size < 3; size++) {                            \
    static const uint32_t lens[3] = {64, 1024, MAX_LEN};                 \
    const size_t len = lens[size];                                       \
    memset(out, 0, sizeof out);                                          \
    memset(c_out, 0, sizeof c_out);                                      \
    MEASURE(6 * (number) + 2 * size, plain)                              \
    MEASURE(6 * (number) + 2 * size + 1, library)                        \
    SLOP_CHECK(memcmp(out, c_out, sizeof out) == 0);                     \
  }

int main(void) {
  uint8_t *const o = (uint8_t *)out, *const c = (uint8_t *)c_out;
  uint64_t *const tag = out + MAX_LEN / 8, *const c_tag = c_out + MAX_LEN / 8;
  for (int i = 0; i < MAX_LEN / 8; i++) in[i] = (uint64_t)(i + 1) * 0x9e3779b97f4a7c15;
  make_tables();
  slop_aes_init(&k128, key, 128);
  slop_aes_init(&k256, key, 256);
  c_aes_init(&c128, key, 128);
  c_aes_init(&c256, key, 256);

  COMPARE(0, c_sha256(in, len, c), slop_sha256(in, len, o))
  COMPARE(1, c_sha512(in, len, c), slop_sha512(in, len, o))
  COMPARE(2, c_hmac_sha256(key, 32, in, len, c), slop_hmac_sha256(key, 32, in, len, o))
  COMPARE(3, c_aes_ctr(&c128, iv, in, c, len), slop_aes_ctr(&k128, iv, in, o, len))
  COMPARE(4, c_aes_ctr(&c256, iv, in, c, len), slop_aes_ctr(&k256, iv, in, o, len))
  c_gcm_init(&c128);
  COMPARE(5, c_gcm_seal_tables(&c128, iv, in, len, c_out, c_tag),
          slop_aes_gcm_seal(&k128, iv, NULL, 0, in, len, o, (uint8_t *)tag))
  c_gcm_init(&c256);
  COMPARE(6, c_gcm_seal_tables(&c256, iv, in, len, c_out, c_tag),
          slop_aes_gcm_seal(&k256, iv, NULL, 0, in, len, o, (uint8_t *)tag))
  COMPARE(7, *c_out = c_crc32_tables(in, len), *out = slop_crc32(0, in, len))
#if MAX_LEN == 65536
  slop_printf("CRYPTO_LIB bytes=64,1024,%u calls=%u\n", (unsigned)MAX_LEN, (unsigned)BENCH_ITERATIONS);
#endif
  slop_printf("CRYPTO_LIB CHECK OK: plain C and the library agree\n");
  return 0;
}
