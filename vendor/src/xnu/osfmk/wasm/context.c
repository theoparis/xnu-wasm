/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Kernel stacks and the context switch.  After osfmk/arm64/pcb.c.
 *
 * A thread's kernel stack is two things here: its C shadow stack in
 * linear memory (thread->kernel_stack, __stack_pointer), and a Wasm stack
 * the host keeps for it (JSPI).  machine_switch_context() parks the
 * current Wasm stack in the host import wasm_switch_to and resumes the next
 * thread's, or, for a thread whose stack was just attached (it starts at
 * thread_continue, like arm64's machine_stack_attach), has the host start
 * a new Wasm stack at ret_from_fork (start.S).  A thread that blocks with
 * a continuation keeps no state on its stack, so the host drops its Wasm
 * stack ("prev_dead"); call_continuation() likewise restarts the current
 * thread on a new Wasm stack, since a Wasm stack cannot be reset in place.
 */
#include <mach/mach_types.h>
#include <kern/kern_types.h>
#include <kern/misc_protos.h>
#include <kern/sched_prim.h>
#include <kern/thread.h>
#include <kern/task.h>
#include <kern/startup.h>
#include <kern/zalloc.h>
#include <vm/vm_map.h>
#include <vm/pmap.h>
#include <machine/machine_routines.h>
#include <wasm/cpu_data.h>
#include <wasm/cpu_data_internal.h>
#include <wasm/misc_protos.h>
#include <wasm/wasi.h>

/* start.S reads these. */
const uint64_t wasm_kstackptr_offset = offsetof(struct thread, machine.kstackptr);

/* The boot stack: _start runs wasm_init() on it. */
static uint8_t wasm_boot_stack[64 * 1024] __attribute__((aligned(16)));
const uint64_t wasm_boot_stack_top = (uint64_t)(uintptr_t)(wasm_boot_stack + sizeof(wasm_boot_stack));

static inline void *
stack_top(vm_offset_t stack)
{
	return (void *)(stack + kernel_stack_size - sizeof(struct thread_kernel_state));
}

#pragma mark stacks

vm_offset_t
machine_stack_detach(thread_t thread)
{
	vm_offset_t stack = thread->kernel_stack;

	thread->kernel_stack = 0;
	thread->machine.kstackptr = NULL;
	thread->machine.wasm_flags &= ~WASM_THREAD_FRESH;
	return stack;
}

void
machine_stack_attach(thread_t thread, vm_offset_t stack)
{
	thread->kernel_stack = stack;
	thread->machine.kstackptr = stack_top(stack);
	thread_initialize_kernel_state(thread);
	/* the next switch to it starts it at thread_continue */
	thread->machine.wasm_flags |= WASM_THREAD_FRESH;
}

void
machine_stack_handoff(thread_t old, thread_t new)
{
	vm_offset_t stack = machine_stack_detach(old);

	new->kernel_stack = stack;
	new->machine.kstackptr = stack_top(stack);
	if (stack == old->reserved_stack) {
		assert(new->reserved_stack);
		old->reserved_stack = new->reserved_stack;
		new->reserved_stack = stack;
	}
	machine_set_current_thread(new);
	thread_initialize_kernel_state(new);
}

#pragma mark switch

thread_t
machine_switch_context(thread_t old, thread_continue_t continuation, thread_t new)
{
	thread_t retval;
	int is_new;

	if (old == new) {
		panic("machine_switch_context: switch to self %p", old);
	}
	is_new = (new->machine.wasm_flags & WASM_THREAD_FRESH) != 0;
	new->machine.wasm_flags &= ~WASM_THREAD_FRESH;
	new->machine.CpuDatap = old->machine.CpuDatap;

	wasm_current_thread = new;
	/*
	 * With a continuation, old resumes only through a new stack
	 * (machine_stack_attach or a handoff): the host can drop this one.
	 */
	retval = wasm_arch_switch(old, new, is_new, continuation != NULL);
	/* old runs again */
	wasm_current_thread = old;
	return retval;
}

/*
 * The first thread (kernel_bootstrap_thread): leave the boot stack for
 * good.  The host starts it on a new stack, as any fresh thread.
 */
void
machine_load_context(thread_t thread)
{
	thread->machine.wasm_flags &= ~WASM_THREAD_FRESH;
	wasm_current_thread = thread;
	wasm_arch_switch(THREAD_NULL, thread, 1, 1);
	panic("machine_load_context returned");
}

void
call_continuation(thread_continue_t continuation, void *parameter,
    wait_result_t wresult, boolean_t enable_interrupts)
{
	thread_t self = current_thread();

	if (self->machine.wasm_flags & WASM_THREAD_STACK_BASE) {
		/* already on a new stack: no frames to drop */
		self->machine.wasm_flags &= ~WASM_THREAD_STACK_BASE;
		__asm__ volatile ("" ::: "memory");
		if (enable_interrupts) {
			ml_set_interrupts_enabled(TRUE);
		}
		continuation(parameter, wresult);
		/* as Call_continuation's return address on arm64/x86: a kernel
		 * thread whose function returns terminates */
		thread_terminate(self);
		panic("continuation %p returned", continuation);
	}
	self->machine.continuation = continuation;
	self->machine.parameter = parameter;
	self->machine.cont_wresult = wresult;
	self->machine.wasm_flags |= WASM_THREAD_CALLCONT |
	    (enable_interrupts ? WASM_THREAD_CONT_INTR : 0);
	wasm_arch_switch(self, self, 1, 1);
	panic("call_continuation: stack not dropped");
}

/*
 * ret_from_fork (start.S) on a new Wasm stack, __stack_pointer at the top
 * of self's kernel stack: either a pending call_continuation(), or a thread
 * starting at thread_continue, as machine_stack_attach() set it up.
 */
void
wasm_thread_start(thread_t prev, thread_t self)
{
	wasm_current_thread = self;
	self->machine.wasm_flags |= WASM_THREAD_STACK_BASE;
	self->machine.wasm_flags &= ~WASM_THREAD_IN_LOOP;
	if (self->machine.wasm_flags & WASM_THREAD_CALLCONT) {
		boolean_t intr = (self->machine.wasm_flags & WASM_THREAD_CONT_INTR) != 0;
		thread_continue_t cont = self->machine.continuation;

		self->machine.wasm_flags &= ~(WASM_THREAD_CALLCONT | WASM_THREAD_CONT_INTR);
		self->machine.continuation = NULL;
		call_continuation(cont, self->machine.parameter,
		    self->machine.cont_wresult, intr);
	}
	thread_continue(prev);
}

#pragma mark threads

void
machine_thread_template_init(thread_t thr_template)
{
	(void)thr_template;
}

void
machine_thread_init(void)
{
}

ZONE_DEFINE_TYPE(user_ss_zone, "user save state", arm_context_t, ZC_NONE);
ZONE_DEFINE_TYPE(ads_zone, "arm debug state", arm_debug_state_t, ZC_NONE);

void
machine_thread_create(thread_t thread, task_t task, bool first_thread)
{
	if (!first_thread) {
		thread->machine.CpuDatap = NULL;
	}
	thread->machine.wasm_flags = 0;
	thread->machine.preemption_count = 0;
	thread->machine.cthread_self = 0;
	thread->machine.exception_trace_code = 0;
	thread->machine.continuation = NULL;
	thread->machine.DebugData = NULL;
	thread->machine.arm_machine_flags = 0;
	bzero(&thread->machine.uregs, sizeof(thread->machine.uregs));
	bzero(&thread->machine.perfctrl_state, sizeof(thread->machine.perfctrl_state));

	if (task != kernel_task) {
		/* only 64-bit user code: kwemu runs A64 */
		arm_context_t *ctx = zalloc_flags(user_ss_zone, Z_WAITOK | Z_ZERO | Z_NOFAIL);

		thread->machine.contextData = ctx;
		thread->machine.upcb = &ctx->ss;
		thread->machine.uNeon = &ctx->ns;
		ctx->ss.ash.flavor = ARM_SAVED_STATE64;
		ctx->ss.ash.count = ARM_SAVED_STATE64_COUNT;
		ctx->ns.nsh.flavor = ARM_NEON_SAVED_STATE64;
		ctx->ns.nsh.count = ARM_NEON_SAVED_STATE64_COUNT;
		thread->machine.wasm_flags |= WASM_THREAD_USER;
	} else {
		thread->machine.contextData = NULL;
		thread->machine.upcb = NULL;
		thread->machine.uNeon = NULL;
	}
}

void
machine_thread_destroy(thread_t thread)
{
	arm_context_t *ctx = thread->machine.contextData;

	thread->machine.contextData = NULL;
	thread->machine.upcb = NULL;
	thread->machine.uNeon = NULL;
	if (ctx) {
		zfree(user_ss_zone, ctx);
	}
	if (thread->machine.DebugData) {
		free_debug_state(thread->machine.DebugData);
		thread->machine.DebugData = NULL;
	}
}

kern_return_t
machine_thread_process_signature(thread_t thread, task_t task)
{
	(void)thread; (void)task;
	return KERN_SUCCESS;
}

kern_return_t
machine_thread_inherit_taskwide(thread_t thread, task_t parent_task)
{
	(void)thread; (void)parent_task;
	return KERN_SUCCESS;
}

kern_return_t
machine_thread_set_tsd_base(thread_t thread, mach_vm_offset_t tsd_base)
{
	if (get_threadtask(thread) == kernel_task) {
		return KERN_INVALID_ARGUMENT;
	}
	/* TPIDRRO_EL0 on hardware; MRS of it is emulated (wasm_user_loop) */
	thread->machine.cthread_self = tsd_base;
	return KERN_SUCCESS;
}

/* No hardware debug registers under kwemu: the state is kept, not loaded. */
void
arm_debug_set(arm_debug_state_t *debug_state)
{
	(void)debug_state;
}

void
arm_debug_set32(arm_debug_state_t *debug_state)
{
	(void)debug_state;
}

void
arm_debug_set64(arm_debug_state_t *debug_state)
{
	(void)debug_state;
}

user_addr_t
get_useraddr(void)
{
	return current_thread()->machine.uregs.pc;
}

bool
ml_addr_in_non_xnu_stack(uintptr_t addr)
{
	(void)addr;
	return false;
}

#pragma mark tasks

void
machine_task_init(task_t new_task, task_t parent_task, boolean_t memory_inherit)
{
	(void)new_task; (void)parent_task; (void)memory_inherit;
}

void
machine_task_terminate(task_t task)
{
	(void)task;
}

kern_return_t
machine_task_get_state(task_t task, int flavor, thread_state_t state,
    mach_msg_type_number_t *state_count)
{
	(void)task; (void)flavor; (void)state; (void)state_count;
	return KERN_INVALID_ARGUMENT;
}

kern_return_t
machine_task_set_state(task_t task, int flavor, thread_state_t state,
    mach_msg_type_number_t state_count)
{
	(void)task; (void)flavor; (void)state; (void)state_count;
	return KERN_INVALID_ARGUMENT;
}

kern_return_t
machine_task_process_signature(task_t task, uint32_t platform, uint32_t sdk,
    char const **error_msg)
{
	(void)task; (void)platform; (void)sdk; (void)error_msg;
	return KERN_SUCCESS;
}

kern_return_t
machine_task_get_kpc_info(task_t task, void *info)
{
	(void)task; (void)info;
	return KERN_NOT_SUPPORTED;
}
