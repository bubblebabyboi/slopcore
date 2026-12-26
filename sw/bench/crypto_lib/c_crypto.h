/* slop_crypto.h in plain C: the same functions, named c_..., without the
 * instructions. The library compiled with this is what it is compared with.
 * AES uses the usual tables: 4 KiB for a round and the S-box. Only a
 * yardstick: the time that lookups take can give a key away. */
#ifndef C_CRYPTO_H
#define C_CRYPTO_H

#include <stdint.h>

#define PLAIN static inline __attribute__((always_inline))

extern uint32_t c_round_table[4][256];
extern uint8_t c_sbox[256];

/* Byte n of the column that starts in the lower half of x. */
#define BYTE(x, n) ((x) >> 8 * (n) & 0xff)

PLAIN uint32_t c_round_column(uint64_t r0, uint64_t r1, uint64_t r2, uint64_t r3) {
  return c_round_table[0][BYTE(r0, 0)] ^ c_round_table[1][BYTE(r1, 1)] ^
         c_round_table[2][BYTE(r2, 2)] ^ c_round_table[3][BYTE(r3, 3)];
}
PLAIN uint32_t c_last_column(uint64_t r0, uint64_t r1, uint64_t r2, uint64_t r3) {
  return c_sbox[BYTE(r0, 0)] | (uint32_t)c_sbox[BYTE(r1, 1)] << 8 |
         (uint32_t)c_sbox[BYTE(r2, 2)] << 16 | (uint32_t)c_sbox[BYTE(r3, 3)] << 24;
}
/* Each row of the result comes from one column further to the right. */
PLAIN uint64_t c_aes64esm(uint64_t a, uint64_t b) {
  return c_round_column(a, a >> 32, b, b >> 32) |
         (uint64_t)c_round_column(a >> 32, b, b >> 32, a) << 32;
}
PLAIN uint64_t c_aes64es(uint64_t a, uint64_t b) {
  return c_last_column(a, a >> 32, b, b >> 32) |
         (uint64_t)c_last_column(a >> 32, b, b >> 32, a) << 32;
}
PLAIN uint64_t c_aes64ks1i(uint64_t key, unsigned round) {
  static const uint8_t rcon[11] = {1, 2, 4, 8, 16, 32, 64, 128, 0x1b, 0x36, 0};
  const uint64_t w = key >> 32;
  const uint32_t s = c_last_column(w, w, w, w);
  const uint32_t t = (round < 10 ? s >> 8 | s << 24 : s) ^ rcon[round];
  return (uint64_t)t << 32 | t;
}
PLAIN uint64_t c_aes64ks2(uint64_t a, uint64_t b) {
  const uint32_t w = (uint32_t)(a >> 32 ^ b);
  return (uint64_t)(w ^ (uint32_t)(b >> 32)) << 32 | w;
}
/* Decryption of blocks is not measured. */
#define c_aes64dsm(a, b) ((a) ^ (b))
#define c_aes64ds(a, b) ((a) ^ (b))
#define c_aes64im(key) (key)

PLAIN uint32_t c_ror32(uint32_t x, int n) { return x >> n | x << (32 - n); }
PLAIN uint64_t c_ror64(uint64_t x, int n) { return x >> n | x << (64 - n); }
PLAIN uint32_t c_sha256sig0(uint32_t x) { return c_ror32(x, 7) ^ c_ror32(x, 18) ^ x >> 3; }
PLAIN uint32_t c_sha256sig1(uint32_t x) { return c_ror32(x, 17) ^ c_ror32(x, 19) ^ x >> 10; }
PLAIN uint32_t c_sha256sum0(uint32_t x) { return c_ror32(x, 2) ^ c_ror32(x, 13) ^ c_ror32(x, 22); }
PLAIN uint32_t c_sha256sum1(uint32_t x) { return c_ror32(x, 6) ^ c_ror32(x, 11) ^ c_ror32(x, 25); }
PLAIN uint64_t c_sha512sig0(uint64_t x) { return c_ror64(x, 1) ^ c_ror64(x, 8) ^ x >> 7; }
PLAIN uint64_t c_sha512sig1(uint64_t x) { return c_ror64(x, 19) ^ c_ror64(x, 61) ^ x >> 6; }
PLAIN uint64_t c_sha512sum0(uint64_t x) { return c_ror64(x, 28) ^ c_ror64(x, 34) ^ c_ror64(x, 39); }
PLAIN uint64_t c_sha512sum1(uint64_t x) { return c_ror64(x, 14) ^ c_ror64(x, 18) ^ c_ror64(x, 41); }

/* Far too slow for GHASH and CRC-32, which main.c does with tables instead. */
static inline uint64_t c_clmul(uint64_t a, uint64_t b) {
  uint64_t r = 0;
  for (int i = 0; i < 64; i++) r ^= (b >> i & 1) * (a << i);
  return r;
}
static inline uint64_t c_clmulh(uint64_t a, uint64_t b) {
  uint64_t r = 0;
  for (int i = 1; i < 64; i++) r ^= (b >> i & 1) * (a >> (64 - i));
  return r;
}
static inline uint64_t c_brev8(uint64_t x) {
  uint64_t r = 0;
  for (int i = 0; i < 64; i++) r |= (x >> i & 1) << (i ^ 7);
  return r;
}

#endif
