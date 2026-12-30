/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Boot.  The host instantiates the module and calls _start (start.S), which
 * moves to the boot stack and calls wasm_init().  That follows arm_init():
 * per-CPU data, the platform expert, the first thread, early startup, the
 * physical map, the console, then kernel_bootstrap(), which never returns
 * (its last act is machine_load_context() of the bootstrap thread).
 *
 * Also the machine's memory layout and the variables the MI kernel expects
 * the machine layer to define (memory sizes, kernel image bounds, ...).
 */
#include <mach/mach_types.h>
#include <mach/vm_param.h>
#include <mach/machine.h>
#include <kern/clock.h>
#include <kern/cpu_data.h>
#include <kern/debug.h>
#include <kern/locks.h>
#include <kern/misc_protos.h>
#include <kern/processor.h>
#include <kern/startup.h>
#include <kern/thread.h>
#include <kern/timer_call.h>
#include <vm/pmap.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <pexpert/boot.h>
#include <wasm/cpu_data.h>
#include <wasm/cpu_data_internal.h>
#include <wasm/cpu_internal.h>
#include <wasm/misc_protos.h>
#include <wasm/wasi.h>
#include <console/serial_protos.h>

bool serial_console_enabled = false;
extern int disableConsoleOutput;

extern void machine_startup(boot_args *args);
extern boot_args *PE_wasm_boot_args(uint64_t mem_size, uint64_t top_of_kernel);
extern void rtclock_early_init(void);
extern void PE_init_cpu(void);
extern void kernel_bootstrap(void);
extern void clock_config(void);
extern void debug_log_init(void);

/* wasm-ld: the end of the image's static data (and of the boot stack) */
extern char __heap_base[];

#pragma mark memory

/* Memory sizes the VM and sysctl read (see osfmk/arm64/arm_vm_init.c). */
vm_offset_t     mem_size;
uint64_t        mem_actual;
uint64_t        max_mem;
uint64_t        max_mem_actual;
uint64_t        sane_size;
vm_offset_t     static_memory_end;

/* The kernel image: one segment at the bottom of linear memory, no slide. */
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernel_base;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernel_top;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernel_stext;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernel_etext;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernel_slide;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernel_slid_base;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernel_slid_top;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kext_base;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kext_top;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_prelink_stext;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_prelink_etext;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_prelink_sdata;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_prelink_edata;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_prelink_sinfo;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_prelink_einfo;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_slinkedit;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_elinkedit;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernel_builtinkmod_text;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernel_builtinkmod_text_end;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernelcache_base;
SECURITY_READ_ONLY_LATE(vm_offset_t) vm_kernelcache_top;
SECURITY_READ_ONLY_LATE(vm_offset_t) segPRELINKTEXTB;
SECURITY_READ_ONLY_LATE(unsigned long) segSizePRELINKTEXT;
SECURITY_READ_ONLY_LATE(vm_offset_t) segLINKB;
SECURITY_READ_ONLY_LATE(unsigned long) segSizeLINK;
SECURITY_READ_ONLY_LATE(unsigned long) gVirtBase;
SECURITY_READ_ONLY_LATE(unsigned long) gPhysBase;
SECURITY_READ_ONLY_LATE(unsigned long) gPhysSize;

/*
 * No Mach-O header: the kernel is a wasm module.  OSKext and the kernel
 * debugger look at this one; an empty header with the right magic.
 */
#include <mach-o/loader.h>
struct mach_header_64 _mh_execute_header = {
	.magic = MH_MAGIC_64,
	.cputype = CPU_TYPE_ARM64,
	.cpusubtype = CPU_SUBTYPE_ARM64_ALL,
	.filetype = MH_EXECUTE,
};

/*
 * Section bounds the image does not have (wasm-ld defines __start_X and
 * __stop_X only for sections that exist): empty.
 */
__attribute__((used)) char wasm_empty_static_if[0] __asm__("__start___BOOTDATA__static_if");
__attribute__((used)) char wasm_empty_static_if_end[0] __asm__("__stop___BOOTDATA__static_if");
__attribute__((used)) char wasm_seg_bootdata[0] __asm__("__wasm_segment_start__BOOTDATA");
__attribute__((used)) char wasm_seg_data[0] __asm__("__wasm_segment_start__DATA");
__attribute__((used)) char wasm_seg_data_const[0] __asm__("__wasm_segment_start__DATA_CONST");
__attribute__((used)) char wasm_seg_data_const_end[0] __asm__("__wasm_segment_end__DATA_CONST");

/* kdebug's early buffer, which arm carves out in data.s */
__attribute__((aligned(16 * 1024))) char kd_early_buffer[16 * 1024];

/* Lock timeouts, in mach_absolute_time units (ns), as on arm64 */
MACHINE_TIMEOUT_DEV_WRITEABLE(LockTimeOut, "lock", 250 * NSEC_PER_MSEC, MACHINE_TIMEOUT_UNIT_TIMEBASE, NULL);
machine_timeout_t LockTimeOutUsec;
MACHINE_TIMEOUT_DEV_WRITEABLE(TLockTimeOut, "ticket-lock", 125 * NSEC_PER_MSEC, MACHINE_TIMEOUT_UNIT_TIMEBASE, NULL);
TUNABLE_DEV_WRITEABLE(uint64_t, MutexSpin, "mutex-spin", 10 * NSEC_PER_USEC);
uint64_t        low_MutexSpin;
int64_t         high_MutexSpin;

int             debug_task;
boolean_t       restore_boot = FALSE;
const int       copysize_limit_panic = (64 * 1024 * 1024);
int             allow_data_exec = 0;    /* no-execute data on all architectures */
int             allow_stack_exec = 0;

static void *boot_initrd;
static uint64_t boot_initrd_size;

void *
wasm_boot_initrd(uint64_t *size)
{
	*size = boot_initrd_size;
	return boot_initrd;
}

static void *
wasm_initrd_reserve(size_t size)
{
	/* Leave room for pmap metadata and the rest of the kernel bootstrap. */
	uint64_t limit = MIN(mem_size / 2, UINT32_MAX);

	if (static_memory_end >= limit || size > limit - static_memory_end) {
		return NULL;
	}
	return (void *)static_memory_end;
}

static void
wasm_memory_init(boot_args *args)
{
	uint64_t memsize = args->memSize;
	uint32_t maxmem_mb = 0;

	if (PE_parse_boot_argn("maxmem", &maxmem_mb, sizeof(maxmem_mb)) &&
	    maxmem_mb != 0 && ((uint64_t)maxmem_mb << 20) < memsize) {
		memsize = (uint64_t)maxmem_mb << 20;
	}
	mem_size = (vm_offset_t)memsize;
	mem_actual = memsize;
	max_mem = memsize;
	max_mem_actual = memsize;
	sane_size = memsize;

	vm_kernel_base = 0;
	vm_kernel_stext = 0;
	vm_kernel_etext = 0;
	vm_kernel_top = round_page((vm_offset_t)__heap_base);
	vm_kernel_slid_base = vm_kernel_base;
	vm_kernel_slid_top = vm_kernel_top;
	vm_kernel_slide = 0;
	vm_kext_base = vm_kernel_top;
	vm_kext_top = vm_kernel_top;
	vm_kernelcache_base = vm_kernel_base;
	vm_kernelcache_top = vm_kernel_top;
	static_memory_end = vm_kernel_top;
	gVirtBase = 0;
	gPhysBase = 0;
	gPhysSize = memsize;

	/* Keep the archive below the VM's first available page for kwramfs. */
	boot_initrd = wasm_load_initrd(&boot_initrd_size, wasm_initrd_reserve);
	static_memory_end += round_page(boot_initrd_size);
	pmap_bootstrap(static_memory_end);
}

static void
wasm_lock_timeouts(void)
{
	os_atomic_store(&LockTimeOutUsec, os_atomic_load(&LockTimeOut, relaxed) / NSEC_PER_USEC, relaxed);
	low_MutexSpin = MutexSpin;
	high_MutexSpin = -1;
}

#pragma mark boot

/* The host's linear memory: all of it is RAM. */
static uint64_t
wasm_memory_bytes(void)
{
	return (uint64_t)__builtin_wasm_memory_size(0) * 65536;
}

/* "[step]" lines on the console before printf works (boot-arg-free) */
static const bool wasm_boot_trace = true;

__attribute__((noreturn)) void
wasm_init(void)
{
	boot_args *args;
	thread_t thread;

#define BOOTMARK(s) do { \
	if (wasm_boot_trace) { \
		const char mark[] = "[" s "]\r\n"; \
		wasm_console_write(mark, sizeof(mark) - 1); \
	} \
} while (0)
	BOOTMARK("wasm_init");
	args = PE_wasm_boot_args(wasm_memory_bytes(), round_page((uint64_t)(uintptr_t)__heap_base));

	cpu_data_init(&BootCpuData);
	BOOTMARK("cpu_data_init");
	PE_init_platform(FALSE, args);
	BOOTMARK("PE_init_platform");

	/* seed the early DRBG from /chosen/random-seed (arm64: arm_vm_init) */
	(void)early_random();

	thread = thread_bootstrap();
	BOOTMARK("thread_bootstrap");
	thread->machine.CpuDatap = &BootCpuData;
	machine_set_current_thread(thread);
	thread->machine.preemption_count = 0;

	cpu_bootstrap();
	BOOTMARK("cpu_bootstrap");
	rtclock_early_init();
	BOOTMARK("rtclock_early_init");
	kernel_startup_bootstrap();
	BOOTMARK("kernel_startup_bootstrap");
	timer_call_init();
	BOOTMARK("timer_call_init");
	cpu_init();
	BOOTMARK("cpu_init");
	processor_bootstrap();
	BOOTMARK("processor_bootstrap");

	wasm_memory_init(args);
	BOOTMARK("wasm_memory_init");
	wasm_lock_timeouts();
	BOOTMARK("wasm_lock_timeouts");

	kernel_startup_initialize_upto(STARTUP_SUB_KPRINTF);
	BOOTMARK("kernel_startup_initialize_upto");

	/* The host's console is the serial port: input and output by default. */
	serialmode = SERIALMODE_OUTPUT | SERIALMODE_INPUT;
	(void)PE_parse_boot_argn("serial", &serialmode, sizeof(serialmode));
	if (serialmode & SERIALMODE_OUTPUT) {
		serial_console_enabled = true;
		(void)switch_to_serial_console();
		disableConsoleOutput = FALSE;
	}

	PE_create_console();
	BOOTMARK("PE_create_console");
	PE_init_printf(FALSE);
	BOOTMARK("PE_init_printf");
	printf("wasm: %llu MiB of memory, kernel image %llu KiB\n",
	    (unsigned long long)(mem_size >> 20), (unsigned long long)(vm_kernel_top >> 10));
	PE_init_platform(TRUE, &BootCpuData);
	BOOTMARK("PE_init_platform");
	cpu_timebase_init(TRUE);
	BOOTMARK("cpu_timebase_init");
	PE_init_cpu();
	BOOTMARK("PE_init_cpu");

	machine_startup(args);
	__builtin_unreachable();
}

void
machine_conf(void)
{
	machine_info.memory_size = (uint32_t)MIN(mem_size, 0x80000000ULL);
	machine_info.max_mem = max_mem;
	machine_info.max_cpus = 1;
	machine_info.physical_cpu_max = 1;
	machine_info.logical_cpu_max = 1;
	machine_info.physical_cpu = 1;
	machine_info.logical_cpu = 1;
}

void
machine_startup(__unused boot_args *args)
{
	machine_conf();
	kernel_bootstrap();
	/* NOTREACHED */
}

void
machine_init(void)
{
	debug_log_init();
	clock_config();
}

void
machine_callstack(uintptr_t *buf, vm_size_t callstack_max)
{
	bzero(buf, callstack_max * sizeof(*buf));
}

unsigned int
ml_get_machine_mem(void)
{
	return (unsigned int)MIN(mem_size, 0xffffffffULL);
}

uint64_t
ml_get_time_since_reset(void)
{
	return mach_absolute_time();
}

char *
machine_boot_info(char *buf, vm_size_t size)
{
	if (size) {
		*buf = '\0';
	}
	return buf;
}

