/* SPDX-License-Identifier: APSL-2.0 */
/* Copyright (C) 2026 xnu-wasm contributors */
/* arch/wasm replacement for the arm64 string.h (no Mach-O symbol aliases). */
#ifndef _XNU_WASM_STRING_H
#define _XNU_WASM_STRING_H

#include <xnu_wasm_prelude.h>

static inline int bcmp(const void *a, const void *b, size_t n) {
    return memcmp(a, b, n);
}
static inline void bcopy(const void *s, void *d, size_t n) {
    memmove(d, s, n);
}
static inline void bzero(void *p, size_t n) {
    memset(p, 0, n);
}
static inline size_t strlcpy(char *dst, const char *src, size_t size) {
    size_t srclen = strlen(src);
    if (size != 0) {
        size_t copylen = srclen < size - 1 ? srclen : size - 1;
        memcpy(dst, src, copylen);
        dst[copylen] = '\0';
    }
    return srclen;
}
static inline size_t strlcat(char *dst, const char *src, size_t size) {
    size_t dstlen = strnlen(dst, size);
    size_t srclen = strlen(src);
    if (dstlen < size) {
        size_t copylen = srclen < size - dstlen - 1 ? srclen : size - dstlen - 1;
        memcpy(dst + dstlen, src, copylen);
        dst[dstlen + copylen] = '\0';
    }
    return dstlen + srclen;
}

#endif /* _XNU_WASM_STRING_H */
