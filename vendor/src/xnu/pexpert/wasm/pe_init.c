/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The platform expert of the wasm machine.  There is no boot loader: the
 * kernel makes its own boot_args (the host's command line, the size of
 * linear memory) and a small device tree (root, /chosen, /cpus/cpu0,
 * /defaults, /product) in the format iBoot hands over, so the MI device
 * tree code and IOKit find what they look for.  The console is the host's
 * stdout and stdin (wasi.c).  After pexpert/arm/pe_init.c, pe_kprintf.c.
 */
#include <pexpert/pexpert.h>
#include <pexpert/boot.h>
#include <pexpert/device_tree.h>
#include <pexpert/protos.h>
#include <kern/debug.h>
#include <kern/simple_lock.h>
#include <kern/startup.h>
#include <libkern/section_keywords.h>
#include <machine/machine_routines.h>
#include <wasm/wasi.h>
#include <console/serial_protos.h>

extern void _doprnt_log(const char *fmt, va_list *argp, void (*putc)(char), int radix);
extern unsigned int debug_boot_arg;

SECURITY_READ_ONLY_LATE(PE_state_t) PE_state;
SECURITY_READ_ONLY_LATE(uint32_t) PE_esdm_fuses = 0;
SECURITY_READ_ONLY_LATE(uint32_t) PE_vmm_present = 1;
SECURITY_READ_ONLY_LATE(volatile uint32_t) debug_enabled = FALSE;

clock_frequency_info_t gPEClockFrequencyInfo;

static boot_args wasm_boot_args;

typedef void (*PE_kputc_t)(char);
SECURITY_READ_ONLY_LATE(PE_kputc_t) PE_kputc;

SECURITY_READ_ONLY_LATE(bool) disable_serial_output = false;
SECURITY_READ_ONLY_LATE(bool) disable_kprintf_output = true;
SECURITY_READ_ONLY_LATE(bool) disable_iolog_serial_output = false;
SECURITY_READ_ONLY_LATE(bool) enable_dklog_serial_output = false;

extern void pe_init_debug(void);

#pragma mark device tree

/*
 * The flattened tree: a node is {nProperties, nChildren}, its properties
 * (32-byte name, length, value padded to 4), then its children.
 */
static uint8_t  dt_buf[8192] __attribute__((aligned(16)));
static size_t   dt_len;

static void *
dt_put(const void *p, size_t n)
{
	void *at = dt_buf + dt_len;

	if (dt_len + ((n + 3) & ~3UL) > sizeof(dt_buf)) {
		panic("wasm device tree too large");
	}
	if (p) {
		memcpy(at, p, n);
	} else {
		bzero(at, n);
	}
	dt_len += (n + 3) & ~3UL;
	return at;
}

static DeviceTreeNode *
dt_node(uint32_t nchildren)
{
	DeviceTreeNode n = { .nProperties = 0, .nChildren = nchildren };
	return dt_put(&n, sizeof(n));
}

static void
dt_prop(DeviceTreeNode *node, const char *name, const void *val, uint32_t len)
{
	DeviceTreeNodeProperty p;

	bzero(&p, sizeof(p));
	strlcpy(p.name, name, sizeof(p.name));
	p.length = len;
	dt_put(&p, sizeof(p));
	dt_put(val, len);
	node->nProperties++;
}

static void
dt_str(DeviceTreeNode *node, const char *name, const char *s)
{
	dt_prop(node, name, s, (uint32_t)strlen(s) + 1);
}

static void
dt_u32(DeviceTreeNode *node, const char *name, uint32_t v)
{
	dt_prop(node, name, &v, sizeof(v));
}

static void
dt_u64(DeviceTreeNode *node, const char *name, uint64_t v)
{
	dt_prop(node, name, &v, sizeof(v));
}

static void
wasm_build_device_tree(boot_args *args)
{
	DeviceTreeNode *n;
	uint8_t seed[256];                      /* EARLY_RANDOM_SEED_SIZE */

	dt_len = 0;

	n = dt_node(5);                         /* / */
	dt_str(n, "name", "device-tree");
	dt_str(n, "compatible", "wasm,unkernel");
	dt_str(n, "model", "WebAssembly1,1");
	dt_str(n, "target-type", "wasm");
	dt_str(n, "platform-name", "wasm");
	dt_u32(n, "#address-cells", 2);
	dt_u32(n, "#size-cells", 2);

	n = dt_node(0);                         /* /chosen */
	dt_str(n, "name", "chosen");
	dt_prop(n, "boot-args", args->CommandLine, (uint32_t)strlen(args->CommandLine) + 1);
	dt_u64(n, "dram-base", 0);
	dt_u64(n, "dram-size", args->memSize);
	dt_u32(n, "debug-enabled", 0);
	dt_str(n, "firmware-version", "unkernel");
	dt_str(n, "system-firmware-version", "unkernel");
	wasm_random(seed, sizeof(seed));
	dt_prop(n, "random-seed", seed, sizeof(seed));

	n = dt_node(1);                         /* /cpus */
	dt_str(n, "name", "cpus");
	dt_u32(n, "max_cpus", 1);
	n = dt_node(0);                         /* /cpus/cpu0 */
	dt_str(n, "name", "cpu0");
	dt_str(n, "device_type", "cpu");
	dt_str(n, "state", "running");
	dt_u32(n, "cpu-id", 0);
	dt_u32(n, "reg", 0);
	dt_u32(n, "timebase-frequency", 1000000000);
	dt_u32(n, "clock-frequency", 1000000000);

	n = dt_node(0);                         /* /defaults */
	dt_str(n, "name", "defaults");
	dt_u32(n, "vmm-present", 1);

	n = dt_node(0);                         /* /product */
	dt_str(n, "name", "product");
	dt_str(n, "product-name", "WebAssembly");
	dt_str(n, "product-description", "XNU on WebAssembly");

	n = dt_node(0);                         /* /arm-io: nothing behind it */
	dt_str(n, "name", "arm-io");
	dt_str(n, "device_type", "wasm-io");

	args->deviceTreeP = dt_buf;
	args->deviceTreeLength = (uint32_t)dt_len;
}

#pragma mark init

/*
 * Called first from wasm_init(), before anything else: the boot_args the
 * kernel would get from iBoot.
 */
boot_args *
PE_wasm_boot_args(uint64_t mem_size, uint64_t top_of_kernel)
{
	boot_args *args = &wasm_boot_args;

	args->Revision = kBootArgsRevision;
	args->Version = kBootArgsVersion2;
	args->virtBase = 0;
	args->physBase = 0;
	args->memSize = mem_size;
	args->memSizeActual = mem_size;
	args->topOfKernelData = top_of_kernel;
	wasm_cmdline(args->CommandLine, sizeof(args->CommandLine));
	wasm_build_device_tree(args);
	return args;
}

char *
PE_boot_args(void)
{
	return wasm_boot_args.CommandLine;
}

void
PE_init_platform(boolean_t vm_initialized, void *args)
{
	boot_args *ba = args;

	if (PE_state.initialized == FALSE) {
		PE_state.initialized = TRUE;
		PE_state.bootArgs = ba;
		PE_state.deviceTreeHead = ba->deviceTreeP;
		PE_state.deviceTreeSize = ba->deviceTreeLength;
		bzero(&PE_state.video, sizeof(PE_state.video));
	}
	if (!vm_initialized) {
		SecureDTInit(PE_state.deviceTreeHead, PE_state.deviceTreeSize);

		gPEClockFrequencyInfo.timebase_frequency_hz = 1000000000;
		gPEClockFrequencyInfo.bus_frequency_hz = 1000000000;
		gPEClockFrequencyInfo.cpu_frequency_hz = 1000000000;
		gPEClockFrequencyInfo.cpu_frequency_max_hz = 1000000000;
		gPEClockFrequencyInfo.cpu_frequency_min_hz = 1000000000;
		gPEClockFrequencyInfo.bus_clock_rate_hz = 1000000000;
		gPEClockFrequencyInfo.cpu_clock_rate_hz = 1000000000;
		gPEClockFrequencyInfo.dec_clock_rate_hz = 1000000000;
		gPEClockFrequencyInfo.prf_frequency_hz = 1000000000;
		gPEClockFrequencyInfo.prf_frequency_min_hz = 1000000000;
		gPEClockFrequencyInfo.prf_frequency_max_hz = 1000000000;
		gPEClockFrequencyInfo.timebase_frequency_num = 1000000000;
		gPEClockFrequencyInfo.timebase_frequency_den = 1;
		gPEClockFrequencyInfo.bus_to_cpu_rate_num = 1;
		gPEClockFrequencyInfo.bus_to_cpu_rate_den = 1;
		gPEClockFrequencyInfo.bus_to_dec_rate_num = 1;
		gPEClockFrequencyInfo.bus_to_dec_rate_den = 1;

		pe_init_debug();
	}
}

void
PE_init_cpu(void)
{
}

#pragma mark console

/* Console input from the host, filled when its IRQ bit arrives. */
#define WASM_CONS_RING 1024
static uint8_t  cons_ring[WASM_CONS_RING];
static uint32_t cons_head, cons_tail;

extern void cnputc_unbuffered(char);
extern void serial_keyboard_poll(void);
extern int thread_wakeup_prim(void *event, int one_thread, int result);

static void
wasm_cons_fill(void)
{
	uint8_t buf[256];
	size_t n;

	while (wasm_console_readable()) {
		n = wasm_console_read(buf, sizeof(buf));
		if (n == 0) {
			break;
		}
		for (size_t i = 0; i < n; i++) {
			if (cons_head - cons_tail < WASM_CONS_RING) {
				cons_ring[cons_head++ % WASM_CONS_RING] = buf[i];
			}
		}
	}
}

/*
 * Interrupt: input arrived.  Buffer it and wake the serial keyboard thread
 * (osfmk/console/serial_general.c), which feeds the tty through serial_getc.
 */
void
wasm_console_intr(void)
{
	wasm_cons_fill();
	if (cons_head != cons_tail) {
		thread_wakeup_prim((void *)serial_keyboard_poll, 0, 0 /* THREAD_AWAKENED */);
	}
}

int
serial_init(void)
{
	return 1;
}

void
serial_putc_options(char c, bool poll)
{
	(void)poll;
	wasm_console_write(&c, 1);
}

void
serial_putc(char c)
{
	wasm_console_write(&c, 1);
}

int
serial_getc(void)
{
	if (cons_head == cons_tail) {
		wasm_cons_fill();
	}
	if (cons_head == cons_tail) {
		return -1;
	}
	return cons_ring[cons_tail++ % WASM_CONS_RING];
}

void
serial_set_on_demand(bool on)
{
	(void)on;
}

static void
serial_putc_crlf(char c)
{
	static char line[256];
	static size_t len;

	if (c == '\n') {
		line[len++] = '\r';
		line[len++] = '\n';
	} else {
		line[len++] = c;
	}
	if (c == '\n' || len >= sizeof(line) - 2) {
		wasm_console_write(line, len);
		len = 0;
	}
}

__startup_func
static void
PE_init_kprintf(void)
{
	PE_kputc = serial_putc_crlf;
}
STARTUP(KPRINTF, STARTUP_RANK_FIRST, PE_init_kprintf);

static SIMPLE_LOCK_DECLARE(kprintf_lock, 0);

__attribute__((noinline, not_tail_called))
void
kprintf(const char *fmt, ...)
{
	va_list ap;
	boolean_t state;

	if (disable_serial_output || disable_kprintf_output || PE_kputc == NULL) {
		return;
	}
	va_start(ap, fmt);
	state = ml_set_interrupts_enabled(FALSE);
	simple_lock(&kprintf_lock, LCK_GRP_NULL);
	_doprnt_log(fmt, &ap, PE_kputc, 16);
	simple_unlock(&kprintf_lock);
	ml_set_interrupts_enabled(state);
	va_end(ap);
}

int
PE_initialize_console(PE_Video *info, int op)
{
	(void)info; (void)op;
	return 0;
}

void
PE_create_console(void)
{
	PE_initialize_console(&PE_state.video, kPETextMode);
}

int
PE_current_console(PE_Video *info)
{
	*info = PE_state.video;
	return 0;
}

void
PE_display_icon(unsigned int flags, const char *name)
{
	(void)flags; (void)name;
}

boolean_t
PE_get_hotkey(unsigned char key)
{
	(void)key;
	return FALSE;
}

int
PE_stub_poll_input(unsigned int options, char *c)
{
	int ch;

	(void)options;
	ch = serial_getc();
	*c = ch < 0 ? 0xff : (char)ch;
	return 0;
}

int (*PE_poll_input)(unsigned int options, char *c) = PE_stub_poll_input;

#pragma mark timebase, debug, panic

static timebase_callback_func gTimebaseCallback;

void
PE_register_timebase_callback(timebase_callback_func callback)
{
	gTimebaseCallback = callback;
	PE_call_timebase_callback();
}

void
PE_call_timebase_callback(void)
{
	struct timebase_freq_t timebase_freq;

	timebase_freq.timebase_num = gPEClockFrequencyInfo.timebase_frequency_num;
	timebase_freq.timebase_den = gPEClockFrequencyInfo.timebase_frequency_den;
	if (gTimebaseCallback) {
		gTimebaseCallback(&timebase_freq);
	}
}

uint32_t
PE_i_can_has_debugger(uint32_t *debug_flags)
{
	if (debug_flags) {
		*debug_flags = debug_boot_arg;
	}
	return debug_enabled;
}

boolean_t
PE_panic_debugging_enabled(void)
{
	return FALSE;
}

void
PE_mark_hwaccess(uint64_t thread)
{
	(void)thread;
}

void
PE_mark_hwaccess_data(uint8_t type, uint8_t size, uint64_t paddr)
{
	(void)type; (void)size; (void)paddr;
}

void
PE_init_panicheader(void)
{
}

void
PE_update_panicheader_nestedpanic(void)
{
}

void
PE_sync_panic_buffers(void)
{
}

uint32_t
PE_get_offset_into_panic_region(char *location)
{
	(void)location;
	return 0;
}

boolean_t
PE_reboot_on_panic(void)
{
	return FALSE;
}

void
PE_panic_hook(const char *str)
{
	/* the panic text has gone to the console already: make it fatal */
	(void)str;
}

vm_size_t
PE_init_socd_client(void)
{
	return 0;
}

void
PE_read_socd_client_buffer(vm_offset_t offset, void *out_buff, vm_size_t size)
{
	(void)offset;
	bzero(out_buff, size);
}

void
PE_write_socd_client_buffer(vm_offset_t offset, const void *in_buff, vm_size_t size)
{
	(void)offset; (void)in_buff; (void)size;
}

boolean_t
PE_device_is_simulated(void)
{
	return TRUE;
}

extern void zalloc_iokit_lockdown(void);

void
PE_lockdown_iokit(void)
{
	zalloc_iokit_lockdown();
	StartIOKitMatching();
}

void
PE_consistent_debug_inherit(void)
{
}

int
PE_consistent_debug_register(uint64_t record_id, uint64_t physaddr, uint64_t length)
{
	(void)record_id; (void)physaddr; (void)length;
	return 0;
}

int
PE_consistent_debug_enabled(void)
{
	return 0;
}

void
PE_init_iokit(void)
{
	PE_init_printf(TRUE);
	InitIOKit(PE_state.deviceTreeHead);
	ConfigureIOKit();
}
