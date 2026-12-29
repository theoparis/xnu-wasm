// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Kernel-side symbols required by the real XNU C sources in vendor/build/xnu-c.o.
//! Single-CPU wasm64 port: locks are no-ops, memory comes from the kernel heap,
//! time comes from the host clock, diagnostics go to the host console.
//! Signatures match the wasm64 imports emitted by clang for XNU 12377.

const std = @import("std");
const kernel = @import("kernel.zig");

var dummy_thread: [4096]u8 align(16) = @splat(0);
var dummy_proc: [8192]u8 align(16) = @splat(0);
var dummy_cred: [512]u8 align(16) = @splat(0);
var dummy_zone: [256]u8 align(16) = @splat(0);
export var startup_phase: u32 = 4; // KERNEL_STARTUP_COMPLETE-ish
export var percpu_u64_zone: ?*anyopaque = @ptrCast(&dummy_zone);
export var KHEAP_DATA_PRIVATE: ?*anyopaque = null;

fn cLog(s: []const u8) void {
    kernel.host.log(s.ptr, s.len);
}

export fn panic(a: i64, b: i64) callconv(.c) void {
    _ = b;
    cLog("xnu: panic(");
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{x}", .{@as(u64, @bitCast(a))}) catch "?";
    cLog(s);
    cLog(")\n");
    kernel.host.exit(1);
}

export fn printf(fmt: [*:0]const u8, ...) callconv(.c) c_int {
    const len = std.mem.len(fmt);
    kernel.host.log(fmt, len);
    return @intCast(len);
}

export fn snprintf(buf: [*]u8, size: usize, fmt: [*:0]const u8, ...) callconv(.c) c_int {
    const len = std.mem.len(fmt);
    const n = @min(len, if (size > 0) size - 1 else 0);
    @memcpy(buf[0..n], fmt[0..n]);
    if (size > 0) buf[n] = 0;
    return @intCast(len);
}

export fn scnprintf(buf: [*]u8, size: usize, fmt: [*:0]const u8, ...) callconv(.c) c_int {
    return snprintf(buf, size, fmt);
}

export fn secure_memset(dst: ?[*]u8, val: c_int, n: usize) callconv(.c) ?[*]u8 {
    if (dst) |p| @memset(p[0..n], @intCast(val));
    return dst;
}

fn allocMem(size: usize) ?*anyopaque {
    const aligned = std.mem.alignForward(usize, if (size == 0) 16 else size, 16);
    const buf = kernel.heap.alignedAlloc(u8, .fromByteUnits(16), aligned) catch return null;
    return @ptrCast(buf.ptr);
}

// (i64,i64,i64,i32,i64) -> void
export fn kalloc_ext(_: ?*anyopaque, size: usize, _: ?*anyopaque, _: u32, out: ?*anyopaque) callconv(.c) void {
    if (out) |p| {
        const slot: *align(1) ?*anyopaque = @ptrCast(p);
        slot.* = allocMem(size);
    }
}
export fn kfree_ext(_: ?*anyopaque, _: ?*anyopaque, _: usize) callconv(.c) void {}
export fn zalloc_percpu(_: ?*anyopaque, size: u32) callconv(.c) ?*anyopaque {
    return allocMem(size);
}
export fn zalloc_percpu_permanent(_: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    return allocMem(size);
}
export fn zalloc_permanent_tag(size: usize, _: u64, _: u32) callconv(.c) ?*anyopaque {
    return allocMem(size);
}
export fn zfree_percpu(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {}
export fn zpercpu_count() callconv(.c) c_int {
    return 1;
}
export fn get_zones_collectable_bytes() callconv(.c) u64 {
    return 0;
}

export fn _disable_preemption() callconv(.c) void {}
export fn _enable_preemption() callconv(.c) void {}
export fn cpu_number() callconv(.c) c_int {
    return 0;
}
export fn cpu_type() callconv(.c) c_int {
    return 0x0100_000c;
} // CPU_TYPE_ARM64
export fn current_thread() callconv(.c) ?*anyopaque {
    return @ptrCast(&dummy_thread);
}
export fn current_proc() callconv(.c) ?*anyopaque {
    return @ptrCast(&dummy_proc);
}
export fn thread_tid(_: ?*anyopaque) callconv(.c) u64 {
    return 1;
}
export fn thread_block(_: i64) callconv(.c) c_int {
    return 0;
}
export fn assert_wait(_: u64, _: c_int) callconv(.c) c_int {
    return 0;
}
export fn wakeup(_: u64) callconv(.c) void {}
export fn wakeup_all_with_inheritor(_: u64, _: c_int) callconv(.c) c_int {
    return 0;
}
export fn msleep(_: ?*anyopaque, _: u64, _: c_int, _: [*:0]const u8, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn get_thread_lock_count(_: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn hw_wait_while_equals64(_: *const u64, _: u64) callconv(.c) u64 {
    return 0;
}

export fn lck_mtx_init(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {}
export fn lck_mtx_lock(_: ?*anyopaque) callconv(.c) void {}
export fn lck_mtx_unlock(_: ?*anyopaque) callconv(.c) void {}
export fn lck_mtx_sleep_with_inheritor(_: ?*anyopaque, _: c_int, _: ?*anyopaque, _: ?*anyopaque, _: c_int, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn lck_spin_init(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {}
export fn lck_spin_lock(_: ?*anyopaque) callconv(.c) void {}
export fn lck_spin_try_lock(_: ?*anyopaque) callconv(.c) c_int {
    return 1;
}
export fn lck_spin_unlock(_: ?*anyopaque) callconv(.c) void {}
export fn lck_grp_startup_init() callconv(.c) void {}
export fn lck_mtx_startup_init() callconv(.c) void {}
export fn lck_spin_startup_init() callconv(.c) void {}
export fn kheap_startup_init() callconv(.c) void {}
export fn zone_view_startup_init() callconv(.c) void {}
export fn kernel_startup_tunable_init() callconv(.c) void {}

fn abTime() u64 {
    return kernel.host.clock();
}
export fn clock_absolutetime_interval_to_deadline(_: u64, out: ?*anyopaque) callconv(.c) void {
    if (out) |p| {
        const v: *align(1) u64 = @ptrCast(p);
        v.* = abTime();
    }
}
export fn clock_interval_to_absolutetime_interval(_: u32, _: u32, out: ?*anyopaque) callconv(.c) void {
    if (out) |p| {
        const v: *align(1) u64 = @ptrCast(p);
        v.* = 1_000_000_000;
    }
}
export fn clock_interval_to_deadline(_: u32, _: u32, out: ?*anyopaque) callconv(.c) void {
    if (out) |p| {
        const v: *align(1) u64 = @ptrCast(p);
        v.* = abTime();
    }
}
export fn nanoseconds_to_absolutetime(_: u64, out: ?*anyopaque) callconv(.c) void {
    if (out) |p| {
        const v: *align(1) u64 = @ptrCast(p);
        v.* = 0;
    }
}
export fn microtime(tv: ?*anyopaque) callconv(.c) void {
    if (tv) |p| {
        const us = abTime() / 1000;
        const bytes: *align(1) [2]u64 = @ptrCast(p);
        bytes.* = .{ us / 1_000_000, (us % 1_000_000) * 1000 };
    }
}
export fn thread_call_func_cancel(_: ?*anyopaque, _: ?*anyopaque, _: u32) callconv(.c) c_int {
    return 0;
}
export fn thread_call_func_delayed(_: ?*anyopaque, _: u64, _: ?*anyopaque) callconv(.c) void {}
export fn thread_call_func_delayed_with_leeway(_: ?*anyopaque, _: u64, _: u64, _: ?*anyopaque, _: u32) callconv(.c) void {}

export fn sysctl_register_oid_early(_: ?*anyopaque) callconv(.c) void {}
export fn sysctl_handle_int(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn sysctl_io_number(_: i64, _: i64, _: i64, _: i64, _: i64) callconv(.c) c_int {
    return 0;
}
export fn sysctl_io_opaque(_: i64, _: i64, _: i64, _: i64) callconv(.c) c_int {
    return 0;
}
export var sysctl__kern_children: ?*anyopaque = null;
export var sysctl__security_mac_children: ?*anyopaque = null;

export fn kauth_cred_get() callconv(.c) ?*anyopaque {
    return @ptrCast(&dummy_cred);
}
export fn kauth_cred_getuid(_: ?*anyopaque) callconv(.c) u32 {
    return 0;
}
export fn kauth_cred_ismember_gid(_: ?*anyopaque, _: u32, _: *c_int) callconv(.c) c_int {
    return 0;
}
export fn kauth_cred_issuser(_: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn suser(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn mac_policy_register(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn grade_binary(_: u32, _: u32, _: u32, _: u32) callconv(.c) c_int {
    return 0;
}
export fn validate_potential_simulator_binary(_: u32, _: i64, _: i64, _: i64) callconv(.c) c_int {
    return 0;
}
export fn binary_match(_: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) c_int {
    return 0;
}

export fn OSReportWithBacktrace(_: [*:0]const u8, ...) callconv(.c) void {}
export fn _os_log_internal(_: ?*anyopaque, _: ?*anyopaque, _: u8, _: [*:0]const u8, ...) callconv(.c) void {}
export var _os_log_default: ?*anyopaque = null;
export fn os_log_disabled() callconv(.c) c_int {
    return 1;
}
export fn oslog_is_safe() callconv(.c) c_int {
    return 0;
}

export fn IODTGetDefault(_: i64, _: i64, _: u32) callconv(.c) c_int {
    return 0;
}
export fn PEReadNVRAMBooleanProperty(_: i64, _: i64) callconv(.c) c_int {
    return 0;
}
export fn PERemoveNVRAMProperty(_: i64) callconv(.c) c_int {
    return 0;
}
export fn PEWriteNVRAMBooleanProperty(_: i64, _: u32) callconv(.c) c_int {
    return 0;
}
export fn RandomULong() callconv(.c) u32 {
    return @truncate(abTime());
}
export fn _Z11counter_incPPy(_: ?*anyopaque) callconv(.c) void {}
export fn ecc_log_get_next_event(_: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn enodev() callconv(.c) void {
    cLog("xnu: enodev\n");
}
export fn hvg_is_hcall_available(_: c_int) callconv(.c) c_int {
    return 0;
}
export fn hvg_hcall_get_bootsessionuuid(_: ?*anyopaque) callconv(.c) c_int {
    return -1;
}
export fn hvg_hcall_get_mabs_offset(_: ?*anyopaque) callconv(.c) c_int {
    return -1;
}
export fn lz4_decode_asm(_: i64, _: i64, _: i64, _: i64, _: i64) callconv(.c) c_int {
    return -1;
}
export fn lz4_encode_2gb(_: i64, _: i64, _: i64, _: i64, _: i64, _: i64, _: u32) callconv(.c) void {}

// Buffer / uio / tty stubs (no block devices or serial ttys in the wasm port).
export fn buf_alloc(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    return null;
}
export fn buf_free(_: ?*anyopaque) callconv(.c) void {}
export fn buf_reset(_: ?*anyopaque, _: u32) callconv(.c) void {}
export fn buf_biowait(_: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn buf_count(_: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn buf_dataptr(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    return null;
}
export fn buf_flags(_: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn buf_resid(_: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn buf_setblkno(_: ?*anyopaque, _: i64) callconv(.c) void {}
export fn buf_setcount(_: ?*anyopaque, _: c_int) callconv(.c) void {}
export fn buf_setdataptr(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {}
export fn buf_setflags(_: ?*anyopaque, _: c_int) callconv(.c) void {}
export fn uio_curriovbase(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    return null;
}
export fn uio_curriovlen(_: ?*anyopaque) callconv(.c) usize {
    return 0;
}
export fn uio_getiov(_: ?*anyopaque, _: u32, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn uio_offset(_: ?*anyopaque) callconv(.c) i64 {
    return 0;
}
export fn uio_resid(_: ?*anyopaque) callconv(.c) usize {
    return 0;
}
export fn uio_update(_: ?*anyopaque, _: usize) callconv(.c) void {}
export fn uiomove(_: ?*anyopaque, _: u32, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
export fn useracc(_: ?*anyopaque, _: usize, _: c_int) callconv(.c) c_int {
    return 1;
}
export fn vslock(_: ?*anyopaque, _: usize) callconv(.c) c_int {
    return 0;
}
export fn vsunlock(_: ?*anyopaque, _: usize, _: u32) callconv(.c) c_int {
    return 0;
}
export fn ttread(_: ?*anyopaque, _: ?*anyopaque, _: c_int) callconv(.c) c_int {
    return 0;
}
export fn ttwrite(_: ?*anyopaque, _: ?*anyopaque, _: c_int) callconv(.c) c_int {
    return 0;
}
export fn ttwwakeup(_: ?*anyopaque) callconv(.c) void {}
export fn ttyinput(_: c_int, _: ?*anyopaque) callconv(.c) void {}
export fn ttylclose(_: ?*anyopaque, _: c_int) callconv(.c) void {}
export fn ttymodem(_: ?*anyopaque, _: c_int) callconv(.c) c_int {
    return 0;
}
export fn ttyopen(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {}
export fn selrecord(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {}
export fn selthreadclear(_: ?*anyopaque) callconv(.c) void {}
export fn selwakeup(_: ?*anyopaque) callconv(.c) void {}
