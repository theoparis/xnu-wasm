/* SPDX-License-Identifier: APSL-2.0 */
/* Copyright (C) 2026 xnu-wasm contributors */
/* arch/wasm replacement for pexpert/pexpert/arm64/apple_arm64_cpu.h.
 * The guest CPU is emulated in software; there is no MPIDR_EL1 on the host. */
#ifndef _PEXPERT_ARM64_APPLE_ARM64_CPU_H
#define _PEXPERT_ARM64_APPLE_ARM64_CPU_H

typedef enum {
    E_CORE = 0,
    P_CORE = 1,
    S_CORE = 2,
    MPIDR_CORETYPE_INVALID = 3,
} arm64_core_type_t;

static inline arm64_core_type_t arm64_core_type(void) { return P_CORE; }

#endif
