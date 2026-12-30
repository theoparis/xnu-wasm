/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Machine routines with something to do on wasm (the ones with nothing to
 * do are in stubs.c): CPU identification, the "allow invalid" ticket-lock
 * reservation arm64 and x86_64 write in assembly, lockdown, and the VM's reserved regions.
 */
#include <mach/mach_types.h>
#include <kern/locks.h>
#include <kern/ticket_lock.h>
#include <kern/thread.h>
#include <kern/misc_protos.h>
#include <vm/pmap.h>
#include <vm/vm_map_xnu.h>
#include <machine/atomic.h>
#include <machine/machine_routines.h>
#include <arm/cpuid.h>
#include <arm/cpu_capabilities.h>
#include <wasm/cpu_data_internal.h>

#pragma mark CPU identification

/* kwemu: an ARMv8.0-A EL0 with FP and AdvSIMD; implementer 0 (software) */
static arm_cpu_info_t wasm_cpuid = {
	.arm_info = {
		.arm_implementor = 0,
		.arm_variant = 0,
		.arm_arch = 0xf,        /* see the ID registers */
		.arm_part = 0,
		.arm_rev = 0,
	},
};

arm_cpu_info_t *
cpuid_info(void)
{
	return &wasm_cpuid;
}

int
cpuid_get_cpufamily(void)
{
	return CPUFAMILY_UNKNOWN;
}

int
cpuid_get_cpusubfamily(void)
{
	return CPUSUBFAMILY_UNKNOWN;
}

#pragma mark locks

/*
 * Take a ticket on a lock that may be freed memory (smr, zalloc): nothing
 * faults on wasm (the kernel maps all of memory), so the "recovery" of the
 * assembly versions is just the valid bit.
 */
hw_lck_ticket_t
hw_lck_ticket_reserve_orig_allow_invalid(hw_lck_ticket_t *lck)
{
	hw_lck_ticket_t o, n;

	o.lck_value = os_atomic_load(&lck->lck_value, relaxed);
	do {
		if (!o.lck_valid) {
			return (hw_lck_ticket_t){ .lck_value = 0 };
		}
		n = o;
		n.nticket++;
	} while (!os_atomic_cmpxchgv(&lck->lck_value, o.lck_value, n.lck_value,
	    &o.lck_value, acquire));
	return o;
}

#pragma mark threads

extern thread_t wasm_current_thread;

boolean_t
machine_thread_on_core(thread_t thread)
{
	return thread == wasm_current_thread;
}

#pragma mark VM

void
mapping_set_mod(ppnum_t pn)
{
	pmap_set_modify(pn);
}

/* the commpage nesting range, as arm64 reserves it */
static const struct vm_reserved_region wasm_reserved_regions[] = {
	{
		.vmrr_name = "commpage nesting",
		.vmrr_addr = _COMM_PAGE64_NESTING_START,
		.vmrr_size = _COMM_PAGE64_NESTING_SIZE,
	},
};

size_t
ml_get_vm_reserved_regions(bool vm_is64bit, const struct vm_reserved_region **regions)
{
	if (vm_is64bit) {
		*regions = wasm_reserved_regions;
		return sizeof(wasm_reserved_regions) / sizeof(wasm_reserved_regions[0]);
	}
	*regions = NULL;
	return 0;
}

/*
 * No read-only regions or kernel-integrity hardware to lock: IOKit starts
 * matching (pexpert's PE_lockdown_iokit) once the BSD layer calls it.
 */
void
machine_lockdown(void)
{
}

#pragma mark panic

extern int vsnprintf(char *, size_t, const char *, va_list);
extern void wasm_panic_exit(const char *msg) __attribute__((noreturn));
extern size_t wasm_console_write(const void *buf, size_t len);

/*
 * First thing panic() does on the machine layer: the message straight to
 * the host's stderr, then exit (WASI 253).  There is no debugger to trap
 * into and nothing that could take a panic log; printf may not work yet
 * (or be what panicked).
 */
void
ml_panic_trap_to_debugger(const char *panic_format_str, va_list *panic_args,
    unsigned int reason, void *ctx, uint64_t panic_options_mask,
    unsigned long panic_caller, const char *panic_initiator)
{
	static char buf[1024];
	static int nested;
	int n;

	(void)reason; (void)ctx; (void)panic_options_mask; (void)panic_initiator;
	if (nested++) {
		wasm_panic_exit("panic: nested panic");
	}
	n = snprintf(buf, sizeof(buf), "\npanic(caller %p): ", (void *)panic_caller);
	if (panic_format_str && n > 0 && (size_t)n < sizeof(buf)) {
		if (panic_args) {
			va_list ap;
			va_copy(ap, *panic_args);
			vsnprintf(buf + n, sizeof(buf) - n, panic_format_str, ap);
			va_end(ap);
		} else {
			strlcpy(buf + n, panic_format_str, sizeof(buf) - n);
		}
	}
	wasm_panic_exit(buf);
}
