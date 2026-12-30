/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The one CPU of the wasm kernel: per-CPU data, the current thread,
 * preemption, the interrupt flag, and the machine-dependent ml_* queries.
 * After osfmk/arm/cpu_common.c, preemption_disable.c and
 * machine_routines_common.c.
 *
 * "Interrupts" are the host's bits in wasm_host_irqs and the timer
 * deadline.  Nothing can interrupt Wasm code, so they are taken at the
 * points where the kernel lets them in: when it enables interrupts, when
 * guest code stops (kwemu returns), and in the idle loop.
 */
#include <mach/mach_types.h>
#include <kern/timer_call.h>
#include <kern/timer_queue.h>
#include <mach/machine.h>
#include <kern/ast.h>
#include <kern/cpu_data.h>
#include <kern/cpu_number.h>
#include <kern/kern_types.h>
#include <kern/misc_protos.h>
#include <kern/machine.h>
#include <kern/percpu.h>
#include <kern/processor.h>
#include <kern/sched_prim.h>
#include <kern/startup.h>
#include <kern/thread.h>
#include <kern/timer_queue.h>
#include <machine/machine_routines.h>
#include <machine/commpage.h>
#include <wasm/cpu_data.h>
#include <wasm/cpu_data_internal.h>
#include <wasm/cpu_internal.h>
#include <wasm/machine_cpu.h>
#include <wasm/misc_protos.h>
#include <wasm/wasi.h>
#include <pexpert/pexpert.h>
#include <IOKit/IOPlatformExpert.h>

/* The running thread (a "tp" register). */
thread_t wasm_current_thread;

cpu_data_t BootCpuData;
unsigned int real_ncpus = 1;

SECURITY_READ_ONLY_LATE(struct percpu_base) percpu_base;

thread_t
current_thread(void)
{
	return current_thread_fast();
}

void
machine_set_current_thread(thread_t thread)
{
	wasm_current_thread = thread;
	if (thread->machine.CpuDatap == NULL) {
		thread->machine.CpuDatap = &BootCpuData;
	}
}

#pragma mark per-CPU data

/* One CPU: the per-CPU section itself is CPU 0's copy. */
vm_offset_t
current_percpu_base(void)
{
	return 0;
}

vm_offset_t
other_percpu_base(int cpu)
{
	(void)cpu;
	return 0;
}

__startup_func
static void
cpu_data_startup_init(void)
{
	percpu_base.size = percpu_section_size();
	percpu_base.start = VM_MAX_KERNEL_ADDRESS;
}
STARTUP(PMAP_STEAL, STARTUP_RANK_FIRST, cpu_data_startup_init);

void
cpu_data_init(cpu_data_t *cdp)
{
	cdp->cpu_number = 0;
	cdp->cpu_flags = 0;
	cdp->cpu_type = CPU_TYPE_ARM64;
	cdp->cpu_subtype = CPU_SUBTYPE_ARM64E;
	cdp->cpu_threadtype = CPU_THREADTYPE_NONE;
	cdp->cpu_active_thread = THREAD_NULL;
	cdp->cpu_pending_ast = AST_NONE;
	cdp->cpu_running = TRUE;
	timer_call_queue_init(&cdp->rtclock_timer.queue);
	cdp->rtclock_timer.deadline = EndOfAllTime;
	cdp->rtcPop = EndOfAllTime;
	cdp->interrupts_enabled = FALSE;
	cdp->cpu_cluster_type = CLUSTER_TYPE_SMP;
	cdp->cpu_cluster_id = 0;
	cdp->cpu_processor = PERCPU_GET_MASTER(processor);
}

cpu_data_t *
cpu_datap(int cpu)
{
	(void)cpu;
	return &BootCpuData;
}

cpu_data_t *
cpu_data_alloc(boolean_t is_boot_cpu)
{
	if (!is_boot_cpu) {
		panic("wasm: one CPU only");
	}
	return &BootCpuData;
}

processor_t
current_processor(void)
{
	return PERCPU_GET_MASTER(processor);
}

processor_t
cpu_to_processor(int cpu)
{
	(void)cpu;
	return current_processor();
}

int
cpu_number(void)
{
	return 0;
}

int
cpu_cluster_id(void)
{
	return 0;
}

ast_t *
ast_pending(void)
{
	return &getCpuDatap()->cpu_pending_ast;
}

cpu_type_t
cpu_type(void)
{
	return CPU_TYPE_ARM64;
}

cpu_subtype_t
cpu_subtype(void)
{
	return CPU_SUBTYPE_ARM64E;
}

cpu_threadtype_t
cpu_threadtype(void)
{
	return CPU_THREADTYPE_NONE;
}

cpu_type_t
slot_type(int slot_num)
{
	(void)slot_num;
	return cpu_type();
}

cpu_subtype_t
slot_subtype(int slot_num)
{
	(void)slot_num;
	return cpu_subtype();
}

cpu_threadtype_t
slot_threadtype(int slot_num)
{
	(void)slot_num;
	return cpu_threadtype();
}

void
cpu_bootstrap(void)
{
}

void
cpu_init(void)
{
	cpu_data_t *cdp = getCpuDatap();

	cdp->cpu_type = CPU_TYPE_ARM64;
	cdp->cpu_subtype = CPU_SUBTYPE_ARM64E;
	cdp->cpu_running = TRUE;
}

void
cpu_timebase_init(boolean_t from_boot)
{
	(void)from_boot;
}

void
cpu_start(int cpu)
{
	if (cpu == 0) {
		cpu_machine_init();
	}
}

void
cpu_exit_wait(int cpu)
{
	(void)cpu;
}

void
cpu_sleep(void)
{
}

kern_return_t
cpu_control(int slot_num, processor_info_t info, unsigned int count)
{
	(void)slot_num; (void)info; (void)count;
	return KERN_FAILURE;
}

kern_return_t
cpu_info_count(processor_flavor_t flavor, unsigned int *count)
{
	switch (flavor) {
	case PROCESSOR_CPU_STAT:
		*count = PROCESSOR_CPU_STAT_COUNT;
		return KERN_SUCCESS;
	case PROCESSOR_CPU_STAT64:
		*count = PROCESSOR_CPU_STAT64_COUNT;
		return KERN_SUCCESS;
	default:
		*count = 0;
		return KERN_FAILURE;
	}
}

kern_return_t
cpu_info(processor_flavor_t flavor, int slot_num, processor_info_t info,
    unsigned int *count)
{
	(void)slot_num;
	switch (flavor) {
	case PROCESSOR_CPU_STAT: {
		if (*count < PROCESSOR_CPU_STAT_COUNT) {
			return KERN_FAILURE;
		}
		bzero(info, sizeof(struct processor_cpu_stat));
		*count = PROCESSOR_CPU_STAT_COUNT;
		return KERN_SUCCESS;
	}
	case PROCESSOR_CPU_STAT64: {
		if (*count < PROCESSOR_CPU_STAT64_COUNT) {
			return KERN_FAILURE;
		}
		bzero(info, sizeof(struct processor_cpu_stat64));
		*count = PROCESSOR_CPU_STAT64_COUNT;
		return KERN_SUCCESS;
	}
	default:
		return KERN_FAILURE;
	}
}

void
cpu_machine_init(void)
{
	cpu_data_t *cdp = getCpuDatap();

	cdp->cpu_running = TRUE;
	ml_init_interrupt();
}

#pragma mark preemption

static OS_NOINLINE void
kernel_preempt_check(void)
{
	if (!BootCpuData.interrupts_enabled) {
		return;
	}
	BootCpuData.interrupts_enabled = FALSE;
	if (getCpuDatap()->cpu_pending_ast & AST_URGENT) {
		ast_taken_kernel();
	}
	BootCpuData.interrupts_enabled = TRUE;
}

void
_disable_preemption(void)
{
	current_thread()->machine.preemption_count++;
}

void
_disable_preemption_without_measurements(void)
{
	current_thread()->machine.preemption_count++;
}

void
_enable_preemption(void)
{
	thread_t thread = current_thread();
	unsigned int count = thread->machine.preemption_count;

	if (__improbable(count == 0)) {
		panic("Preemption count underflow");
	}
	thread->machine.preemption_count = --count;
	if (count == 0 && __improbable(getCpuDatap()->cpu_pending_ast & AST_URGENT)) {
		kernel_preempt_check();
	}
}

unsigned int
get_preemption_level_for_thread(thread_t thread)
{
	return thread->machine.preemption_count;
}

int
get_preemption_level(void)
{
	return (int)get_preemption_level_for_thread(current_thread());
}

void
abandon_preemption_disable_measurement(void)
{
}

#pragma mark interrupts

boolean_t
ml_get_interrupts_enabled(void)
{
	return BootCpuData.interrupts_enabled;
}

boolean_t
ml_set_interrupts_enabled(boolean_t enable)
{
	boolean_t old = BootCpuData.interrupts_enabled;

	if (enable && !old) {
		BootCpuData.interrupts_enabled = TRUE;
		/* what arrived while they were off */
		if (__improbable(wasm_interrupts_pending())) {
			wasm_take_interrupts(FALSE);
		}
		/* as on arm, after an interrupt in the kernel: preempt if asked */
		if (get_preemption_level() == 0 &&
		    (getCpuDatap()->cpu_pending_ast & AST_URGENT)) {
			kernel_preempt_check();
		}
	} else {
		BootCpuData.interrupts_enabled = enable ? TRUE : FALSE;
	}
	return old;
}

boolean_t
ml_set_interrupts_enabled_with_debug(boolean_t enable, boolean_t debug)
{
	(void)debug;
	return ml_set_interrupts_enabled(enable);
}

boolean_t
ml_early_set_interrupts_enabled(boolean_t enable)
{
	return ml_set_interrupts_enabled(enable);
}

boolean_t
ml_at_interrupt_context(void)
{
	return BootCpuData.cpu_int_state != NULL;
}

vm_offset_t
ml_stack_remaining(void)
{
	uintptr_t sp = (uintptr_t)__builtin_frame_address(0);
	vm_offset_t base = current_thread()->kernel_stack;

	if (base == 0 || sp < base || sp >= base + kernel_stack_size) {
		return kernel_stack_size;
	}
	return sp - base;
}

void
ml_init_interrupt(void)
{
}

void
ml_cause_interrupt(void)
{
}

bool
ml_did_interrupt_userspace(void)
{
	return false;
}

void
ml_install_interrupt_handler(void *nub, int source, void *target,
    IOInterruptHandler handler, void *refCon)
{
	(void)nub; (void)source; (void)target; (void)handler; (void)refCon;
}

/*
 * Pending: a host bit, or a due timer.  Taken with interrupts off, as on
 * hardware; is_user_context says whether guest code was stopped for them.
 */
bool
wasm_interrupts_pending(void)
{
	return wasm_host_irqs != 0 || wasm_timer_due();
}

extern void wasm_console_intr(void);

void
wasm_take_interrupts(unsigned int is_user_context)
{
	cpu_data_t *cdp = getCpuDatap();
	boolean_t istate = BootCpuData.interrupts_enabled;
	uint32_t irqs;

	BootCpuData.interrupts_enabled = FALSE;
	cdp->cpu_int_state = (void *)1;
	current_thread()->machine.preemption_count++;

	irqs = __atomic_exchange_n(&wasm_host_irqs, 0, __ATOMIC_SEQ_CST);
	if (irqs & (1U << WASM_IRQ_CONSOLE)) {
		wasm_console_intr();
	}
	if (wasm_timer_due()) {
		rtclock_intr(is_user_context);
	}

	current_thread()->machine.preemption_count--;
	cdp->cpu_int_state = NULL;
	BootCpuData.interrupts_enabled = istate;
}

#pragma mark idle

/*
 * The idle thread's wait: sleep in the host (poll_oneoff) until the next
 * timer deadline or a host event, then take what arrived.
 */
void
machine_idle(void)
{
	boolean_t istate = ml_set_interrupts_enabled(FALSE);

	if (!wasm_interrupts_pending() && !(getCpuDatap()->cpu_pending_ast & AST_URGENT)) {
		wasm_idle(wasm_timer_wait_ns());
	}
	ml_set_interrupts_enabled(istate);
	if (!istate && wasm_interrupts_pending()) {
		wasm_take_interrupts(FALSE);
	}
}

void
machine_track_platform_idle(boolean_t entry)
{
	(void)entry;
}

void
machine_signal_idle(processor_t processor)
{
	(void)processor;
}

void
machine_signal_idle_deferred(processor_t processor)
{
	(void)processor;
}

void
machine_signal_idle_cancel(processor_t processor)
{
	(void)processor;
}

void
cause_ast_check(processor_t processor)
{
	(void)processor;
}

void
cause_maintenance_ipi(int cpu)
{
	(void)cpu;
}

#pragma mark ml_ queries

unsigned int
ml_get_cpu_count(void)
{
	return 1;
}

unsigned int
ml_get_cluster_count(void)
{
	return 1;
}

int
ml_get_boot_cpu_number(void)
{
	return 0;
}

int
ml_get_max_cpu_number(void)
{
	return 0;
}

int
ml_early_cpu_max_number(void)
{
	return 0;
}

int
ml_get_max_cluster_number(void)
{
	return 0;
}

unsigned int
ml_get_cpu_types(void)
{
	return 1U << CLUSTER_TYPE_SMP;
}

unsigned int
ml_get_cpu_number_type(cluster_type_t cluster_type, bool logical, bool available)
{
	(void)logical; (void)available;
	return cluster_type == CLUSTER_TYPE_SMP ? 1 : 0;
}

void
ml_set_max_cpus(unsigned int max_cpus)
{
	(void)max_cpus;
}

unsigned int
ml_wait_max_cpus(void)
{
	return 1;
}

void
ml_cpu_get_info_type(ml_cpu_info_t *ml_cpu_info, cluster_type_t cluster_type)
{
	(void)cluster_type;
	bzero(ml_cpu_info, sizeof(*ml_cpu_info));
	ml_cpu_info->vector_unit = 1;
	ml_cpu_info->cache_line_size = 64;
	ml_cpu_info->l1_icache_size = 64 * 1024;
	ml_cpu_info->l1_dcache_size = 64 * 1024;
	ml_cpu_info->l2_settings = 1;
	ml_cpu_info->l2_cache_size = 4 * 1024 * 1024;
	ml_cpu_info->l3_settings = 0;
	ml_cpu_info->l3_cache_size = 0xFFFFFFFF;
}

void
ml_cpu_get_info(ml_cpu_info_t *ml_cpu_info)
{
	ml_cpu_get_info_type(ml_cpu_info, CLUSTER_TYPE_SMP);
}

unsigned int
ml_cpu_cache_sharing(unsigned int level, cluster_type_t cluster_type,
    bool include_all_cpu_types)
{
	(void)cluster_type; (void)include_all_cpu_types;
	return level == 0 ? 0 : 1;
}

void
ml_get_cluster_type_name(cluster_type_t cluster_type, char *name, size_t name_size)
{
	(void)cluster_type;
	strlcpy(name, "Standard", name_size);
}

void
ml_cpu_up_update_counts(int cpu_id)
{
	(void)cpu_id;
}

void
ml_cpu_down_update_counts(int cpu_id)
{
	(void)cpu_id;
}

void
ml_cpu_up(void)
{
}

void
ml_cpu_down(void)
{
}

void
ml_cpu_begin_state_transition(int cpu_id)
{
	(void)cpu_id;
}

void
ml_cpu_end_state_transition(int cpu_id)
{
	(void)cpu_id;
}

void
ml_cpu_power_enable(int cpu_id)
{
	(void)cpu_id;
}

void
ml_cpu_power_disable(int cpu_id)
{
	(void)cpu_id;
}

static boolean_t ml_quiescing;

void
ml_set_is_quiescing(boolean_t quiescing)
{
	ml_quiescing = quiescing;
}

boolean_t
ml_is_quiescing(void)
{
	return ml_quiescing;
}

uint64_t
ml_get_booter_memory_size(void)
{
	return 0;
}

void
ml_get_power_state(boolean_t *icp, boolean_t *pidlep)
{
	*icp = ml_at_interrupt_context();
	*pidlep = FALSE;
}

uint64_t
ml_gpu_stat(thread_t t)
{
	(void)t;
	return 0;
}

boolean_t
ml_device_is_prod_fused(void)
{
	return FALSE;
}

ml_page_protection_t
ml_page_protection_type(void)
{
	return 0;
}

boolean_t
ml_timer_forced_evaluation(void)
{
	return FALSE;
}

void
ml_timer_evaluate(void)
{
}

void
ml_fp_save_area_prealloc(void)
{
}

boolean_t
machine_timeout_suspended(void)
{
	return FALSE;
}

void
machine_max_runnable_latency(uint64_t bg_max_latency, uint64_t default_max_latency,
    uint64_t realtime_max_latency)
{
	(void)bg_max_latency; (void)default_max_latency; (void)realtime_max_latency;
}

int
machine_csv(cpuvn_e cve)
{
	(void)cve;
	return 0;
}

void
machine_tecs(thread_t thr)
{
	(void)thr;
}

void
machine_cpu_reinit(void *machine_param)
{
	(void)machine_param;
}

void
consider_machine_collect(void)
{
}

void
consider_machine_adjust(void)
{
}

void
thread_tell_urgency(thread_urgency_t urgency, uint64_t rt_period,
    uint64_t rt_deadline, uint64_t sched_latency, thread_t nthread)
{
	(void)urgency; (void)rt_period; (void)rt_deadline; (void)sched_latency; (void)nthread;
}

void
machine_thread_going_on_core(thread_t new_thread, thread_urgency_t urgency,
    uint64_t sched_latency, uint64_t same_pri_latency, uint64_t timestamp)
{
	(void)new_thread; (void)urgency; (void)sched_latency; (void)same_pri_latency; (void)timestamp;
}

void
machine_thread_going_off_core(thread_t old_thread, boolean_t thread_terminating,
    uint64_t last_dispatch, boolean_t thread_runnable)
{
	(void)old_thread; (void)thread_terminating; (void)last_dispatch; (void)thread_runnable;
}

boolean_t
machine_thread_on_core_allow_invalid(thread_t thread)
{
	return thread == current_thread();
}

void
machine_switch_perfcontrol_context(perfcontrol_event event, uint64_t timestamp,
    uint32_t flags, uint64_t new_thread_same_pri_latency, thread_t old, thread_t new)
{
	(void)event; (void)timestamp; (void)flags; (void)new_thread_same_pri_latency;
	(void)old; (void)new;
}

void
machine_switch_perfcontrol_state_update(perfcontrol_event event, uint64_t timestamp,
    uint32_t flags, thread_t thread)
{
	(void)event; (void)timestamp; (void)flags; (void)thread;
}

thread_t
machine_processor_shutdown(thread_t thread, void (*doshutdown)(processor_t),
    processor_t processor)
{
	(void)thread; (void)doshutdown; (void)processor;
	panic("wasm: machine_processor_shutdown");
}

void
halt_all_cpus(boolean_t reboot)
{
	printf("%s\n", reboot ? "rebooting" : "halted");
	wasm_halt(reboot ? 1 : 0);
}

void
halt_cpu(void)
{
	halt_all_cpus(FALSE);
}
