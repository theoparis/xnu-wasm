/* SPDX-License-Identifier: APSL-2.0 */
/* Copyright (C) 2026 xnu-wasm contributors */
/* arch/wasm replacement for osfmk/machine/trap.h (no AArch64 inline asm). */
#ifndef _MACHINE_TRAP_H
#define _MACHINE_TRAP_H

#include <stdint.h>

extern void xnu_wasm_panic(const char *msg, unsigned long val);

/* XNU passes either a scalar or a pointer to a mach_assert_desc; cast via macro. */
#define ml_fatal_trap_with_value(reason, value) \
    xnu_wasm_panic("ml_fatal_trap_with_value", (unsigned long)(uintptr_t)(value))

static inline void ml_fatal_trap_invalid_list_linkage(unsigned long e) {
    xnu_wasm_panic("ml_fatal_trap_invalid_list_linkage", e);
}

#endif
