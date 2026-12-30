/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Machine-dependent thread state of the wasm kernel.
 *
 * A kernel thread runs on its own wasm stack (switched through the host's
 * JSPI import wasm_switch_to) plus a shadow stack in linear memory, which
 * is the thread's XNU kernel stack.  A user thread's registers are the
 * kwemu register file (struct kw_regs: the AArch64 EL0 state).
 */
#ifndef _WASM_THREAD_H_
#define _WASM_THREAD_H_

#include <mach/mach_types.h>
#include <mach/boolean.h>
#include <mach/arm/vm_types.h>
#include <mach/thread_status.h>

#ifdef MACH_KERNEL_PRIVATE
#include <wasm/kw_emu.h>
#include <os/base.h>
#endif

struct perfcontrol_state {
	uint64_t opaque[8] __attribute__((aligned(8)));
};

extern unsigned int _MachineStateCount[];

#ifdef MACH_KERNEL_PRIVATE

typedef struct wasm_kernel_context {
	uint64_t        unused;
} machine_thread_kernel_state;

#include <kern/thread_kernel_state.h>

/* machine_thread.wasm_flags */
#define WASM_THREAD_FRESH       0x1     /* stack attached: start on a new wasm stack */
#define WASM_THREAD_USER        0x2     /* has user state (uregs valid) */
#define WASM_THREAD_CALLCONT    0x4     /* call_continuation() pending on a new stack */
#define WASM_THREAD_CONT_INTR   0x8     /* ... with interrupts enabled */
#define WASM_THREAD_STACK_BASE  0x10    /* at the base of a fresh wasm stack */
#define WASM_THREAD_IN_LOOP     0x20    /* wasm_user_loop() is on this stack */

struct machine_thread {
	/*
	 * User state as arm64 keeps it (the MI and BSD code read upcb/uNeon),
	 * and as kwemu runs it (uregs); wasm_user_loop() converts at entry and
	 * exit of guest code.
	 */
	arm_context_t             *contextData;
	arm_saved_state_t         *upcb;
	arm_neon_saved_state_t    *uNeon;
	struct kw_regs            uregs;                  /* user registers (AArch64 EL0) */
	uint32_t                  arm_machine_flags;
	struct arm_debug_aggregate_state *DebugData;
	uint32_t                  wasm_flags;
	uint32_t                  preemption_count;       /* preemption count */
	vm_address_t              cthread_self;           /* TSD base (TPIDRRO_EL0 on hardware) */
	struct cpu_data *         CpuDatap;               /* current per cpu data */
	void *                    kstackptr;              /* top of the shadow stack */
	uint64_t                  kredzonestack;          /* always 0 */
	uint64_t                  stack_pointer;          /* saved __stack_pointer while switched out */
	thread_continue_t         continuation;           /* where a fresh stack starts */
	void *                    parameter;
	int                       cont_wresult;           /* wait_result_t for the continuation */
	uintptr_t                 recover;                /* copyio fault recovery (unused: uaccess is software) */
	uint64_t                  fault_addr;             /* last user fault address (FAR) */
	uint32_t                  fault_esr;              /* synthesized ESR of the last user exception */
	uint16_t                  exception_trace_code;
	union {
		long              pcpu_data_base_and_cpu_number;
		const uint16_t    cpu_number;
	};
	struct perfcontrol_state  perfctrl_state;
	uint64_t                  int_time_mt;
};

#endif /* MACH_KERNEL_PRIVATE */

static inline long
ml_make_pcpu_base_and_cpu_number(long base, uint16_t cpu)
{
	return (base << 16) | cpu;
}

#define FIND_PERFCONTROL_STATE(th) (&th->machine.perfctrl_state)

extern struct arm_saved_state *    get_user_regs(thread_t);
extern struct arm_saved_state *    find_user_regs(thread_t);
extern arm_debug_state32_t *       find_debug_state32(thread_t);
extern arm_debug_state32_t *       find_or_allocate_debug_state32(thread_t);
extern arm_debug_state64_t *       find_debug_state64(thread_t);
extern arm_debug_state64_t *       find_or_allocate_debug_state64(thread_t);
extern arm_debug_state_t *         allocate_debug_state64(void);
extern void                        free_debug_state(arm_debug_state_t *);
#ifdef MACH_KERNEL_PRIVATE
extern void arm_debug_set(arm_debug_state_t *debug_state);
extern void arm_debug_set32(arm_debug_state_t *debug_state);
extern void arm_debug_set64(arm_debug_state_t *debug_state);
#endif

#endif /* _WASM_THREAD_H_ */
