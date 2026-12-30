/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The corecrypto kext stands in for itself on a real Mac: it registers the
 * kernel PRNG (register_and_init_prng) and the libkern crypto function
 * table (register_crypto_functions).  wasm has no kexts, so this built-in
 * provider does both from the corecrypto pieces the kernel carries for
 * early_random(): HMAC-SHA256 DRBG, SHA-2, HMAC, plus SHA-1, MD5, AES here.
 * Of the ciphers only AES-ECB/CBC is provided (no DES, XTS, GCM, ChaCha).
 */
#include <stdbool.h>
#include <string.h>
#include <kern/startup.h>
#include <kern/assert.h>
#include <kern/debug.h>
#include <kern/locks.h>
#include <corecrypto/cc.h>
#include <corecrypto/cc_priv.h>
#include <corecrypto/ccdigest.h>
#include <corecrypto/ccdigest_priv.h>
#include <corecrypto/cchmac.h>
#include <corecrypto/ccsha1.h>
#include <corecrypto/ccsha2.h>
#include <corecrypto/ccdrbg.h>
#include <corecrypto/ccrng.h>
#include <corecrypto/cckprng.h>
#include <corecrypto/ccmode.h>
#include <corecrypto/ccaes.h>
#include <libkern/crypto/register_crypto.h>
#include <libkern/crypto/rand.h>
#include "ccdigest_internal.h"
#include "ccsha2_internal.h"

extern void register_and_init_prng(struct cckprng_ctx *ctx, const struct cckprng_funcs *funcs);
extern void read_random(void *buffer, u_int numbytes);

#pragma mark SHA-1

#define ROL32(x, n) (((x) << (n)) | ((x) >> (32 - (n))))

static const uint32_t ccsha1_initial_state[5] = {
	0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0,
};

static void
ccsha1_wasm_compress(ccdigest_state_t state, size_t nblocks, const void *in)
{
	uint32_t *s = ccdigest_u32(state);
	const uint8_t *p = in;

	while (nblocks--) {
		uint32_t w[80], a = s[0], b = s[1], c = s[2], d = s[3], e = s[4];

		for (int i = 0; i < 16; i++) {
			w[i] = cc_load32_be(p + 4 * i);
		}
		for (int i = 16; i < 80; i++) {
			w[i] = ROL32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
		}
		for (int i = 0; i < 80; i++) {
			uint32_t f, k;
			if (i < 20) {
				f = (b & c) | (~b & d); k = 0x5a827999;
			} else if (i < 40) {
				f = b ^ c ^ d; k = 0x6ed9eba1;
			} else if (i < 60) {
				f = (b & c) | (b & d) | (c & d); k = 0x8f1bbcdc;
			} else {
				f = b ^ c ^ d; k = 0xca62c1d6;
			}
			uint32_t t = ROL32(a, 5) + f + e + k + w[i];
			e = d; d = c; c = ROL32(b, 30); b = a; a = t;
		}
		s[0] += a; s[1] += b; s[2] += c; s[3] += d; s[4] += e;
		p += CCSHA1_BLOCK_SIZE;
	}
}

const struct ccdigest_info ccsha1_ltc_di = {
	.output_size = CCSHA1_OUTPUT_SIZE,
	.state_size = CCSHA1_STATE_SIZE,
	.block_size = CCSHA1_BLOCK_SIZE,
	.oid_size = ccoid_sha1_len,
	.oid = ccoid_sha1,
	.initial_state = ccsha1_initial_state,
	.compress = ccsha1_wasm_compress,
	.final = ccdigest_final_64be,
};

const struct ccdigest_info *
ccsha1_di(void)
{
	return &ccsha1_ltc_di;
}

#pragma mark MD5

static const uint32_t ccmd5_initial_state[4] = {
	0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476,
};

static void
ccmd5_wasm_compress(ccdigest_state_t state, size_t nblocks, const void *in)
{
	static const uint32_t K[64] = {
		0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
		0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
		0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
		0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
		0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
		0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
		0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
		0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
	};
	static const uint8_t R[64] = {
		7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
		5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
		4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
		6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
	};
	uint32_t *s = ccdigest_u32(state);
	const uint8_t *p = in;

	while (nblocks--) {
		uint32_t m[16], a = s[0], b = s[1], c = s[2], d = s[3];

		for (int i = 0; i < 16; i++) {
			m[i] = cc_load32_le(p + 4 * i);
		}
		for (int i = 0; i < 64; i++) {
			uint32_t f;
			int g;
			if (i < 16) {
				f = (b & c) | (~b & d); g = i;
			} else if (i < 32) {
				f = (d & b) | (~d & c); g = (5 * i + 1) & 15;
			} else if (i < 48) {
				f = b ^ c ^ d; g = (3 * i + 5) & 15;
			} else {
				f = c ^ (b | ~d); g = (7 * i) & 15;
			}
			uint32_t t = d;
			d = c; c = b;
			b = b + ROL32(a + f + K[i] + m[g], R[i]);
			a = t;
		}
		s[0] += a; s[1] += b; s[2] += c; s[3] += d;
		p += 64;
	}
}

/* ccdigest_final_64be with a little-endian length and output (MD5) */
void
ccdigest_final_64le(const struct ccdigest_info *di, ccdigest_ctx_t ctx, unsigned char *digest)
{
	if (ccdigest_num(di, ctx) >= di->block_size) {
		ccdigest_num(di, ctx) = 0;
	}
	ccdigest_di_decl(di, tmp);
	cc_memcpy(tmp, ctx, ccdigest_di_size(di));

	ccdigest_nbits(di, tmp) += ccdigest_num(di, tmp) * 8;
	ccdigest_data(di, tmp)[ccdigest_num(di, tmp)++] = 0x80;
	if (ccdigest_num(di, tmp) > 64 - 8) {
		while (ccdigest_num(di, tmp) < 64) {
			ccdigest_data(di, tmp)[ccdigest_num(di, tmp)++] = 0;
		}
		di->compress(ccdigest_state(di, tmp), 1, ccdigest_data(di, tmp));
		ccdigest_num(di, tmp) = 0;
	}
	while (ccdigest_num(di, tmp) < 64 - 8) {
		ccdigest_data(di, tmp)[ccdigest_num(di, tmp)++] = 0;
	}
	cc_store64_le(ccdigest_nbits(di, tmp), ccdigest_data(di, tmp) + 64 - 8);
	di->compress(ccdigest_state(di, tmp), 1, ccdigest_data(di, tmp));
	for (unsigned int i = 0; i < di->output_size / 4; i++) {
		cc_store32_le(ccdigest_state_u32(di, tmp)[i], digest + (4 * i));
	}
	ccdigest_di_clear(di, tmp);
}

static const struct ccdigest_info ccmd5_wasm_di = {
	.output_size = 16,
	.state_size = 16,
	.block_size = 64,
	.oid_size = 10,
	.oid = CC_DIGEST_OID_MD5,
	.initial_state = ccmd5_initial_state,
	.compress = ccmd5_wasm_compress,
	.final = ccdigest_final_64le,
};

#pragma mark SHA-384

static const uint64_t ccsha384_wasm_initial_state[8] = {
	0xcbbb9d5dc1059ed8ULL, 0x629a292a367cd507ULL, 0x9159015a3070dd17ULL, 0x152fecd8f70e5939ULL,
	0x67332667ffc00b31ULL, 0x8eb44a8768581511ULL, 0xdb0c2e0d64f98fa7ULL, 0x47b5481dbefa4fa4ULL,
};

const struct ccdigest_info ccsha384_ltc_di = {
	.output_size = CCSHA384_OUTPUT_SIZE,
	.state_size = CCSHA512_STATE_SIZE,
	.block_size = CCSHA512_BLOCK_SIZE,
	.oid_size = ccoid_sha384_len,
	.oid = CC_DIGEST_OID_SHA384,
	.initial_state = ccsha384_wasm_initial_state,
	.compress = ccsha512_ltc_compress,
	.final = ccsha512_final,
};

#pragma mark digest and HMAC entry points

static void
wasm_ccdigest_final(const struct ccdigest_info *di, ccdigest_ctx_t ctx, void *digest)
{
	di->final(di, ctx, digest);
}

static void
wasm_ccdigest(const struct ccdigest_info *di, unsigned long len, const void *data, void *digest)
{
	ccdigest_di_decl(di, ctx);
	ccdigest_init(di, ctx);
	ccdigest_update(di, ctx, len, data);
	di->final(di, ctx, digest);
	ccdigest_di_clear(di, ctx);
}

static void
wasm_ccdigest_init(const struct ccdigest_info *di, ccdigest_ctx_t ctx)
{
	ccdigest_init(di, ctx);
}

static void
wasm_ccdigest_update(const struct ccdigest_info *di, ccdigest_ctx_t ctx, unsigned long len, const void *data)
{
	ccdigest_update(di, ctx, len, data);
}

static void
wasm_cchmac_init(const struct ccdigest_info *di, cchmac_ctx_t ctx, unsigned long key_len, const void *key)
{
	cchmac_init(di, ctx, key_len, key);
}

static void
wasm_cchmac_update(const struct ccdigest_info *di, cchmac_ctx_t ctx, unsigned long len, const void *data)
{
	cchmac_update(di, ctx, len, data);
}

static void
wasm_cchmac_final(const struct ccdigest_info *di, cchmac_ctx_t ctx, unsigned char *mac)
{
	cchmac_final(di, ctx, mac);
}

static void
wasm_cchmac(const struct ccdigest_info *di, unsigned long key_len, const void *key,
    unsigned long data_len, const void *data, unsigned char *mac)
{
	cchmac(di, key_len, key, data_len, data, mac);
}

static const struct ccdigest_info *
wasm_alg_di(crypto_digest_alg_t alg)
{
	switch (alg) {
	case CRYPTO_DIGEST_ALG_MD5:    return &ccmd5_wasm_di;
	case CRYPTO_DIGEST_ALG_SHA1:   return &ccsha1_ltc_di;
	case CRYPTO_DIGEST_ALG_SHA256: return &ccsha256_ltc_di;
	case CRYPTO_DIGEST_ALG_SHA384: return &ccsha384_ltc_di;
	case CRYPTO_DIGEST_ALG_SHA512: return &ccsha512_ltc_di;
	default:
		panic("crypto: digest algorithm %u", alg);
	}
}

static size_t
wasm_digest_ctx_size(crypto_digest_alg_t alg)
{
	return ccdigest_di_size(wasm_alg_di(alg));
}

static void
wasm_digest_init(crypto_digest_alg_t alg, void *ctx, size_t ctx_size)
{
	const struct ccdigest_info *di = wasm_alg_di(alg);
	assert(ctx_size >= ccdigest_di_size(di));
	(void)ctx_size;
	ccdigest_init(di, (ccdigest_ctx_t)ctx);
}

static void
wasm_digest_update(crypto_digest_alg_t alg, void *ctx, size_t ctx_size, const void *data, size_t n)
{
	(void)ctx_size;
	ccdigest_update(wasm_alg_di(alg), (ccdigest_ctx_t)ctx, n, data);
}

static void
wasm_digest_final(crypto_digest_alg_t alg, void *ctx, size_t ctx_size, void *digest, size_t digest_size)
{
	const struct ccdigest_info *di = wasm_alg_di(alg);
	uint8_t out[CCSHA512_OUTPUT_SIZE];

	(void)ctx_size;
	di->final(di, (ccdigest_ctx_t)ctx, out);
	memcpy(digest, out, MIN(digest_size, di->output_size));
	cc_clear(sizeof(out), out);
}

static void
wasm_digest(crypto_digest_alg_t alg, const void *data, size_t n, void *digest, size_t digest_size)
{
	const struct ccdigest_info *di = wasm_alg_di(alg);
	uint8_t out[CCSHA512_OUTPUT_SIZE];

	wasm_ccdigest(di, n, data, out);
	memcpy(digest, out, MIN(digest_size, di->output_size));
	cc_clear(sizeof(out), out);
}

static size_t
wasm_hmac_ctx_size(crypto_digest_alg_t alg)
{
	return cchmac_di_size(wasm_alg_di(alg));
}

static void
wasm_hmac_init(crypto_digest_alg_t alg, void *ctx, size_t ctx_size, const void *key, size_t key_size)
{
	(void)ctx_size;
	cchmac_init(wasm_alg_di(alg), (cchmac_ctx_t)ctx, key_size, key);
}

static void
wasm_hmac_update(crypto_digest_alg_t alg, void *ctx, size_t ctx_size, const void *data, size_t n)
{
	(void)ctx_size;
	cchmac_update(wasm_alg_di(alg), (cchmac_ctx_t)ctx, n, data);
}

static void
wasm_hmac_final_generate(crypto_digest_alg_t alg, void *ctx, size_t ctx_size, void *tag, size_t tag_size)
{
	const struct ccdigest_info *di = wasm_alg_di(alg);
	uint8_t out[CCSHA512_OUTPUT_SIZE];

	(void)ctx_size;
	cchmac_final(di, (cchmac_ctx_t)ctx, out);
	memcpy(tag, out, MIN(tag_size, di->output_size));
	cc_clear(sizeof(out), out);
}

static bool
wasm_hmac_final_verify(crypto_digest_alg_t alg, void *ctx, size_t ctx_size, const void *tag, size_t tag_size)
{
	const struct ccdigest_info *di = wasm_alg_di(alg);
	uint8_t out[CCSHA512_OUTPUT_SIZE];
	bool ok;

	(void)ctx_size;
	cchmac_final(di, (cchmac_ctx_t)ctx, out);
	ok = tag_size <= di->output_size && cc_cmp_safe(tag_size, out, tag) == 0;
	cc_clear(sizeof(out), out);
	return ok;
}

static void
wasm_hmac_generate(crypto_digest_alg_t alg, const void *key, size_t key_size,
    const void *data, size_t n, void *tag, size_t tag_size)
{
	const struct ccdigest_info *di = wasm_alg_di(alg);
	uint8_t out[CCSHA512_OUTPUT_SIZE];

	cchmac(di, key_size, key, n, data, out);
	memcpy(tag, out, MIN(tag_size, di->output_size));
	cc_clear(sizeof(out), out);
}

static bool
wasm_hmac_verify(crypto_digest_alg_t alg, const void *key, size_t key_size,
    const void *data, size_t n, const void *tag, size_t tag_size)
{
	const struct ccdigest_info *di = wasm_alg_di(alg);
	uint8_t out[CCSHA512_OUTPUT_SIZE];
	bool ok;

	cchmac(di, key_size, key, n, data, out);
	ok = tag_size <= di->output_size && cc_cmp_safe(tag_size, out, tag) == 0;
	cc_clear(sizeof(out), out);
	return ok;
}

#pragma mark random

static int
wasm_ccrng_generate(struct ccrng_state *rng, size_t outlen, void *out)
{
	(void)rng;
	while (outlen) {
		u_int n = (u_int)MIN(outlen, 4096);
		read_random(out, n);
		out = (uint8_t *)out + n;
		outlen -= n;
	}
	return CCERR_OK;
}

static struct ccrng_state wasm_ccrng_state = { .generate = wasm_ccrng_generate };

static struct ccrng_state *
wasm_ccrng(int *error)
{
	if (error) {
		*error = CCERR_OK;
	}
	return &wasm_ccrng_state;
}

/* The random contexts carry nothing: everything comes from the kernel PRNG. */
static void
wasm_random_generate(crypto_random_ctx_t ctx, void *random, size_t n)
{
	(void)wasm_ccrng_generate((struct ccrng_state *)ctx, n, random);
}

static void
wasm_random_uniform(crypto_random_ctx_t ctx, uint64_t bound, uint64_t *random)
{
	uint64_t r, limit;

	if (bound <= 1) {
		*random = 0;
		return;
	}
	/* rejection sampling: the largest multiple of bound */
	limit = UINT64_MAX - (UINT64_MAX % bound);
	do {
		wasm_random_generate(ctx, &r, sizeof(r));
	} while (r >= limit);
	*random = r % bound;
}

static size_t
wasm_random_kmem_ctx_size(void)
{
	return sizeof(uint64_t);
}

static void
wasm_random_kmem_init(crypto_random_ctx_t ctx)
{
	*(uint64_t *)ctx = 0;
}

#pragma mark AES

/*
 * A byte-oriented AES (FIPS-197): ECB and CBC, enough for the kernel's own
 * users (TCP ISN secrets, IPsec, ...).  No tables beyond the S-boxes: the
 * code is small rather than fast, and not constant-time.
 */
struct wasm_aes_ctx {
	uint8_t rk[240];
	uint32_t nr;
};

static const uint8_t aes_sbox[256] = {
	0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
	0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
	0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
	0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
	0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
	0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
	0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
	0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
	0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
	0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
	0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
	0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
	0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
	0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
	0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
	0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16,
};

static uint8_t aes_inv_sbox[256];

static inline uint8_t
aes_xtime(uint8_t x)
{
	return (uint8_t)((x << 1) ^ ((x & 0x80) ? 0x1b : 0));
}

static uint8_t
aes_mul(uint8_t a, uint8_t b)
{
	uint8_t r = 0;

	while (b) {
		if (b & 1) {
			r ^= a;
		}
		a = aes_xtime(a);
		b >>= 1;
	}
	return r;
}

static int
wasm_aes_setkey(struct wasm_aes_ctx *c, size_t key_len, const void *key)
{
	unsigned nk = (unsigned)(key_len / 4), total;
	uint8_t *w = c->rk, rcon = 1;

	if (key_len != 16 && key_len != 24 && key_len != 32) {
		return CCERR_PARAMETER;
	}
	if (aes_inv_sbox[0x63] != 0 || aes_inv_sbox[0] == 0) {
		for (int i = 0; i < 256; i++) {
			aes_inv_sbox[aes_sbox[i]] = (uint8_t)i;
		}
	}
	c->nr = nk + 6;
	total = 4 * (c->nr + 1);
	memcpy(w, key, key_len);
	for (unsigned i = nk; i < total; i++) {
		uint8_t t[4];
		memcpy(t, w + 4 * (i - 1), 4);
		if (i % nk == 0) {
			uint8_t u = t[0];
			t[0] = aes_sbox[t[1]] ^ rcon; t[1] = aes_sbox[t[2]];
			t[2] = aes_sbox[t[3]]; t[3] = aes_sbox[u];
			rcon = aes_xtime(rcon);
		} else if (nk > 6 && i % nk == 4) {
			for (int k = 0; k < 4; k++) {
				t[k] = aes_sbox[t[k]];
			}
		}
		for (int k = 0; k < 4; k++) {
			w[4 * i + k] = w[4 * (i - nk) + k] ^ t[k];
		}
	}
	return CCERR_OK;
}

static void
aes_encrypt_block(const struct wasm_aes_ctx *c, const uint8_t in[16], uint8_t out[16])
{
	uint8_t s[16], t[16];

	for (int i = 0; i < 16; i++) {
		s[i] = in[i] ^ c->rk[i];
	}
	for (unsigned r = 1; r <= c->nr; r++) {
		/* SubBytes + ShiftRows (state is column-major) */
		for (int col = 0; col < 4; col++) {
			for (int row = 0; row < 4; row++) {
				t[4 * col + row] = aes_sbox[s[4 * ((col + row) & 3) + row]];
			}
		}
		if (r != c->nr) {
			for (int col = 0; col < 4; col++) {
				uint8_t *a = &t[4 * col], a0 = a[0], a1 = a[1], a2 = a[2], a3 = a[3];
				uint8_t x = a0 ^ a1 ^ a2 ^ a3;
				a[0] ^= x ^ aes_xtime(a0 ^ a1);
				a[1] ^= x ^ aes_xtime(a1 ^ a2);
				a[2] ^= x ^ aes_xtime(a2 ^ a3);
				a[3] ^= x ^ aes_xtime(a3 ^ a0);
			}
		}
		for (int i = 0; i < 16; i++) {
			s[i] = t[i] ^ c->rk[16 * r + i];
		}
	}
	memcpy(out, s, 16);
}

static void
aes_decrypt_block(const struct wasm_aes_ctx *c, const uint8_t in[16], uint8_t out[16])
{
	uint8_t s[16], t[16];

	for (int i = 0; i < 16; i++) {
		s[i] = in[i] ^ c->rk[16 * c->nr + i];
	}
	for (unsigned r = c->nr; r >= 1; r--) {
		/* InvShiftRows + InvSubBytes */
		for (int col = 0; col < 4; col++) {
			for (int row = 0; row < 4; row++) {
				t[4 * ((col + row) & 3) + row] = aes_inv_sbox[s[4 * col + row]];
			}
		}
		for (int i = 0; i < 16; i++) {
			t[i] ^= c->rk[16 * (r - 1) + i];
		}
		if (r != 1) {
			for (int col = 0; col < 4; col++) {
				uint8_t *a = &t[4 * col], a0 = a[0], a1 = a[1], a2 = a[2], a3 = a[3];
				a[0] = aes_mul(a0, 14) ^ aes_mul(a1, 11) ^ aes_mul(a2, 13) ^ aes_mul(a3, 9);
				a[1] = aes_mul(a0, 9) ^ aes_mul(a1, 14) ^ aes_mul(a2, 11) ^ aes_mul(a3, 13);
				a[2] = aes_mul(a0, 13) ^ aes_mul(a1, 9) ^ aes_mul(a2, 14) ^ aes_mul(a3, 11);
				a[3] = aes_mul(a0, 11) ^ aes_mul(a1, 13) ^ aes_mul(a2, 9) ^ aes_mul(a3, 14);
			}
		}
		memcpy(s, t, 16);
	}
	memcpy(out, s, 16);
}

static int
wasm_aes_ecb_init(const struct ccmode_ecb *ecb, ccecb_ctx *ctx, size_t key_len, const void *key)
{
	(void)ecb;
	return wasm_aes_setkey((struct wasm_aes_ctx *)ctx, key_len, key);
}

static int
wasm_aes_ecb_enc(const ccecb_ctx *ctx, size_t nblocks, const void *in, void *out)
{
	const uint8_t *i = in;
	uint8_t *o = out;

	while (nblocks--) {
		aes_encrypt_block((const struct wasm_aes_ctx *)ctx, i, o);
		i += 16; o += 16;
	}
	return CCERR_OK;
}

static int
wasm_aes_ecb_dec(const ccecb_ctx *ctx, size_t nblocks, const void *in, void *out)
{
	const uint8_t *i = in;
	uint8_t *o = out;

	while (nblocks--) {
		aes_decrypt_block((const struct wasm_aes_ctx *)ctx, i, o);
		i += 16; o += 16;
	}
	return CCERR_OK;
}

static int
wasm_aes_cbc_init(const struct ccmode_cbc *cbc, cccbc_ctx *ctx, size_t key_len, const void *key)
{
	(void)cbc;
	return wasm_aes_setkey((struct wasm_aes_ctx *)ctx, key_len, key);
}

static int
wasm_aes_cbc_enc(const cccbc_ctx *ctx, cccbc_iv *iv, size_t nblocks, const void *in, void *out)
{
	uint8_t *v = (uint8_t *)iv, b[16];
	const uint8_t *i = in;
	uint8_t *o = out;

	while (nblocks--) {
		for (int k = 0; k < 16; k++) {
			b[k] = i[k] ^ v[k];
		}
		aes_encrypt_block((const struct wasm_aes_ctx *)ctx, b, o);
		memcpy(v, o, 16);
		i += 16; o += 16;
	}
	return CCERR_OK;
}

static int
wasm_aes_cbc_dec(const cccbc_ctx *ctx, cccbc_iv *iv, size_t nblocks, const void *in, void *out)
{
	uint8_t *v = (uint8_t *)iv, c[16];
	const uint8_t *i = in;
	uint8_t *o = out;

	while (nblocks--) {
		memcpy(c, i, 16);
		aes_decrypt_block((const struct wasm_aes_ctx *)ctx, c, o);
		for (int k = 0; k < 16; k++) {
			o[k] ^= v[k];
		}
		memcpy(v, c, 16);
		i += 16; o += 16;
	}
	return CCERR_OK;
}

static const struct ccmode_ecb wasm_aes_ecb_encrypt = {
	.size = sizeof(struct wasm_aes_ctx), .block_size = 16,
	.init = wasm_aes_ecb_init, .ecb = wasm_aes_ecb_enc,
};
static const struct ccmode_ecb wasm_aes_ecb_decrypt = {
	.size = sizeof(struct wasm_aes_ctx), .block_size = 16,
	.init = wasm_aes_ecb_init, .ecb = wasm_aes_ecb_dec,
};
static const struct ccmode_cbc wasm_aes_cbc_encrypt = {
	.size = sizeof(struct wasm_aes_ctx), .block_size = 16,
	.init = wasm_aes_cbc_init, .cbc = wasm_aes_cbc_enc,
};
static const struct ccmode_cbc wasm_aes_cbc_decrypt = {
	.size = sizeof(struct wasm_aes_ctx), .block_size = 16,
	.init = wasm_aes_cbc_init, .cbc = wasm_aes_cbc_dec,
};

/* FIPS-197 C.1 and C.3 known answers */
static void
wasm_aes_selftest(void)
{
	static const uint8_t pt[16] = {
		0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff,
	};
	static const uint8_t ct128[16] = {
		0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30, 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a,
	};
	static const uint8_t ct256[16] = {
		0x8e, 0xa2, 0xb7, 0xca, 0x51, 0x67, 0x45, 0xbf, 0xea, 0xfc, 0x49, 0x90, 0x4b, 0x49, 0x60, 0x89,
	};
	uint8_t key[32], out[16], back[16];
	struct wasm_aes_ctx c;

	for (int i = 0; i < 32; i++) {
		key[i] = (uint8_t)i;
	}
	wasm_aes_setkey(&c, 16, key);
	aes_encrypt_block(&c, pt, out);
	aes_decrypt_block(&c, out, back);
	if (memcmp(out, ct128, 16) || memcmp(back, pt, 16)) {
		panic("AES-128 self-test failed");
	}
	wasm_aes_setkey(&c, 32, key);
	aes_encrypt_block(&c, pt, out);
	aes_decrypt_block(&c, out, back);
	if (memcmp(out, ct256, 16) || memcmp(back, pt, 16)) {
		panic("AES-256 self-test failed");
	}
}

#pragma mark kernel PRNG

/*
 * One HMAC-SHA256 DRBG for every generator (one CPU), reseeded from the
 * entropy pool on refresh.
 */
#define WASM_KPRNG_DRBG_SIZE 512

static struct {
	uint8_t drbg_state[WASM_KPRNG_DRBG_SIZE] __attribute__((aligned(16)));
	struct ccdrbg_info drbg_info;
	struct ccdrbg_nisthmac_custom custom;
	cckprng_getentropy getentropy;
	void *getentropy_arg;
	lck_spin_t lock;
	bool lock_init;
} wasm_kprng;

static LCK_GRP_DECLARE(wasm_kprng_grp, "wasm_kprng");

static struct ccdrbg_state *
kprng_state(void)
{
	return (struct ccdrbg_state *)wasm_kprng.drbg_state;
}

static void
kprng_init(struct cckprng_ctx *ctx, size_t seed_nbytes, const void *seed,
    size_t nonce_nbytes, const void *nonce, cckprng_getentropy getentropy, void *arg)
{
	const char ps[] = "xnu-unkernel kprng";
	int rc;

	(void)ctx;
	wasm_kprng.custom.di = &ccsha256_ltc_di;
	wasm_kprng.custom.strictFIPS = 0;
	ccdrbg_factory_nisthmac(&wasm_kprng.drbg_info, &wasm_kprng.custom);
	if (wasm_kprng.drbg_info.size > sizeof(wasm_kprng.drbg_state)) {
		panic("kprng: DRBG state %zu > %zu", wasm_kprng.drbg_info.size,
		    sizeof(wasm_kprng.drbg_state));
	}
	rc = ccdrbg_init(&wasm_kprng.drbg_info, kprng_state(), seed_nbytes, seed,
	    nonce_nbytes, nonce, sizeof(ps) - 1, ps);
	if (rc != CCDRBG_STATUS_OK) {
		panic("kprng: ccdrbg_init %d", rc);
	}
	wasm_kprng.getentropy = getentropy;
	wasm_kprng.getentropy_arg = arg;
	if (!wasm_kprng.lock_init) {
		lck_spin_init(&wasm_kprng.lock, &wasm_kprng_grp, LCK_ATTR_NULL);
		wasm_kprng.lock_init = true;
	}
}

static void
kprng_init_with_getentropy(struct cckprng_ctx *ctx, unsigned max_ngens, size_t seed_nbytes,
    const void *seed, size_t nonce_nbytes, const void *nonce, cckprng_getentropy getentropy, void *arg)
{
	(void)max_ngens;
	kprng_init(ctx, seed_nbytes, seed, nonce_nbytes, nonce, getentropy, arg);
}

static void
kprng_initgen(struct cckprng_ctx *ctx, unsigned gen_idx)
{
	(void)ctx; (void)gen_idx;
}

static void
kprng_reseed(struct cckprng_ctx *ctx, size_t nbytes, const void *seed)
{
	(void)ctx;
	lck_spin_lock(&wasm_kprng.lock);
	(void)ccdrbg_reseed(&wasm_kprng.drbg_info, kprng_state(), nbytes, seed, 0, NULL);
	lck_spin_unlock(&wasm_kprng.lock);
}

static void
kprng_refresh(struct cckprng_ctx *ctx)
{
	uint8_t entropy[CCKPRNG_ENTROPY_SIZE];
	size_t n = sizeof(entropy);

	if (wasm_kprng.getentropy == NULL) {
		return;
	}
	if (wasm_kprng.getentropy(&n, entropy, wasm_kprng.getentropy_arg) == 0 && n >= 16) {
		kprng_reseed(ctx, n, entropy);
	}
	cc_clear(sizeof(entropy), entropy);
}

static void
kprng_generate(struct cckprng_ctx *ctx, unsigned gen_idx, size_t nbytes, void *out)
{
	(void)ctx; (void)gen_idx;
	lck_spin_lock(&wasm_kprng.lock);
	while (nbytes) {
		size_t n = MIN(nbytes, 4096);
		int rc = ccdrbg_generate(&wasm_kprng.drbg_info, kprng_state(), n, out, 0, NULL);
		if (rc != CCDRBG_STATUS_OK) {
			panic("kprng: ccdrbg_generate %d", rc);
		}
		out = (uint8_t *)out + n;
		nbytes -= n;
	}
	lck_spin_unlock(&wasm_kprng.lock);
}

static const struct cckprng_funcs wasm_kprng_funcs = {
	.init = kprng_init,
	.initgen = kprng_initgen,
	.reseed = kprng_reseed,
	.refresh = kprng_refresh,
	.generate = kprng_generate,
	.init_with_getentropy = kprng_init_with_getentropy,
};

static struct crypto_functions wasm_crypto_funcs = {
	.ccdigest_init_fn = wasm_ccdigest_init,
	.ccdigest_update_fn = wasm_ccdigest_update,
	.ccdigest_final_fn = wasm_ccdigest_final,
	.ccdigest_fn = wasm_ccdigest,
	.ccmd5_di = &ccmd5_wasm_di,
	.ccsha1_di = &ccsha1_ltc_di,
	.ccsha256_di = &ccsha256_ltc_di,
	.ccsha384_di = &ccsha384_ltc_di,
	.ccsha512_di = &ccsha512_ltc_di,
	.cchmac_init_fn = wasm_cchmac_init,
	.cchmac_update_fn = wasm_cchmac_update,
	.cchmac_final_fn = wasm_cchmac_final,
	.cchmac_fn = wasm_cchmac,
	.ccaes_ecb_encrypt = &wasm_aes_ecb_encrypt,
	.ccaes_ecb_decrypt = &wasm_aes_ecb_decrypt,
	.ccaes_cbc_encrypt = &wasm_aes_cbc_encrypt,
	.ccaes_cbc_decrypt = &wasm_aes_cbc_decrypt,
	.ccrng_fn = wasm_ccrng,
	.random_generate_fn = wasm_random_generate,
	.random_uniform_fn = wasm_random_uniform,
	.random_kmem_ctx_size_fn = wasm_random_kmem_ctx_size,
	.random_kmem_init_fn = wasm_random_kmem_init,
	.digest_ctx_size_fn = wasm_digest_ctx_size,
	.digest_init_fn = wasm_digest_init,
	.digest_update_fn = wasm_digest_update,
	.digest_final_fn = wasm_digest_final,
	.digest_fn = wasm_digest,
	.hmac_ctx_size_fn = wasm_hmac_ctx_size,
	.hmac_init_fn = wasm_hmac_init,
	.hmac_update_fn = wasm_hmac_update,
	.hmac_final_generate_fn = wasm_hmac_final_generate,
	.hmac_final_verify_fn = wasm_hmac_final_verify,
	.hmac_generate_fn = wasm_hmac_generate,
	.hmac_verify_fn = wasm_hmac_verify,
};

/* What corecrypto_kext_start does: before anything asks for randomness. */
__startup_func
static void
wasm_corecrypto_start(void)
{
	wasm_aes_selftest();
	/* entropy_init() in register_and_init_prng() hashes with SHA-512 */
	register_crypto_functions(&wasm_crypto_funcs);
	register_and_init_prng((struct cckprng_ctx *)&wasm_kprng, &wasm_kprng_funcs);
}
STARTUP(EARLY_BOOT, STARTUP_RANK_FIRST, wasm_corecrypto_start);
