/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 */
#ifndef _WASM_CPU_INTERNAL_H_
#define _WASM_CPU_INTERNAL_H_

#include <mach/kern_return.h>
#include <wasm/cpu_data_internal.h>

extern void cpu_bootstrap(void);
extern void cpu_init(void);
extern void cpu_timebase_init(boolean_t from_boot);
extern unsigned int real_ncpus;

#endif /* _WASM_CPU_INTERNAL_H_ */
