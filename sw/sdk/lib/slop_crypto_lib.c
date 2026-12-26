/* SHA-2, HMAC, AES (blocks, CTR, GCM) and CRC-32: see slop_crypto_lib.h.
 * Needs only slop_crypto.h, memcpy and memset.
 *
 * What makes it fast on this core: it issues two instructions per cycle, at
 * most one of them a crypto instruction, load or store, and a crypto result
 * may take a few cycles to arrive. So the loops work on several independent
 * values at a time and keep the simple XORs between the crypto
 * instructions. */

/* sdk.mk builds this file with every program, also for a -march without the
 * instructions. Then it is empty, and slop_crypto_lib.h says what to add. */
#if defined(__riscv_zkne) && defined(__riscv_zknd) && defined(__riscv_zknh) && \
    defined(__riscv_zbkb) && (defined(__riscv_zbc) || defined(__riscv_zbkc))
#include "slop_crypto_lib.h"

#include "slop_crypto.h"

/* The core fetches 8 aligned bytes per cycle: two 4-byte instructions, if no
 * compressed one shifts them. Without them AES and SHA-2 are up to a fifth
 * faster. */
__asm__(".option norvc");
#define HOT static __attribute__((noinline, aligned(8)))
/* No vector instructions, so that the library also works in trap handlers and
 * leaves nothing in vector registers. Plain memcpy and memset, because the
 * __builtin_ ones would become vector code with the SDK's options. */
#pragma GCC optimize("no-tree-vectorize")
void *memcpy(void *, const void *, size_t);
void *memset(void *, int, size_t);
#define INLINE static inline __attribute__((always_inline))
/* For code that is already in the best order for the core. */
#define IN_ORDER __attribute__((optimize("no-schedule-insns", "no-schedule-insns2")))

/* ---------------- memory ---------------- */
/* Misaligned loads trap (or are slow, on Linux). For the packed type the
 * compiler uses byte accesses. The asm hides that both ways use the same
 * address, or GCC would load bytes in both. */
typedef uint64_t __attribute__((may_alias)) word_t;
typedef struct __attribute__((packed, may_alias)) {
  uint64_t v;
} bytes8_t;

INLINE int is_aligned(const void *p) { return ((uintptr_t)p & 7) == 0; }
INLINE uint64_t load64(const uint8_t *p) {
  if (is_aligned(p)) return *(const word_t *)p;
  __asm__("" : "+r"(p));
  return ((const bytes8_t *)p)->v;
}
INLINE void store64(uint8_t *p, uint64_t v) {
  if (is_aligned(p)) {
    *(word_t *)p = v;
  } else {
    __asm__("" : "+r"(p));
    ((bytes8_t *)p)->v = v;
  }
}
INLINE uint64_t bswap64(uint64_t x) { return __builtin_bswap64(x); }

void slop_wipe(void *p, size_t len) {
  memset(p, 0, len);
  __asm__ volatile("" : : "r"(p) : "memory"); /* "reads" the zeros */
}

/* Functions leave parts of the message, the state or the hash in their stack
 * frames, where the compiler ran out of registers. This function's frame is
 * in the same place as that of a function called just before, and larger. */
static __attribute__((noinline)) void wipe_stack(void) {
  uint64_t frame[64];
  for (uint64_t *p = frame; p != frame + 64; p += 8) {
    p[0] = p[1] = p[2] = p[3] = p[4] = p[5] = p[6] = p[7] = 0;
    __asm__ volatile("" : : "r"(p) : "memory");
  }
}

int slop_equal(const void *a, const void *b, size_t len) {
  const uint8_t *x = (const uint8_t *)a, *y = (const uint8_t *)b;
  uint32_t diff = 0;
  for (size_t i = 0; i < len; i++) {
    diff |= x[i] ^ y[i];
    __asm__("" : "+r"(diff)); /* no early exit */
  }
  return diff == 0;
}

/* ---------------- SHA-2 ---------------- */
/* SHA-512's constants. SHA-256 uses the upper halves of the first 64. */
static const uint64_t kRound[80] = {
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
    0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
    0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
    0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
    0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
    0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
    0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
    0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
    0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
    0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
    0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817};

/* One round. The next one gets its variables in another order, which saves
 * moving them. x and y: a ^ b of this round is b ^ c of the next. */
#define SHA_ROUND(S0, S1, a, b, c, d, e, f, g, h, k, w) \
  h += S1(e) + (g ^ (e & (f ^ g))) + (k) + (w);         \
  d += h;                                               \
  x = a ^ b;                                            \
  h += S0(a) + (b ^ (x & y));                           \
  y = x
#define SHA_8_ROUNDS(S0, S1, K, i, w0, w1, w2, w3, w4, w5, w6, w7) \
  SHA_ROUND(S0, S1, a, b, c, d, e, f, g, h, K(i), w0);             \
  SHA_ROUND(S0, S1, h, a, b, c, d, e, f, g, K(i + 1), w1);         \
  SHA_ROUND(S0, S1, g, h, a, b, c, d, e, f, K(i + 2), w2);         \
  SHA_ROUND(S0, S1, f, g, h, a, b, c, d, e, K(i + 3), w3);         \
  SHA_ROUND(S0, S1, e, f, g, h, a, b, c, d, K(i + 4), w4);         \
  SHA_ROUND(S0, S1, d, e, f, g, h, a, b, c, K(i + 5), w5);         \
  SHA_ROUND(S0, S1, c, d, e, f, g, h, a, b, K(i + 6), w6);         \
  SHA_ROUND(S0, S1, b, c, d, e, f, g, h, a, K(i + 7), w7)

/* Hashes n > 0 blocks into state. LOAD sets w0 to w15 from the block at p,
 * which is aligned. K(i) is constant i of the current 16. */
#define SHA_BLOCKS(name, word, rounds, S0, S1, s0, s1, K, LOAD)                              \
  HOT void name(uint64_t state[8], const word_t *p, size_t n) {                              \
    word a = (word)state[0], b = (word)state[1], c = (word)state[2], d = (word)state[3];     \
    word e = (word)state[4], f = (word)state[5], g = (word)state[6], h = (word)state[7];     \
    do {                                                                                     \
      word w0, w1, w2, w3, w4, w5, w6, w7, w8, w9, w10, w11, w12, w13, w14, w15;             \
      word x, y = b ^ c;                                                                     \
      const uint64_t *k = kRound;                                                            \
      __asm__("" : "+r"(k)); /* or GCC builds the first 16 constants from immediates */      \
      LOAD                                                                                   \
      for (;;) {                                                                             \
        SHA_8_ROUNDS(S0, S1, K, 0, w0, w1, w2, w3, w4, w5, w6, w7);                          \
        SHA_8_ROUNDS(S0, S1, K, 8, w8, w9, w10, w11, w12, w13, w14, w15);                    \
        if (k == kRound + (rounds) - 16) break;                                              \
        k += 16;                                                                             \
        w0 += s0(w1) + w9 + s1(w14), w1 += s0(w2) + w10 + s1(w15);                           \
        w2 += s0(w3) + w11 + s1(w0), w3 += s0(w4) + w12 + s1(w1);                            \
        w4 += s0(w5) + w13 + s1(w2), w5 += s0(w6) + w14 + s1(w3);                            \
        w6 += s0(w7) + w15 + s1(w4), w7 += s0(w8) + w0 + s1(w5);                             \
        w8 += s0(w9) + w1 + s1(w6), w9 += s0(w10) + w2 + s1(w7);                             \
        w10 += s0(w11) + w3 + s1(w8), w11 += s0(w12) + w4 + s1(w9);                          \
        w12 += s0(w13) + w5 + s1(w10), w13 += s0(w14) + w6 + s1(w11);                        \
        w14 += s0(w15) + w7 + s1(w12), w15 += s0(w0) + w8 + s1(w13);                         \
      }                                                                                      \
      state[0] = a += (word)state[0], state[1] = b += (word)state[1];                        \
      state[2] = c += (word)state[2], state[3] = d += (word)state[3];                        \
      state[4] = e += (word)state[4], state[5] = f += (word)state[5];                        \
      state[6] = g += (word)state[6], state[7] = h += (word)state[7];                        \
      p += 2 * sizeof(word);                                                                 \
    } while (--n);                                                                           \
  }

#define WORD(i) bswap64(p[i])
#define LOAD_256(i, first, second)       \
  {                                      \
    const uint64_t two = WORD(i);        \
    first = (uint32_t)(two >> 32);       \
    second = (uint32_t)two;              \
  }
#define LOAD_SHA256                                                             \
  LOAD_256(0, w0, w1) LOAD_256(1, w2, w3) LOAD_256(2, w4, w5) LOAD_256(3, w6, w7) \
  LOAD_256(4, w8, w9) LOAD_256(5, w10, w11) LOAD_256(6, w12, w13) LOAD_256(7, w14, w15)
#define LOAD_SHA512                                               \
  w0 = WORD(0), w1 = WORD(1), w2 = WORD(2), w3 = WORD(3);         \
  w4 = WORD(4), w5 = WORD(5), w6 = WORD(6), w7 = WORD(7);         \
  w8 = WORD(8), w9 = WORD(9), w10 = WORD(10), w11 = WORD(11);     \
  w12 = WORD(12), w13 = WORD(13), w14 = WORD(14), w15 = WORD(15);
#define K_SHA256(i) (uint32_t)(k[i] >> 32)
#define K_SHA512(i) k[i]

SHA_BLOCKS(sha256_blocks, uint32_t, 64, slop_sha256sum0, slop_sha256sum1, slop_sha256sig0,
           slop_sha256sig1, K_SHA256, LOAD_SHA256)
SHA_BLOCKS(sha512_blocks, uint64_t, 80, slop_sha512sum0, slop_sha512sum1, slop_sha512sig0,
           slop_sha512sig1, K_SHA512, LOAD_SHA512)

static size_t sha2_block_size(const slop_sha2_t *s) {
  return s->digest_size == SLOP_SHA256_SIZE ? 64 : 128;
}

/* A misaligned message takes the way through s->buf, which is free here. */
static void sha2_blocks(slop_sha2_t *s, const uint8_t *p, size_t n) {
  void (*const blocks)(uint64_t *, const word_t *, size_t) =
      s->digest_size == SLOP_SHA256_SIZE ? sha256_blocks : sha512_blocks;
  const size_t size = sha2_block_size(s);
  if (is_aligned(p)) {
    blocks(s->h, (const word_t *)p, n);
  } else {
    for (; n; n--, p += size) blocks(s->h, (const word_t *)memcpy(s->buf, p, size), 1);
  }
  wipe_stack();
}

static void sha2_init(slop_sha2_t *s, const uint64_t h[8], uint32_t digest_size) {
  memcpy(s->h, h, sizeof s->h);
  s->len = 0;
  s->digest_size = digest_size;
}
void slop_sha256_init(slop_sha2_t *s) {
  static const uint64_t h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
  sha2_init(s, h, SLOP_SHA256_SIZE);
}
void slop_sha384_init(slop_sha2_t *s) {
  static const uint64_t h[8] = {0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17,
                                0x152fecd8f70e5939, 0x67332667ffc00b31, 0x8eb44a8768581511,
                                0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4};
  sha2_init(s, h, SLOP_SHA384_SIZE);
}
void slop_sha512_init(slop_sha2_t *s) {
  static const uint64_t h[8] = {0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b,
                                0xa54ff53a5f1d36f1, 0x510e527fade682d1, 0x9b05688c2b3e6c1f,
                                0x1f83d9abfb41bd6b, 0x5be0cd19137e2179};
  sha2_init(s, h, SLOP_SHA512_SIZE);
}

void slop_sha2_update(slop_sha2_t *s, const void *data, size_t len) {
  const uint8_t *p = (const uint8_t *)data;
  const size_t size = sha2_block_size(s), used = s->len % size;
  if (len == 0) return;
  s->len += len;
  if (used) {
    const size_t n = len < size - used ? len : size - used;
    memcpy(s->buf + used, p, n);
    if (used + n < size) return;
    sha2_blocks(s, s->buf, 1);
    p += n;
    len -= n;
  }
  if (len >= size) sha2_blocks(s, p, len / size);
  memcpy(s->buf, p + len / size * size, len % size);
}

void slop_sha2_final(slop_sha2_t *s, uint8_t *digest) {
  const size_t size = sha2_block_size(s);
  size_t used = s->len % size;
  s->buf[used++] = 0x80;
  for (; used % 8; used++) s->buf[used] = 0;
  if (used > size - size / 8) { /* no room for the length */
    memset(s->buf + used, 0, size - used);
    sha2_blocks(s, s->buf, 1);
    used = 0;
  }
  /* The length in bits. SHA-512's has 128 bits, of which 64 are enough. */
  memset(s->buf + used, 0, size - 8 - used);
  store64(s->buf + size - 8, bswap64(s->len << 3));
  sha2_blocks(s, s->buf, 1);
  for (int i = 0; i < 4 && size == 64; i++) s->h[i] = s->h[2 * i] << 32 | s->h[2 * i + 1];
  for (int i = 0; i < 8; i++) s->h[i] = bswap64(s->h[i]);
  memcpy(digest, s->h, s->digest_size);
  slop_wipe(s, sizeof *s);
}

#define SHA_ONE_CALL(name, size)                               \
  void name(const void *msg, size_t len, uint8_t digest[size]) { \
    slop_sha2_t s;                                             \
    name##_init(&s);                                           \
    slop_sha2_update(&s, msg, len);                            \
    slop_sha2_final(&s, digest);                               \
  }
SHA_ONE_CALL(slop_sha256, SLOP_SHA256_SIZE)
SHA_ONE_CALL(slop_sha384, SLOP_SHA384_SIZE)
SHA_ONE_CALL(slop_sha512, SLOP_SHA512_SIZE)

/* ---------------- HMAC ---------------- */
/* h->inner: just initialised, tells which SHA-2 it is. */
static void hmac_init(slop_hmac_t *h, const void *key, size_t key_len) {
  const size_t size = sha2_block_size(&h->inner);
  uint64_t block[16];
  memset(block, 0, sizeof block);
  memcpy(&h->outer, &h->inner, sizeof h->inner);
  if (key_len > size) {
    slop_sha2_update(&h->outer, key, key_len);
    slop_sha2_final(&h->outer, (uint8_t *)block);
    memcpy(&h->outer, &h->inner, sizeof h->inner);
  } else if (key_len) {
    memcpy(block, key, key_len);
  }
  for (size_t i = 0; i < size / 8; i++) block[i] ^= 0x3636363636363636;
  slop_sha2_update(&h->inner, block, size);
  for (size_t i = 0; i < size / 8; i++) block[i] ^= 0x3636363636363636 ^ 0x5c5c5c5c5c5c5c5c;
  slop_sha2_update(&h->outer, block, size);
  slop_wipe(block, sizeof block);
}

void slop_hmac_update(slop_hmac_t *h, const void *data, size_t len) {
  slop_sha2_update(&h->inner, data, len);
}

void slop_hmac_final(slop_hmac_t *h, uint8_t *mac) {
  uint64_t digest[SLOP_SHA512_SIZE / 8];
  const size_t size = h->inner.digest_size;
  slop_sha2_final(&h->inner, (uint8_t *)digest);
  slop_sha2_update(&h->outer, digest, size);
  slop_sha2_final(&h->outer, mac);
  slop_wipe(digest, sizeof digest);
}

#define HMAC(sha, size)                                                                 \
  void slop_hmac_##sha##_init(slop_hmac_t *h, const void *key, size_t key_len) {        \
    slop_##sha##_init(&h->inner);                                                       \
    hmac_init(h, key, key_len);                                                         \
  }                                                                                     \
  void slop_hmac_##sha(const void *key, size_t key_len, const void *msg, size_t len,    \
                       uint8_t mac[size]) {                                             \
    slop_hmac_t h;                                                                      \
    slop_hmac_##sha##_init(&h, key, key_len);                                           \
    slop_hmac_update(&h, msg, len);                                                     \
    slop_hmac_final(&h, mac);                                                           \
  }
HMAC(sha256, SLOP_SHA256_SIZE)
HMAC(sha384, SLOP_SHA384_SIZE)
HMAC(sha512, SLOP_SHA512_SIZE)

/* ---------------- AES ---------------- */
/* 16 bytes, the first 8 in the lower half. Unlike a struct, the compiler
 * passes it on without a copy on the stack. */
__extension__ typedef unsigned __int128 block_t;

INLINE block_t block(uint64_t lo, uint64_t hi) { return (block_t)hi << 64 | lo; }
INLINE uint64_t low(block_t b) { return (uint64_t)b; }
INLINE uint64_t high(block_t b) { return (uint64_t)(b >> 64); }
INLINE block_t load_block(const uint8_t *p) { return block(load64(p), load64(p + 8)); }
INLINE void store_block(uint8_t *p, block_t b) {
  store64(p, low(b));
  store64(p + 8, high(b));
}

INLINE block_t aes_encrypt(const slop_aes_key_t *k, block_t b) {
  const uint64_t *rk = k->round_key, *last = rk + 2 * k->rounds;
  uint64_t lo = low(b) ^ rk[0], hi = high(b) ^ rk[1];
  for (rk += 2; rk != last; rk += 2) {
    const uint64_t t = slop_aes64esm(lo, hi) ^ rk[0];
    hi = slop_aes64esm(hi, lo) ^ rk[1];
    lo = t;
  }
  return block(slop_aes64es(lo, hi) ^ rk[0], slop_aes64es(hi, lo) ^ rk[1]);
}

void slop_aes_encrypt_block(const slop_aes_key_t *k, const uint8_t in[16], uint8_t out[16]) {
  store_block(out, aes_encrypt(k, load_block(in)));
}

void slop_aes_decrypt_block(const slop_aes_key_t *k, const uint8_t in[16], uint8_t out[16]) {
  const uint64_t *rk = k->round_key + 2 * k->rounds;
  const block_t b = load_block(in);
  uint64_t lo = low(b) ^ rk[0], hi = high(b) ^ rk[1];
  for (rk -= 2; rk != k->round_key; rk -= 2) {
    const uint64_t t = slop_aes64dsm(lo, hi) ^ slop_aes64im(rk[0]);
    hi = slop_aes64dsm(hi, lo) ^ slop_aes64im(rk[1]);
    lo = t;
  }
  store_block(out, block(slop_aes64ds(lo, hi) ^ rk[0], slop_aes64ds(hi, lo) ^ rk[1]));
}

/* One round of four blocks, a to d. A round needs the result of the one
 * before; with four blocks, nothing has to wait for it. load0 and load1:
 * loads that fit in at the end, such as the next round key. */
#define FOUR_BLOCKS(op, load0, load1)                  \
  {                                                    \
    const uint64_t k0 = key0, k1 = key1;               \
    uint64_t t0, t1, t2, t3;                           \
    t0 = op(a0, a1), t1 = op(a1, a0), t2 = op(b0, b1); \
    a0 = t0 ^ k0, t3 = op(b1, b0);                     \
    a1 = t1 ^ k1, t0 = op(c0, c1);                     \
    b0 = t2 ^ k0, t1 = op(c1, c0);                     \
    b1 = t3 ^ k1, t2 = op(d0, d1);                     \
    c0 = t0 ^ k0, t3 = op(d1, d0);                     \
    c1 = t1 ^ k1; load0;                               \
    d0 = t2 ^ k0; load1;                               \
    d1 = t3 ^ k1;                                      \
  }

/* A 128-bit number as the 16 bytes of a block, highest first, and back. */
INLINE block_t big_endian(block_t b) { return block(bswap64(high(b)), bswap64(low(b))); }

/* XORs n blocks, aligned, with the encrypted counters from counter on. */
IN_ORDER HOT void ctr_blocks(const slop_aes_key_t *k, block_t counter, const word_t *in,
                             word_t *out, size_t n) {
  while (n) {
    const uint64_t i = low(counter), *rk = k->round_key, *last = rk + 2 * k->rounds;
    if (n < 4 || i > UINT64_MAX - 3) { /* one block, also if the lower half wraps */
      const block_t b = aes_encrypt(k, big_endian(counter));
      out[0] = in[0] ^ low(b);
      out[1] = in[1] ^ high(b);
      counter++, in += 2, out += 2, n--;
      continue;
    }
    uint64_t a0 = bswap64(high(counter)) ^ rk[0], b0 = a0, c0 = a0, d0 = a0;
    uint64_t a1 = bswap64(i) ^ rk[1], b1 = bswap64(i + 1) ^ rk[1];
    uint64_t c1 = bswap64(i + 2) ^ rk[1], d1 = bswap64(i + 3) ^ rk[1];
    uint64_t key0 = rk[2], key1 = rk[3], x0, x1;
    rk += 4;
    FOUR_BLOCKS(slop_aes64esm, key0 = rk[0], key1 = rk[1])
    do {
      FOUR_BLOCKS(slop_aes64esm, key0 = rk[2], key1 = rk[3])
      rk += 4;
      FOUR_BLOCKS(slop_aes64esm, key0 = rk[0], key1 = rk[1])
    } while (rk != last);
    FOUR_BLOCKS(slop_aes64es, x0 = in[0], x1 = in[1])
    a0 ^= x0, x0 = in[2];
    a1 ^= x1, x1 = in[3];
    b0 ^= x0, x0 = in[4];
    b1 ^= x1, x1 = in[5];
    c0 ^= x0, x0 = in[6];
    c1 ^= x1, x1 = in[7];
    d0 ^= x0, out[0] = a0;
    d1 ^= x1, out[1] = a1;
    counter += 4, out[2] = b0;
    in += 8, out[3] = b1;
    n -= 4, out[4] = c0;
    out[5] = c1, out[6] = d0, out[7] = d1;
    out += 8;
  }
}

/* Any length and alignment: what is not a whole aligned block takes the way
 * through a buffer. */
static void aes_ctr(const slop_aes_key_t *k, block_t counter, const uint8_t *in, uint8_t *out,
                    size_t len) {
  uint64_t buf[8];
  if (is_aligned(in) && is_aligned(out)) {
    const size_t n = len / 16;
    ctr_blocks(k, counter, (const word_t *)in, (word_t *)out, n);
    counter += n, in += 16 * n, out += 16 * n, len %= 16;
  }
  if (len) memset(buf, 0, sizeof buf);
  while (len) {
    const size_t n = len < sizeof buf ? len : sizeof buf;
    memcpy(buf, in, n);
    ctr_blocks(k, counter, buf, buf, (n + 15) / 16);
    memcpy(out, buf, n);
    slop_wipe(buf, sizeof buf); /* zeros again for the next */
    counter += 4, in += n, out += n, len -= n;
  }
}

void slop_aes_ctr(const slop_aes_key_t *k, const uint8_t iv[16], const void *in, void *out,
                  size_t len) {
  aes_ctr(k, big_endian(load_block(iv)), (const uint8_t *)in, (uint8_t *)out, len);
}

/* ---------------- GCM ---------------- */
/* GHASH works on polynomials with 128 coefficients of 0 or 1. The standard
 * starts with the top bit of each byte; brev8 turns that around, so that bit
 * i of a block_t belongs to x^i. */
INLINE block_t reverse_bits(block_t b) { return block(slop_brev8(low(b)), slop_brev8(high(b))); }
INLINE block_t clmul128(uint64_t a, uint64_t b) { return block(slop_clmul(a, b), slop_clmulh(a, b)); }

/* A product of two such polynomials in Karatsuba's three parts, which need 6
 * multiply instructions instead of 8. hx: both halves of h, XORed. */
typedef struct {
  block_t lo, mid, hi;
} product_t;

INLINE product_t multiply(block_t a, block_t h, uint64_t hx) {
  const product_t p = {clmul128(low(a), low(h)), clmul128(low(a) ^ high(a), hx),
                       clmul128(high(a), high(h))};
  return p;
}
/* The remainder modulo x^128 + x^7 + x^2 + x + 1: x^128 becomes 0x87, first
 * in the top quarter of the product, then in the quarter below. */
INLINE block_t reduce(product_t p) {
  const block_t mid = p.mid ^ p.lo ^ p.hi, top = clmul128(high(p.hi), 0x87);
  const block_t next = clmul128(low(p.hi) ^ high(mid) ^ high(top), 0x87);
  return p.lo ^ next ^ block(0, low(mid) ^ low(top));
}

/* Continues the hash y with n aligned blocks. Two at a time, because
 * (y + p1) H^2 + p2 H needs only one reduction. */
HOT block_t ghash_blocks(const uint64_t hash_key[4], block_t y, const word_t *p, size_t n) {
  const block_t h = block(hash_key[0], hash_key[1]), h2 = block(hash_key[2], hash_key[3]);
  const uint64_t hx = low(h) ^ high(h), h2x = low(h2) ^ high(h2);
  for (; n >= 2; p += 4, n -= 2) {
    const product_t a = multiply(y ^ reverse_bits(block(p[0], p[1])), h2, h2x);
    const product_t b = multiply(reverse_bits(block(p[2], p[3])), h, hx);
    const product_t sum = {a.lo ^ b.lo, a.mid ^ b.mid, a.hi ^ b.hi};
    y = reduce(sum);
  }
  if (n) y = reduce(multiply(y ^ reverse_bits(block(p[0], p[1])), h, hx));
  return y;
}
/* The same with len bytes, filled up with zeros to whole blocks. */
static block_t ghash(const uint64_t hash_key[4], block_t y, const uint8_t *p, size_t len) {
  uint64_t buf[8];
  if (is_aligned(p)) {
    y = ghash_blocks(hash_key, y, (const word_t *)p, len / 16);
    p += len / 16 * 16, len %= 16;
  }
  while (len) {
    const size_t n = len < sizeof buf ? len : sizeof buf;
    memset(buf, 0, sizeof buf);
    memcpy(buf, p, n);
    y = ghash_blocks(hash_key, y, buf, (n + 15) / 16);
    p += n, len -= n;
  }
  return y;
}

/* Counter 1, which no block of the text uses: the IV and a 32-bit number.
 * That cannot wrap, GCM_MAX is as many blocks as it can count. */
INLINE block_t gcm_counter(const uint8_t iv[12]) {
  const uint64_t last = (uint64_t)iv[8] << 56 | (uint64_t)iv[9] << 48 | (uint64_t)iv[10] << 40 |
                        (uint64_t)iv[11] << 32;
  return block(last | 1, bswap64(load64(iv)));
}
#define GCM_MAX ((UINT64_C(1) << 36) - 32)

/* The tag for the encrypted text at p. The caller has to call wipe_stack(). */
HOT block_t gcm_tag(const slop_aes_key_t *k, block_t counter, const uint8_t *aad, size_t aad_len,
                    const uint8_t *p, size_t len) {
  block_t y = ghash(k->hash_key, ghash(k->hash_key, 0, aad, aad_len), p, len);
  const block_t bits = big_endian(block((uint64_t)len << 3, (uint64_t)aad_len << 3));
  const block_t h = block(k->hash_key[0], k->hash_key[1]);
  y = reduce(multiply(y ^ reverse_bits(bits), h, low(h) ^ high(h)));
  return reverse_bits(y) ^ aes_encrypt(k, big_endian(counter));
}

void slop_aes_gcm_seal(const slop_aes_key_t *k, const uint8_t iv[12], const void *aad,
                       size_t aad_len, const void *in, size_t len, void *out, uint8_t tag[16]) {
  const block_t counter = gcm_counter(iv);
  if (len > GCM_MAX) __builtin_trap();
  aes_ctr(k, counter + 1, (const uint8_t *)in, (uint8_t *)out, len);
  store_block(tag, gcm_tag(k, counter, (const uint8_t *)aad, aad_len, (const uint8_t *)out, len));
  wipe_stack();
}

int slop_aes_gcm_open(const slop_aes_key_t *k, const uint8_t iv[12], const void *aad,
                      size_t aad_len, const void *in, size_t len, const uint8_t tag[16],
                      void *out) {
  const block_t counter = gcm_counter(iv);
  if (len > GCM_MAX) return 0;
  const block_t t = gcm_tag(k, counter, (const uint8_t *)aad, aad_len, (const uint8_t *)in, len);
  const block_t diff = t ^ load_block(tag);
  int wrong = (low(diff) | high(diff)) != 0;
  __asm__("" : "+r"(wrong)); /* one comparison, not two */
  wipe_stack();
  if (wrong) return 0;
  aes_ctr(k, counter + 1, (const uint8_t *)in, (uint8_t *)out, len);
  return 1;
}

/* FIPS 197 section 5.2. The round of slop_aes64ks1i must be a constant, so
 * there is no loop. */
#define KEY_128(i)                                        \
  rk[2] = slop_aes64ks2(slop_aes64ks1i(rk[1], i), rk[0]); \
  rk[3] = slop_aes64ks2(rk[2], rk[1]);                    \
  rk += 2
#define KEY_192(i)                                        \
  rk[3] = slop_aes64ks2(slop_aes64ks1i(rk[2], i), rk[0]); \
  rk[4] = slop_aes64ks2(rk[3], rk[1]);                    \
  rk[5] = slop_aes64ks2(rk[4], rk[2]);                    \
  rk += 3
#define KEY_256(i)                                         \
  rk[4] = slop_aes64ks2(slop_aes64ks1i(rk[3], i), rk[0]);  \
  rk[5] = slop_aes64ks2(rk[4], rk[1]);                     \
  rk[6] = slop_aes64ks2(slop_aes64ks1i(rk[5], 10), rk[2]); \
  rk[7] = slop_aes64ks2(rk[6], rk[3]);                     \
  rk += 4

void slop_aes_init(slop_aes_key_t *k, const void *key, int bits) {
  const uint8_t *p = (const uint8_t *)key;
  uint64_t *rk = k->round_key;
  if (bits != 128 && bits != 192 && bits != 256) __builtin_trap();
  k->rounds = bits / 32 + 6;
  for (int i = 0; i < bits / 64; i++) rk[i] = load64(p + 8 * i);
  if (bits == 128) {
    KEY_128(0); KEY_128(1); KEY_128(2); KEY_128(3); KEY_128(4);
    KEY_128(5); KEY_128(6); KEY_128(7); KEY_128(8); KEY_128(9);
  } else if (bits == 192) {
    KEY_192(0); KEY_192(1); KEY_192(2); KEY_192(3);
    KEY_192(4); KEY_192(5); KEY_192(6); KEY_192(7);
  } else {
    KEY_256(0); KEY_256(1); KEY_256(2); KEY_256(3); KEY_256(4); KEY_256(5); KEY_256(6);
  }
  const block_t h = reverse_bits(aes_encrypt(k, 0));
  const block_t h2 = reduce(multiply(h, h, low(h) ^ high(h)));
  k->hash_key[0] = low(h), k->hash_key[1] = high(h);
  k->hash_key[2] = low(h2), k->hash_key[3] = high(h2);
}

/* ---------------- CRC-32 ---------------- */
/* The polynomial x^32 + x^26 + ... + 1 with x^32 in bit 0, because this CRC
 * takes the lowest bit of each byte first. */
#define CRC_POLY 0x1db710641 /* 0xedb88320 << 1 | 1 */

/* The CRC register after 8 bytes: x is their XOR with the register before.
 * q has the property that q * CRC_POLY equals x in the lower 64 bits; the
 * upper bits are then the remainder. */
INLINE uint64_t crc_8_bytes(uint64_t x) {
  const uint64_t q = slop_clmul(x, 0xb4e5b025f7011641); /* 1 / CRC_POLY modulo 2^64 */
  return slop_clmulh(q, CRC_POLY);
}
INLINE uint64_t crc_1_byte(uint64_t crc, uint8_t byte) {
  return crc_8_bytes((crc ^ byte) << 56) ^ crc >> 8;
}

uint32_t slop_crc32(uint32_t before, const void *data, size_t len) {
  const uint8_t *p = (const uint8_t *)data;
  uint64_t crc = (uint32_t)~before;
  for (; len && !is_aligned(p); len--) crc = crc_1_byte(crc, *p++);
  const word_t *w = (const word_t *)p;
  if (len >= 32) {
    /* a, b: 16 bytes with the same CRC as everything so far. Moving them 16
     * bytes further is a multiplication by x^128: x^191 and x^127 modulo the
     * polynomial, bits reversed. */
    uint64_t a = w[0] ^ crc, b = w[1];
    for (w += 2, len -= 16; len >= 16; w += 2, len -= 16) {
      const uint64_t ka = 0x65673b4600000000, kb = 0x9ba54c6f00000000;
      const uint64_t lo = slop_clmul(a, ka) ^ slop_clmul(b, kb);
      const uint64_t hi = slop_clmulh(a, ka) ^ slop_clmulh(b, kb);
      a = lo ^ w[0];
      b = hi ^ w[1];
    }
    crc = crc_8_bytes(crc_8_bytes(a) ^ b);
  }
  for (; len >= 8; len -= 8) crc = crc_8_bytes(crc ^ *w++);
  for (p = (const uint8_t *)w; len; len--) crc = crc_1_byte(crc, *p++);
  return ~(uint32_t)crc;
}

#endif
