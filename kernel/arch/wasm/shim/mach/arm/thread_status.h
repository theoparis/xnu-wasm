/* SPDX-License-Identifier: APSL-2.0 */
/* Copyright (C) 2026 xnu-wasm contributors */
/* arch/wasm replacement for mach/arm/thread_status.h: the guest CPU model has
 * no ARMv8.3 PAC instructions, so HAS_APPLE_PAC inline asm must stay disabled.
 * The build defines __arm64e__=0, which XNU's #ifdef checks still treat as
 * "arm64e present"; undefine it for this header only. */
#ifndef _XNU_WASM_MACH_ARM_THREAD_STATUS_H
#define _XNU_WASM_MACH_ARM_THREAD_STATUS_H

#undef __arm64e__
#undef HAS_APPLE_PAC
#include_next <mach/arm/thread_status.h>

#endif /* _XNU_WASM_MACH_ARM_THREAD_STATUS_H */
