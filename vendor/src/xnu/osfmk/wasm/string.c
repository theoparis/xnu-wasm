/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The memory and bit routines arm64 has in assembly (bcopy.s, bzero.s,
 * loose_ends.c), and the few compiler runtime helpers the kernel needs.
 * With bulk memory (-mbulk-memory) the compiler emits memory.copy and
 * memory.fill for the builtins, so nothing here calls back into itself.
 */
#include <stdint.h>
#include <stddef.h>
#include <string.h>

#undef memcpy
#undef memmove
#undef memset
#undef bzero
#undef ovbcopy

void *
memcpy(void *restrict dst, const void *restrict src, size_t n)
{
	__builtin_memcpy(dst, src, n);
	return dst;
}

void *
memmove(void *dst, const void *src, size_t n)
{
	__builtin_memmove(dst, src, n);
	return dst;
}

void
ovbcopy(const void *src, void *dst, size_t n)
{
	__builtin_memmove(dst, src, n);
}

void *
memset(void *dst, int c, size_t n)
{
	__builtin_memset(dst, c, n);
	return dst;
}

void
bzero(void *dst, size_t n)
{
	__builtin_memset(dst, 0, n);
}

void *
secure_memset(void *dst, int c, size_t n)
{
	__builtin_memset(dst, c, n);
	__asm__ volatile ("" : : "r"(dst) : "memory");
	return dst;
}

int
ffs(unsigned int mask)
{
	return mask ? __builtin_ctz(mask) + 1 : 0;
}

int
ffsll(unsigned long long mask)
{
	return mask ? __builtin_ctzll(mask) + 1 : 0;
}

int
fls(unsigned int mask)
{
	return mask ? 32 - __builtin_clz(mask) : 0;
}

int
flsll(unsigned long long mask)
{
	return mask ? 64 - __builtin_clzll(mask) : 0;
}

/* compiler-rt: 128-bit shifts and multiply, in 64-bit halves. */
typedef union {
	__int128 all;
	struct {
		uint64_t low;
		uint64_t high;
	} s;
} twords;

__int128
__ashlti3(__int128 a, int b)
{
	twords in = { .all = a }, out;

	if (b & 64) {
		out.s.low = 0;
		out.s.high = in.s.low << (b - 64);
	} else if (b == 0) {
		return a;
	} else {
		out.s.low = in.s.low << b;
		out.s.high = (in.s.high << b) | (in.s.low >> (64 - b));
	}
	return out.all;
}

__int128
__lshrti3(__int128 a, int b)
{
	twords in = { .all = a }, out;

	if (b & 64) {
		out.s.high = 0;
		out.s.low = in.s.high >> (b - 64);
	} else if (b == 0) {
		return a;
	} else {
		out.s.high = in.s.high >> b;
		out.s.low = (in.s.high << (64 - b)) | (in.s.low >> b);
	}
	return out.all;
}

__int128
__ashrti3(__int128 a, int b)
{
	twords in = { .all = a }, out;

	if (b & 64) {
		out.s.high = (uint64_t)((int64_t)in.s.high >> 63);
		out.s.low = (uint64_t)((int64_t)in.s.high >> (b - 64));
	} else if (b == 0) {
		return a;
	} else {
		out.s.high = (uint64_t)((int64_t)in.s.high >> b);
		out.s.low = (in.s.high << (64 - b)) | (in.s.low >> b);
	}
	return out.all;
}

static uint64_t
mul64_hi(uint64_t a, uint64_t b, uint64_t *lo)
{
	uint64_t a0 = (uint32_t)a, a1 = a >> 32, b0 = (uint32_t)b, b1 = b >> 32;
	uint64_t p00 = a0 * b0, p01 = a0 * b1, p10 = a1 * b0, p11 = a1 * b1;
	uint64_t mid = (p00 >> 32) + (uint32_t)p01 + (uint32_t)p10;

	*lo = (mid << 32) | (uint32_t)p00;
	return p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
}

__int128
__multi3(__int128 a, __int128 b)
{
	twords x = { .all = a }, y = { .all = b }, r;

	r.s.high = mul64_hi(x.s.low, y.s.low, &r.s.low);
	r.s.high += x.s.high * y.s.low + x.s.low * y.s.high;
	return r.all;
}

/* Static C++ objects in the kernel are never destroyed. */
int
__cxa_atexit(void (*func)(void *), void *arg, void *dso)
{
	(void)func; (void)arg; (void)dso;
	return 0;
}
