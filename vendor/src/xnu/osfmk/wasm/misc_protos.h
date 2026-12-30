/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The wasm machine layer's own functions.
 */
#ifndef _WASM_MISC_PROTOS_H_
#define _WASM_MISC_PROTOS_H_

#include <stdint.h>
#include <stdbool.h>
#include <mach/mach_types.h>

/* rtclock.c */
extern void     rtclock_early_init(void);
extern int      setPop(uint64_t time);
extern boolean_t SetIdlePop(void);
extern void     ClearIdlePop(boolean_t wfi);
extern void     rtclock_intr(unsigned int is_user_context);
extern int64_t  wasm_timer_wait_ns(void);
extern bool     wasm_timer_due(void);
extern uint64_t wasm_realtime_at_boot(void);

/* wasm_interrupts.c */
extern bool     wasm_interrupts_pending(void);
extern void     wasm_take_interrupts(unsigned int is_user_context);

/* context.c */
extern thread_t wasm_arch_switch(thread_t prev, thread_t next, int next_is_new, int prev_dead);
extern void     wasm_thread_start(thread_t prev, thread_t self) __attribute__((noreturn));

/* wasm_vm.c */
extern vm_offset_t wasm_memory_size;
extern void     wasm_vm_init(void);

/* trap.c */
extern void     wasm_user_loop(void) __attribute__((noreturn));

#endif /* _WASM_MISC_PROTOS_H_ */
