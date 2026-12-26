/* Ready-made SHA-2, HMAC, AES and CRC-32, built on the core's crypto
 * instructions (slop_crypto.h).
 *
 *   slop_sha256(msg, len, digest);
 *
 *   slop_aes_key_t k;
 *   slop_aes_init(&k, key, 256);
 *   slop_aes_gcm_seal(&k, iv, aad, aad_len, text, len, out, tag);
 *   if (!slop_aes_gcm_open(&k, iv, aad, aad_len, out, len, tag, text)) reject();
 *
 * NOT REVIEWED for side channels by anyone independent: do not protect real
 * secrets with it yet. By design no table index, branch or instruction with
 * a variable time depends on a key, a message or a tag. How long a call
 * takes shows the lengths and the alignment of the buffers, and whether
 * slop_aes_gcm_open found the tag right.
 *
 * With sdk.mk there is nothing to add; what a program does not call is not
 * in its image. On Linux, copy slop_crypto.h, slop_crypto_lib.h and
 * slop_crypto_lib.c (sw/sdk/lib) and build with
 * gcc -O2 -march=rv64gc_zkn prog.c slop_crypto_lib.c.
 *
 * For all functions: pointers may be unaligned (multiples of 8 are faster);
 * a pointer that goes with length 0 may be NULL; an output must not overlap
 * an input, except where "in place" is allowed. No memory is allocated and
 * there is no global state. Guide: docs/PROGRAMMING.md section 9. */
#ifndef SLOP_CRYPTO_LIB_H
#define SLOP_CRYPTO_LIB_H

#include <stddef.h>
#include <stdint.h>

#if !defined(__riscv_zkne) || !defined(__riscv_zknd) || !defined(__riscv_zknh) || \
    !defined(__riscv_zbkb) || !(defined(__riscv_zbc) || defined(__riscv_zbkc))
#error "slop_crypto_lib.h: add _zkn to -march, e.g. -march=rv64gc_zkn"
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* ---- SHA-2 (FIPS 180-4) ---- */
#define SLOP_SHA256_SIZE 32 /* bytes of a digest */
#define SLOP_SHA384_SIZE 48
#define SLOP_SHA512_SIZE 64

void slop_sha256(const void *msg, size_t len, uint8_t digest[SLOP_SHA256_SIZE]);
void slop_sha384(const void *msg, size_t len, uint8_t digest[SLOP_SHA384_SIZE]);
void slop_sha512(const void *msg, size_t len, uint8_t digest[SLOP_SHA512_SIZE]);

/* A message in pieces of any size: one of the three init functions, then
 * update as often as needed, then final, which also wipes the struct. */
typedef struct {
  uint64_t h[8];        /* chaining value */
  uint64_t len;         /* bytes so far */
  uint8_t buf[128];     /* the unfinished block */
  uint32_t digest_size; /* which of the three */
} slop_sha2_t;

void slop_sha256_init(slop_sha2_t *s);
void slop_sha384_init(slop_sha2_t *s);
void slop_sha512_init(slop_sha2_t *s);
void slop_sha2_update(slop_sha2_t *s, const void *data, size_t len);
void slop_sha2_final(slop_sha2_t *s, uint8_t *digest);

/* ---- HMAC (FIPS 198-1) ----
 * Keys of any length. The MAC is as long as the digest. To check one, use
 * slop_equal, not memcmp. */
void slop_hmac_sha256(const void *key, size_t key_len, const void *msg, size_t len,
                      uint8_t mac[SLOP_SHA256_SIZE]);
void slop_hmac_sha384(const void *key, size_t key_len, const void *msg, size_t len,
                      uint8_t mac[SLOP_SHA384_SIZE]);
void slop_hmac_sha512(const void *key, size_t key_len, const void *msg, size_t len,
                      uint8_t mac[SLOP_SHA512_SIZE]);

/* In pieces, like SHA-2. For many messages with one key, copy the struct
 * after init: that saves two blocks of hashing per message. */
typedef struct {
  slop_sha2_t inner, outer;
} slop_hmac_t;

void slop_hmac_sha256_init(slop_hmac_t *h, const void *key, size_t key_len);
void slop_hmac_sha384_init(slop_hmac_t *h, const void *key, size_t key_len);
void slop_hmac_sha512_init(slop_hmac_t *h, const void *key, size_t key_len);
void slop_hmac_update(slop_hmac_t *h, const void *data, size_t len);
void slop_hmac_final(slop_hmac_t *h, uint8_t *mac);

/* ---- AES (FIPS 197) ---- */
typedef struct {
  uint64_t round_key[30];
  uint64_t hash_key[4]; /* for GCM: H and H squared */
  int rounds;
} slop_aes_key_t;

/* bits: 128, 192 or 256. Any other number is a bug in the program and stops
 * it (ebreak). Wipe the struct with slop_wipe after use. */
void slop_aes_init(slop_aes_key_t *k, const void *key, int bits);

/* One 16-byte block, the building block of other modes; in place allowed.
 * Do not encrypt messages block by block: equal blocks stay equal. */
void slop_aes_encrypt_block(const slop_aes_key_t *k, const uint8_t in[16], uint8_t out[16]);
void slop_aes_decrypt_block(const slop_aes_key_t *k, const uint8_t in[16], uint8_t out[16]);

/* CTR mode (SP 800-38A), any length, in place allowed. Decryption is the
 * same call. iv is the counter of the first block, a 128-bit big-endian
 * number: block n of the message uses iv + n, and after 2^128 - 1 comes 0.
 * No counter may ever be used twice with a key, and CTR does not notice
 * changed data: use GCM unless a protocol asks for CTR. */
void slop_aes_ctr(const slop_aes_key_t *k, const uint8_t iv[16], const void *in, void *out,
                  size_t len);

/* GCM (SP 800-38D): encrypts in and protects it and aad, which is not
 * encrypted, with a 16-byte tag. In place allowed.
 *
 * iv: 12 bytes, and never the same twice with a key, or the protection is
 * lost. Other IV lengths are not supported: the standard recommends 12, and
 * hashes others to a counter that can repeat by accident. Neither are
 * shorter tags. The standard allows 2^36 - 32 bytes per message; a larger
 * len stops the program (ebreak). */
void slop_aes_gcm_seal(const slop_aes_key_t *k, const uint8_t iv[12], const void *aad,
                       size_t aad_len, const void *in, size_t len, void *out, uint8_t tag[16]);

/* Checks the tag, then decrypts. Returns 1; or 0, and writes nothing to out,
 * if the tag is wrong. */
int slop_aes_gcm_open(const slop_aes_key_t *k, const uint8_t iv[12], const void *aad,
                      size_t aad_len, const void *in, size_t len, const uint8_t tag[16], void *out)
    __attribute__((warn_unused_result));

/* ---- CRC-32 of zlib, gzip, PNG and Ethernet ----
 * crc is 0, or the result for the data before. Finds accidents, not attacks. */
uint32_t slop_crc32(uint32_t crc, const void *data, size_t len);

/* ---- Helpers ---- */

/* 1 if the bytes are equal. Takes the same time wherever they differ. */
int slop_equal(const void *a, const void *b, size_t len);

/* Writes zeros, also where the compiler could tell that nobody reads them. */
void slop_wipe(void *p, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* SLOP_CRYPTO_LIB_H */
