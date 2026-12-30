/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * User mode.  A thread in user space is a thread running wasm_user_loop()
 * on its own Wasm stack: load the saved AArch64 state into kwemu, run
 * guest code until an event, store the state back, and handle the event
 * as osfmk/arm64/sleh.c handles the matching exception (SVC: Unix and Mach
 * system calls; aborts: vm_fault; undefined instructions, breakpoints and
 * misalignment: Mach exceptions).  Interrupts are polled: kwemu stops on a
 * host interrupt (irq_pending) or when its instruction budget, the timer
 * tick, runs out.
 *
 * The saved state is arm64's (thread->machine.upcb, uNeon), which the MI
 * and BSD code read and write (thread_get_state, sendsig, unix_syscall);
 * kwemu's struct kw_regs is only a staging copy while guest code runs.
 *
 * thread_exception_return() never returns.  Handlers called from the loop
 * return to it normally (unix_syscall, mach_syscall, vm_fault); a call
 * from inside the loop (exception_triage, thread_syscall_return) restarts
 * the loop on a new Wasm stack with call_continuation(), dropping the old
 * frames, and a call from a continuation (already at the base of a new
 * stack) runs the loop in place.
 */
#include <mach/mach_types.h>
#include <mach/exception_types.h>
#include <mach/vm_param.h>
#include <kern/ast.h>
#include <kern/policy_internal.h>
#include <arm/machdep_call.h>
#include <kern/exception.h>
#include <kern/misc_protos.h>
#include <kern/thread.h>
#include <kern/task.h>
#include <kern/zalloc.h>
#include <vm/pmap.h>
#include <vm/vm_kern_xnu.h>
#include <vm/vm_map_xnu.h>
#include <vm/vm_fault_xnu.h>
#include <machine/machine_routines.h>
#include <arm64/proc_reg.h>
#include <wasm/cpu_data.h>
#include <wasm/cpu_data_internal.h>
#include <wasm/misc_protos.h>
#include <wasm/kw_emu.h>
#include <wasm/wasi.h>
#include <sys/kdebug.h>

#ifndef MACH_ARM_TRAP_ABSTIME
#define MACH_ARM_TRAP_ABSTIME   -3
#define MACH_ARM_TRAP_CONTTIME  -4
#endif

extern void unix_syscall(struct arm_saved_state *regs, thread_t thread, void *proc);
extern void mach_syscall(struct arm_saved_state *state);
extern void current_cached_proc_cred_update(void);
extern void *get_bsdthreadtask_info(thread_t);
extern uint64_t mach_continuous_time(void);

/* Guest instructions between two timer polls (about a millisecond or two). */
#define WASM_USER_BUDGET        200000

static uint64_t wasm_user_isa;
static TUNABLE(bool, wasm_trace_user, "wasm_trace_user", false);
extern int proc_selfpid(void);



/* Reserve the emulator's large contiguous arena before the VM starts. */
__startup_func static void
wasm_kw_cpu_init(void)
{
	struct kw_cpu *cpu = pmap_steal_memory(KW_CPU_SIZE, PAGE_SIZE);
	kw_cpu_init(cpu);
	cpu->phys_base = 0;
	cpu->irq_pending = &wasm_host_irqs;
	wasm_user_isa = kw_set_isa(cpu, kw_isa_supported());
	wasm_kw_cpu = cpu;
	kprintf("wasm: kwemu ABI %u, ISA features 0x%llx\n", kw_abi_version(), wasm_user_isa);
}
STARTUP(PMAP_STEAL, STARTUP_RANK_MIDDLE, wasm_kw_cpu_init);

uint64_t
wasm_user_isa_features(void)
{
	return wasm_user_isa;
}

#pragma mark state

static void
state_to_kw(thread_t thread, struct kw_regs *r)
{
	arm_saved_state64_t *ss = saved_state64(thread->machine.upcb);
	arm_neon_saved_state64_t *ns = &thread->machine.uNeon->ns_64;

	for (int i = 0; i < 29; i++) {
		r->x[i] = ss->x[i];
	}
	r->x[29] = ss->fp;
	r->x[30] = ss->lr;
	r->sp = ss->sp;
	r->pc = ss->pc;
	r->nzcv = ss->cpsr & 0xf0000000u;
	r->fpsr = ns->fpsr;
	r->fpcr = ns->fpcr;
	memcpy(r->v, ns->v.q, sizeof(r->v));
}

static void
kw_to_state(thread_t thread, const struct kw_regs *r)
{
	arm_saved_state64_t *ss = saved_state64(thread->machine.upcb);
	arm_neon_saved_state64_t *ns = &thread->machine.uNeon->ns_64;

	for (int i = 0; i < 29; i++) {
		ss->x[i] = r->x[i];
	}
	ss->fp = r->x[29];
	ss->lr = r->x[30];
	ss->sp = r->sp;
	ss->pc = r->pc;
	ss->cpsr = (ss->cpsr & ~0xf0000000u) | (r->nzcv & 0xf0000000u);
	ns->fpsr = r->fpsr;
	ns->fpcr = r->fpcr;
	memcpy(ns->v.q, r->v, sizeof(r->v));
}

#pragma mark events

static void
user_svc(thread_t thread, arm_saved_state_t *state)
{
	int trap_no = get_saved_state_svc_number(state);

	thread->iotier_override = THROTTLE_LEVEL_NONE;

	if (trap_no == (int)PLATFORM_SYSCALL_TRAP_NO) {
		switch ((uint32_t)get_saved_state_reg(state, 3)) {
		case 2:         /* set cthread */
			thread_set_cthread_self(get_saved_state_reg(state, 0));
			break;
		case 3:         /* get cthread */
			set_user_saved_state_reg(state, 0, thread_get_cthread_self());
			break;
		default:
			break;
		}
		return;
	}

	current_cached_proc_cred_update();

	if (trap_no < 0) {
		switch (trap_no) {
		case MACH_ARM_TRAP_ABSTIME:
			saved_state64(state)->x[0] = mach_absolute_time();
			return;
		case MACH_ARM_TRAP_CONTTIME:
			saved_state64(state)->x[0] = mach_continuous_time();
			return;
		}
		thread->syscalls_mach++;
		mach_syscall(state);
	} else {
		thread->syscalls_unix++;
		unix_syscall(state, thread, get_bsdthreadtask_info(thread));
	}
}

__attribute__((noreturn)) static void
user_exception(arm_saved_state_t *state, exception_type_t exc,
    mach_exception_data_type_t code, mach_exception_data_type_t subcode,
    uint64_t far, uint32_t esr)
{
	mach_exception_data_type_t codes[2] = { code, subcode };

	printf("[wasm-exc] pid=%d exc=%u code=%lld subcode=%lld pc=0x%llx lr=0x%llx\n",
	    proc_selfpid(), exc, (long long)code, (long long)subcode,
	    (unsigned long long)saved_state64(state)->pc,
	    (unsigned long long)saved_state64(state)->lr);
	if (wasm_trace_user) {
		printf("[u %d] exception exc=%u code=%lld subcode=%lld pc=0x%llx lr=0x%llx sp=0x%llx x16=%lld\n",
		    proc_selfpid(), exc, (long long)code, (long long)subcode,
		    (unsigned long long)saved_state64(state)->pc,
		    (unsigned long long)saved_state64(state)->lr,
		    (unsigned long long)saved_state64(state)->sp,
		    (long long)saved_state64(state)->x[16]);
		printf("[regs2] x0=0x%llx x1=0x%llx x8=0x%llx x9=0x%llx x16=0x%llx\n",
		    (unsigned long long)saved_state64(state)->x[0],
		    (unsigned long long)saved_state64(state)->x[1],
		    (unsigned long long)saved_state64(state)->x[8],
		    (unsigned long long)saved_state64(state)->x[9],
		    (unsigned long long)saved_state64(state)->x[16]);
		uint64_t dumpbase = saved_state64(state)->x[22];
		for (int di = 0; di < 8; di++) {
			uint64_t q = 0;
			if (copyin((user_addr_t)(dumpbase + di * 8), &q, sizeof(q)) != 0) break;
			printf("[mem] +0x%x = 0x%llx\n", di * 8, (unsigned long long)q);
		}
		printf("[regs] x1=0x%llx x19=0x%llx x20=0x%llx x21=0x%llx x22=0x%llx x23=0x%llx fp=0x%llx\n",
		    (unsigned long long)saved_state64(state)->x[1],
		    (unsigned long long)saved_state64(state)->x[19],
		    (unsigned long long)saved_state64(state)->x[20],
		    (unsigned long long)saved_state64(state)->x[21],
		    (unsigned long long)saved_state64(state)->x[22],
		    (unsigned long long)saved_state64(state)->x[23],
		    (unsigned long long)saved_state64(state)->fp);
		uint64_t fp = saved_state64(state)->fp;
		for (int bi = 0; bi < 16 && fp >= 0x10000; bi++) {
			uint64_t nfp = 0, blr = 0;
			if (copyin((user_addr_t)fp, &nfp, sizeof(nfp)) != 0) break;
			if (copyin((user_addr_t)(fp + 8), &blr, sizeof(blr)) != 0) break;
			printf("[bt] #%d fp=0x%llx lr=0x%llx\n", bi, (unsigned long long)fp, (unsigned long long)blr);
			if (nfp <= fp || (nfp & 7) != 0) break;
			fp = nfp;
		}
	}
	saved_state64(state)->far = far;
	saved_state64(state)->esr = esr;
	exception_triage(exc, codes, 2);
	__builtin_unreachable();
}

static void
user_fault(thread_t thread, arm_saved_state_t *state, const struct kw_event *ev)
{
	vm_map_t map = thread->map;
	vm_map_offset_t va = ev->addr;
	vm_prot_t prot;
	uint32_t esr;
	kern_return_t kr;

	switch (ev->access) {
	case KW_ACCESS_WRITE:
		prot = VM_PROT_READ | VM_PROT_WRITE;
		esr = (ESR_EC_DABORT_EL0 << ESR_EC_SHIFT) | ISS_DA_WNR;
		break;
	case KW_ACCESS_EXEC:
		prot = VM_PROT_EXECUTE;
		esr = ESR_EC_IABORT_EL0 << ESR_EC_SHIFT;
		break;
	default:
		prot = VM_PROT_READ;
		esr = ESR_EC_DABORT_EL0 << ESR_EC_SHIFT;
		break;
	}

	/* referenced/modified tracking, and the shared region's tables */
	if (wasm_pmap_fast_fault(map->pmap, va, ev->access == KW_ACCESS_WRITE ? VM_PROT_WRITE : prot)) {
		return;
	}
	if (wasm_pmap_nest_fault(map->pmap, va)) {
		return;
	}
	kr = vm_fault(map, vm_map_trunc_page(va, PAGE_MASK), prot, FALSE,
	    VM_KERN_MEMORY_NONE, THREAD_ABORTSAFE, NULL, 0);
	if (kr == KERN_SUCCESS || kr == KERN_ABORTED) {
		return;
	}
	if (kr != KERN_SUCCESS && kr != KERN_ABORTED) {
		arm_saved_state64_t *ss = saved_state64(state);
		printf("[wasm-fault] pid=%d kr=%d access=%d va=0x%llx pc=0x%llx lr=0x%llx\n",
		    proc_selfpid(), kr, ev->access, (unsigned long long)va,
		    (unsigned long long)ss->pc, (unsigned long long)ss->lr);
		printf("[wasm-fault] sp=0x%llx fp=0x%llx x0=0x%llx x1=0x%llx x2=0x%llx x3=0x%llx x8=0x%llx x9=0x%llx x10=0x%llx x11=0x%llx x12=0x%llx x13=0x%llx x19=0x%llx x20=0x%llx x21=0x%llx\n",
		    (unsigned long long)ss->sp, (unsigned long long)ss->fp,
		    (unsigned long long)ss->x[0], (unsigned long long)ss->x[1],
		    (unsigned long long)ss->x[2], (unsigned long long)ss->x[3],
		    (unsigned long long)ss->x[8], (unsigned long long)ss->x[9],
		    (unsigned long long)ss->x[10], (unsigned long long)ss->x[11],
		    (unsigned long long)ss->x[12], (unsigned long long)ss->x[13],
		    (unsigned long long)ss->x[19], (unsigned long long)ss->x[20],
		    (unsigned long long)ss->x[21]);
	}
	user_exception(state, EXC_BAD_ACCESS,
	    kr == KERN_PROTECTION_FAILURE ? KERN_PROTECTION_FAILURE : KERN_INVALID_ADDRESS,
	    va, va, esr);
}

/*
 * EL0 system registers kwemu does not have.  TPIDRRO_EL0 holds the TSD
 * base, the generic timer counts nanoseconds (timebase 1 GHz).
 */
static bool
user_emulate(thread_t thread, arm_saved_state_t *state, uint32_t insn)
{
	unsigned rt = insn & 0x1f;
	uint64_t v;

	switch (insn & ~0x1fu) {
	case 0xd53bd060:        /* mrs xt, tpidrro_el0 */
		v = thread->machine.cthread_self;
		break;
	case 0xd53be000:        /* mrs xt, cntfrq_el0 */
		v = NSEC_PER_SEC;
		break;
	case 0xd53be020:        /* mrs xt, cntpct_el0 */
	case 0xd53be040:        /* mrs xt, cntvct_el0 */
	case 0xd53be0a0:        /* mrs xt, cntpctss_el0 */
	case 0xd53be0c0:        /* mrs xt, cntvctss_el0 */
		v = mach_absolute_time();
		break;
	default:
		return false;
	}
	if (rt != 31) {
		set_user_saved_state_reg(state, rt, v);
	}
	set_user_saved_state_pc(state, get_saved_state_pc(state) + 4);
	return true;
}

static void
user_event(thread_t thread, arm_saved_state_t *state, const struct kw_event *ev, uint32_t kind)
{
	uint32_t insn = (uint32_t)ev->insn;

	if (wasm_trace_user) {
		printf("[u %d] ev %u pc 0x%llx x16 %lld addr 0x%llx\n", proc_selfpid(), kind,
		    (unsigned long long)saved_state64(state)->pc, (long long)saved_state64(state)->x[16],
		    (unsigned long long)ev->addr);
	}
	switch (kind) {
	case KW_EV_BUDGET:
	case KW_EV_INTERRUPT:
		/* taken when interrupts are enabled again */
		return;
	case KW_EV_SYSCALL:
		user_svc(thread, state);
		return;
	case KW_EV_FAULT:
		user_fault(thread, state, ev);
		return;
	case KW_EV_ILLEGAL:
		if (user_emulate(thread, state, insn)) {
			return;
		}
		user_exception(state, EXC_BAD_INSTRUCTION, EXC_ARM_UNDEFINED, insn,
		    ev->addr, (ESR_EC_UNCATEGORIZED << ESR_EC_SHIFT) | ESR_IL);
	case KW_EV_BREAKPOINT:
		user_exception(state, EXC_BREAKPOINT, EXC_ARM_BREAKPOINT, insn,
		    ev->addr, (ESR_EC_BRK_AARCH64 << ESR_EC_SHIFT) | (insn >> 5 & 0xffff));
	case KW_EV_MISALIGNED:
		user_exception(state, EXC_BAD_ACCESS, EXC_ARM_DA_ALIGN, ev->addr,
		    ev->addr, ESR_EC_PC_ALIGN << ESR_EC_SHIFT);
	default:
		panic("wasm: unknown kwemu event %u", kind);
	}
}

#pragma mark the loop

__attribute__((noreturn)) void
wasm_user_loop(void)
{
	thread_t thread = current_thread();

	thread->machine.wasm_flags |= WASM_THREAD_IN_LOOP;
	thread->machine.wasm_flags &= ~WASM_THREAD_STACK_BASE;

	for (;;) {
		struct kw_regs *regs = &thread->machine.uregs;
		arm_saved_state_t *state = thread->machine.upcb;
		struct kw_cpu *cpu = wasm_kw_cpu;
		uint32_t kind;

		/* the return-to-user path of arm64's exception return */
		ml_set_interrupts_enabled(FALSE);
		while (ast_peek(AST_ALL) != AST_NONE) {
			ast_taken_user();
			ml_set_interrupts_enabled(FALSE);
		}

		pmap_switch(thread->map->pmap, thread);
		state_to_kw(thread, regs);
		kw_clear_reservation(cpu);
		cpu->budget = WASM_USER_BUDGET;
		kind = kw_run(cpu, regs);
		struct kw_event event = cpu->ev;
		kw_to_state(thread, regs);

		ml_set_interrupts_enabled(TRUE);
		user_event(thread, state, &event, kind);
	}
}

static void
wasm_user_return_cont(void *param, wait_result_t wresult)
{
	(void)param; (void)wresult;
	wasm_user_loop();
}

void
thread_exception_return(void)
{
	thread_t thread = current_thread();

	if (thread->machine.wasm_flags & WASM_THREAD_IN_LOOP) {
		/* inside the loop's frames: start over on a new stack */
		thread->machine.wasm_flags &= ~WASM_THREAD_IN_LOOP;
		thread->machine.wasm_flags &= ~WASM_THREAD_STACK_BASE;
		call_continuation(wasm_user_return_cont, NULL, THREAD_AWAKENED, FALSE);
	}
	wasm_user_loop();
}

void
thread_bootstrap_return(void)
{
	thread_exception_return();
}

void
thread_syscall_return(kern_return_t ret)
{
	thread_t thread = current_thread();
	arm_saved_state_t *state = thread->machine.upcb;

	saved_state64(state)->x[0] = ret;
	thread_exception_return();
}

/* TPIDRRO_EL0, kept in the thread (osfmk/arm/machdep_call.c) */
kern_return_t
thread_set_cthread_self(vm_address_t self)
{
	return machine_thread_set_tsd_base(current_thread(), self);
}

vm_address_t
thread_get_cthread_self(void)
{
	return current_thread()->machine.cthread_self;
}
