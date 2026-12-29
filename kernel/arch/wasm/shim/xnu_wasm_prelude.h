/* SPDX-License-Identifier: APSL-2.0 */
/* Copyright (C) 2026 xnu-wasm contributors */
#ifndef XNU_WASM_PRELUDE_H
#define XNU_WASM_PRELUDE_H

#include <stddef.h>
#include <stdint.h>
/* <string.h> is provided by the arch/wasm shim, which includes this prelude. */

/* XNU headers assume a POSIX libc provides these; wasm64-freestanding has builtins. */
static inline size_t strnlen(const char *s, size_t n) {
    size_t i = 0;
    while (i < n && s[i] != '\0') {
        i++;
    }
    return i;
}
static inline size_t strlen(const char *s) {
    return __builtin_strlen(s);
}
static inline int strncmp(const char *a, const char *b, size_t n) {
    return __builtin_strncmp(a, b, n);
}
static inline int strcmp(const char *a, const char *b) {
    return __builtin_strcmp(a, b);
}
static inline void *memset(void *p, int c, size_t n) {
    return __builtin_memset(p, c, n);
}
static inline void *memcpy(void *d, const void *s, size_t n) {
    return __builtin_memcpy(d, s, n);
}
static inline void *memmove(void *d, const void *s, size_t n) {
    return __builtin_memmove(d, s, n);
}
static inline int memcmp(const void *a, const void *b, size_t n) {
    return __builtin_memcmp(a, b, n);
}

/* AArch64 system instructions/barriers have no wasm64 equivalent. Barriers are
 * no-ops on the single-threaded guest; system-register accesses go to host glue. */
unsigned long xnu_wasm_arm_rsr64(const char *reg);
void xnu_wasm_arm_wsr64(const char *reg, unsigned long val);
unsigned int xnu_wasm_arm_rsr(const char *reg);
void xnu_wasm_arm_wsr(const char *reg, unsigned int val);

#define __builtin_arm_dsb(x)    ((void)(x))
#define __builtin_arm_isb(x)    ((void)(x))
#define __builtin_arm_dmb(x)    ((void)(x))
#define __builtin_arm_wfe()     ((void)0)
#define __builtin_arm_wfi()     ((void)0)
#define __builtin_arm_sev()     ((void)0)
#define __builtin_arm_clz64(x)  __builtin_clzll(x)
#define __builtin_arm_rsr64(r)  xnu_wasm_arm_rsr64(r)
#define __builtin_arm_wsr64(r,v) xnu_wasm_arm_wsr64((r), (unsigned long)(v))
#define __builtin_arm_rsr(r)    xnu_wasm_arm_rsr(r)
#define __builtin_arm_wsr(r,v)  xnu_wasm_arm_wsr((r), (unsigned int)(v))
#define __builtin_arm_clrex()   ((void)0)
#define __builtin_arm_ldrex(p)  (*(volatile __typeof__(*(p)) *)(p))
#define __builtin_arm_ldaex(p)  (*(volatile __typeof__(*(p)) *)(p))
#define __builtin_arm_strex(v,p) ((*(volatile __typeof__(*(p)) *)(p) = (v)), 0)
#define __builtin_arm_stlex(v,p) ((*(volatile __typeof__(*(p)) *)(p) = (v)), 0)

#ifndef MIN
#define MIN(a, b) (((a) < (b)) ? (a) : (b))
#endif
#ifndef MAX
#define MAX(a, b) (((a) > (b)) ? (a) : (b))
#endif

#endif
