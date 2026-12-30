/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 */
#ifndef _WASM_MACHINE_CPU_H_
#define _WASM_MACHINE_CPU_H_

#include <mach/mach_types.h>
#include <mach/boolean.h>
#include <kern/kern_types.h>
#include <pexpert/pexpert.h>
#include <wasm/cpu_data_internal.h>

extern void cpu_machine_init(void);
extern kern_return_t cpu_register(int *slot_nump);
extern void cpu_signal_handler(void);
extern void cpu_doshutdown(void (*doshutdown)(processor_t), processor_t processor);
extern void cpu_idle(void);
extern void cpu_idle_tickle(void);
extern void cpu_machine_idle_init(boolean_t from_boot);

#define cpu_pause() do {} while (0)

#endif /* _WASM_MACHINE_CPU_H_ */
