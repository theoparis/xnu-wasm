/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Machine-layer entry points the wasm machine has nothing behind: no
 * kernel debugger (KDP), no performance counters (kperf), no hypervisor
 * guest calls, no cache maintenance, no 32-bit user state, no proprietary
 * libraries (firehose, the WKdm compressor, the profiler runtime).  Each
 * returns what "absent" or "unsupported" means to its caller.
 *
 * Deliberately without kernel headers: the types are the Wasm ones the
 * callers use (int: i32, pointers and 64-bit values: i64), which is what
 * a signature mismatch would trap on.
 */
#include <stdint.h>
#include <stddef.h>

typedef uint64_t ptr_t;

/* libfirehose_kernel (os_log's buffer): no buffer, tracepoints dropped */
ptr_t __firehose_buffer_create(ptr_t size) { (void)size; return 0; }
void __firehose_buffer_tracepoint_flush(ptr_t vat, uint64_t vatid) { (void)vat; (void)vatid; }
ptr_t __firehose_buffer_tracepoint_reserve(uint64_t stamp, int stream, int pubsize, int privsize, ptr_t privptr)
{ (void)stamp; (void)stream; (void)pubsize; (void)privsize; (void)privptr; return 0; }
int __firehose_kernel_configuration_valid(int chunk_count, int io_pages) { (void)chunk_count; (void)io_pages; return 1; }
int __firehose_merge_updates(uint64_t update) { (void)update; return 0; }

/* compiler-rt profile runtime (code coverage), not built in */
uint64_t __llvm_profile_get_size_for_buffer_internal(ptr_t a, ptr_t b, ptr_t c, ptr_t d, ptr_t e, ptr_t f,
    ptr_t g, ptr_t h, ptr_t i, ptr_t j, ptr_t k, ptr_t l)
{ (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; (void)g; (void)h; (void)i; (void)j; (void)k; (void)l; return 0; }
int __llvm_profile_write_buffer_internal(ptr_t a, ptr_t b, ptr_t c, ptr_t d, ptr_t e, ptr_t f, ptr_t g, ptr_t h, ptr_t i)
{ (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; (void)g; (void)h; (void)i; return -1; }

/* WKdm (the compressor's page codec, arm64 assembly): every page is
 * incompressible, so nothing is ever decompressed */
int WKdm_compress_new(ptr_t src, ptr_t dst, ptr_t scratch, int bytes)
{ (void)src; (void)dst; (void)scratch; (void)bytes; return -1; }
extern void panic(const char *, ...) __attribute__((noreturn));
void WKdm_decompress_new(ptr_t src, ptr_t dst, ptr_t scratch, int bytes)
{ (void)src; (void)dst; (void)scratch; (void)bytes; panic("WKdm_decompress_new: no compressed pages on wasm"); }

/* kernel debugger over the network */
ptr_t kdp_get_interface(void) { return 0; }
void kdp_set_ip_and_mac_addresses(ptr_t ip, ptr_t mac) { (void)ip; (void)mac; }
void kdp_set_gateway_mac(ptr_t mac) { (void)mac; }
void kdp_raise_exception(int exception, int code, int subcode, ptr_t state)
{ (void)exception; (void)code; (void)subcode; (void)state; }
uint64_t kdp_vtophys(ptr_t pmap, uint64_t va) { (void)pmap; (void)va; return 0; }

/* panic reporting: the console has it all */
void paniclog_flush(void) { }
void SavePanicInfo(ptr_t message, ptr_t panic_data, uint64_t panic_options, ptr_t panic_initiator)
{ (void)message; (void)panic_data; (void)panic_options; (void)panic_initiator; }
void print_curr_backtrace(void) { }
int machine_trace_thread64(ptr_t thread, ptr_t tracepos, ptr_t tracebound, int nframes, ptr_t flags)
{ (void)thread; (void)tracepos; (void)tracebound; (void)nframes; (void)flags; return 0; }
int kernel_text_contains(uint64_t addr) { (void)addr; return 0; }
void patch_low_glo_vm_page_info(ptr_t a, ptr_t b, int c) { (void)a; (void)b; (void)c; }

/* user core dumps registered by user space */
int kern_register_userspace_coredump(ptr_t task, ptr_t name, int flags) { (void)task; (void)name; (void)flags; return 45 /* ENOTSUP */; }
int kern_unregister_userspace_coredump(ptr_t task) { (void)task; return 45; }
int coredumpok(ptr_t map, uint64_t va) { (void)map; (void)va; return 0; }

/* kperf, CLPC and thread groups */
int kperf_is_sampling(void) { return 0; }
void kperf_reset(void) { }
void kptimer_running_setup(uint64_t deadline, uint64_t now) { (void)deadline; (void)now; }
void machine_perfcontrol_running_timer_expire(uint64_t now, int flags, int cpu, ptr_t timeout_ticks)
{ (void)now; (void)flags; (void)cpu; (void)timeout_ticks; }
void machine_thread_group_init(ptr_t tg) { (void)tg; }
void machine_thread_group_deinit(ptr_t tg) { (void)tg; }
void machine_thread_group_flags_update(ptr_t tg, int flags) { (void)tg; (void)flags; }
void machine_thread_group_blocked(ptr_t a, ptr_t b, int c, ptr_t d) { (void)a; (void)b; (void)c; (void)d; }
void machine_thread_group_unblocked(ptr_t a, ptr_t b, int c, ptr_t d) { (void)a; (void)b; (void)c; (void)d; }
void machine_work_interval_notify(ptr_t thread, ptr_t args) { (void)thread; (void)args; }

/* hypervisor guest calls: not a VM guest */
int hvg_is_hcall_available(int code) { (void)code; return 0; }
int hvg_hcall_trigger_dump(ptr_t vmcore, int format) { (void)vmcore; (void)format; return 1 /* unsupported */; }
int hvg_hcall_get_mabs_offset(ptr_t off) { (void)off; return 1; }
int hvg_hcall_get_bootsessionuuid(ptr_t uuid) { (void)uuid; return 1; }

/* caches: memory is coherent */
void dcache_incoherent_io_flush64(uint64_t pa, int count) { (void)pa; (void)count; }
void dcache_incoherent_io_store64(uint64_t pa, int count) { (void)pa; (void)count; }
void ml_static_if_flush_icache(void) { }

/* one CPU, no clusters, no lockdown hardware */
void init_ast_check(ptr_t processor) { (void)processor; }
void ml_delay_on_yield(void) { }
uint64_t ml_get_conttime_wake_time(void) { return 0; }
void ml_map_cpus_to_clusters(ptr_t table) { *(uint8_t *)(uintptr_t)table = 0; }
void ml_task_post_signature_processing_hook(ptr_t task) { (void)task; }
void ml_panic_on_invalid_new_cpsr(ptr_t state, int cpsr) { (void)state; (void)cpsr; }
uint64_t ml_io_map_unmappable(uint64_t pa, uint64_t size, int flags) { (void)pa; (void)size; (void)flags; return 0; }
int user_timebase_type(void) { return 0; /* USER_TIMEBASE_NONE: mach_absolute_time traps */ }
int user_cont_hwclock_allowed(void) { return 0; }
int ml_thread_is64bit(ptr_t thread) { (void)thread; return 1; }

/* 32-bit user state: kwemu runs A64 only */
void saved_state_to_thread_state32(ptr_t ss, ptr_t ts) { (void)ss; (void)ts; }
void thread_state32_to_saved_state(ptr_t ts, ptr_t ss) { (void)ts; (void)ss; }

/* pmap hooks of other machines */
uint64_t pmap_release_pages_fast(void) { return 0; }
void pmap_set_shared_region(ptr_t grand, ptr_t subord, uint64_t vstart, uint64_t size)
{ (void)grand; (void)subord; (void)vstart; (void)size; }
void pmap_trim(ptr_t grand, ptr_t subord, uint64_t vstart, uint64_t size)
{ (void)grand; (void)subord; (void)vstart; (void)size; }
void mapping_adjust(void) { }
void mapping_free_prime(void) { }

/*
 * config/*.exports aliases kexts link against (wasm-ld has no aliases);
 * the libpthread kext calls these by name.
 */
extern ptr_t kalloc_type_impl_external(ptr_t kt_view, uint32_t flags);
extern void kfree_type_impl_external(ptr_t kt_view, ptr_t ptr);

ptr_t
kalloc_type_impl(ptr_t kt_view, uint32_t flags)
{
	return kalloc_type_impl_external(kt_view, flags);
}

void
kfree_type_impl(ptr_t kt_view, ptr_t ptr)
{
	kfree_type_impl_external(kt_view, ptr);
}
