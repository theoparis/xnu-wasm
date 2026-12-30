/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Per-CPU data.  The wasm kernel has one CPU; the current thread is a
 * plain global the context switch updates (wasm_switch_context).
 */
#ifndef WASM_CPU_DATA
#define WASM_CPU_DATA

#ifdef  MACH_KERNEL_PRIVATE

#include <mach_assert.h>
#include <kern/assert.h>
#include <kern/kern_types.h>
#include <kern/processor.h>
#include <pexpert/pexpert.h>
#include <mach/mach_types.h>
#include <machine/thread.h>

__ASSUME_PTR_ABI_SINGLE_BEGIN

extern thread_t wasm_current_thread;

static inline __attribute__((pure)) thread_t
current_thread_fast(void)
{
	return wasm_current_thread;
}

static inline thread_t
current_thread_volatile(void)
{
	return *(thread_t volatile *)&wasm_current_thread;
}

#define getCpuDatap()            current_thread()->machine.CpuDatap
#define current_cpu_datap()      getCpuDatap()

extern int                       get_preemption_level(void);
extern unsigned int              get_preemption_level_for_thread(thread_t);

#define mp_disable_preemption()  _disable_preemption()
#define mp_enable_preemption()   _enable_preemption()

__ASSUME_PTR_ABI_SINGLE_END

#endif  /* MACH_KERNEL_PRIVATE */

#endif  /* WASM_CPU_DATA */
