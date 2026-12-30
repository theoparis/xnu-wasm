/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The wasm kernel's per-CPU data.  There is one CPU (cpu 0); interrupts are
 * host IRQ bits polled at fixed points (see wasm/irq.c), so the "interrupt
 * enabled" state is a flag, not a processor mode.
 */
#ifndef _WASM_CPU_DATA_INTERNAL_H_
#define _WASM_CPU_DATA_INTERNAL_H_

#include <mach_assert.h>
#include <kern/assert.h>
#include <kern/kern_types.h>
#include <kern/mpqueue.h>
#include <kern/percpu.h>
#include <kern/processor.h>
#include <pexpert/pexpert.h>
#include <arm/cpu_topology.h>
#include <machine/thread.h>

typedef struct rtclock_timer {
	mpqueue_head_t                  queue;
	uint64_t                        deadline;
	uint32_t                        is_set:1,
	    has_expired:1,
	:0;
} rtclock_timer_t;

typedef struct cpu_data {
	unsigned short                  cpu_number;
	unsigned short                  cpu_flags;
	int                             cpu_type;
	int                             cpu_subtype;
	int                             cpu_threadtype;
	vm_offset_t                     istackptr;
	thread_t                        cpu_active_thread;
	processor_t                     cpu_processor;
	uint64_t                        cpu_base_timebase;
	uint64_t                        cpu_decrementer_deadline;   /* host-clock deadline (abs time), 0 = none */
	rtclock_timer_t                 rtclock_timer;
	uint64_t                        rtcPop;
	void                            *cpu_int_state;             /* non-NULL inside an interrupt */
	boolean_t                       interrupts_enabled;
	ast_t                           cpu_pending_ast;
	boolean_t                       cpu_running;
	uint64_t                        idle_timer_deadline;
	void                            *idle_timer_refcon;
	idle_timer_t                    idle_timer_notify;
	uint64_t                        cpu_idle_latency;

	uint64_t                        cpu_idle_pop;
	cluster_type_t                  cpu_cluster_type;
	uint32_t                        cpu_cluster_id;
} cpu_data_t;

extern cpu_data_t                       BootCpuData;
extern cpu_data_t                       *cpu_datap(int cpu);
extern cpu_data_t                       *cpu_data_alloc(boolean_t is_boot);
extern void                             cpu_data_init(cpu_data_t *cpu_data_ptr);

#endif /* _WASM_CPU_DATA_INTERNAL_H_ */
