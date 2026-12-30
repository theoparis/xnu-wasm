// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Clean-room AArch64 execution service for the real XNU kernel.
//!
//! Real XNU (osfmk/wasm/trap.c, osfmk/wasm/pmap.c) calls the `kw_*` ABI
//! declared in osfmk/wasm/kw_emu.h. This module provides that ABI on top of
//! our AArch64 interpreter (src/cpu.zig) and Sv48 page-table walker
//! (src/mmu.zig). The XNU kernel owns the page tables and the physical memory;
//! this bridge only walks tables and executes instructions, never writing PTEs
//! (strict A/D mode: missing A/D bits fault so XNU's pmap can set them).

const std = @import("std");
const cpu_mod = @import("cpu.zig");
const mmu = @import("mmu.zig");

pub const KW_ABI_VERSION: u32 = 4;
pub const KW_CPU_SIZE: usize = 9 * 1024 * 1024;

pub const KW_EV_BUDGET: u32 = 0;
pub const KW_EV_SYSCALL: u32 = 1;
pub const KW_EV_FAULT: u32 = 2;
pub const KW_EV_ILLEGAL: u32 = 3;
pub const KW_EV_BREAKPOINT: u32 = 4;
pub const KW_EV_MISALIGNED: u32 = 5;
pub const KW_EV_INTERRUPT: u32 = 6;

pub const KW_ACCESS_READ: u32 = 0;
pub const KW_ACCESS_WRITE: u32 = 1;
pub const KW_ACCESS_EXEC: u32 = 2;

/// Mirrors `struct kw_regs` in osfmk/wasm/kw_emu.h (800 bytes, 16-aligned).
pub const KwRegs = extern struct {
    x: [31]u64,
    sp: u64,
    pc: u64,
    nzcv: u32,
    fpcr: u32,
    fpsr: u32,
    _pad: u32,
    tpidr_el0: u64,
    v: [32][2]u64,
};

/// Mirrors `struct kw_event` in osfmk/wasm/kw_emu.h.
pub const KwEvent = extern struct {
    kind: u32,
    access: u32,
    addr: u64,
    insn: u64,
};

/// Mirrors the public prefix of `struct kw_cpu` in osfmk/wasm/kw_emu.h.
pub const KwCpu = extern struct {
    phys_base: u64,
    pgd: u64,
    irq_pending: ?*const volatile u32,
    budget: u64,
    icount: u64,
    ev: KwEvent,
    jit_busy: u32,
    flush_all: u32,
};

comptime {
    if (@sizeOf(KwRegs) != 800) @compileError("KwRegs layout mismatch with kw_regs");
    if (@sizeOf(KwEvent) != 24) @compileError("KwEvent layout mismatch");
    if (@offsetOf(KwCpu, "budget") != 24) @compileError("KwCpu layout mismatch");
    if (@offsetOf(KwCpu, "ev") != 40) @compileError("KwCpu layout mismatch");
}

var dummy_alloc_backing: [4096]u8 align(4096) = undefined;
var dummy_alloc: mmu.Allocator = undefined;
var bridge_mmu: mmu.Mmu = undefined;
var bridge_cpu: cpu_mod.Cpu = undefined;
var bridge_ready: bool = false;
var total_icount: u64 = 0;

fn ensureInit() void {
    if (bridge_ready) return;
    var fba = std.heap.FixedBufferAllocator.init(&dummy_alloc_backing);
    dummy_alloc = mmu.Allocator.init(fba.allocator(), 0, 0);
    bridge_mmu = mmu.Mmu.init(&dummy_alloc);
    bridge_mmu.strict_ad = true;
    bridge_mmu.tlb_enabled = true;
    bridge_cpu = cpu_mod.Cpu.init(&bridge_mmu);
    bridge_ready = true;
}

fn regsToCpu(r: *const KwRegs) void {
    for (0..31) |i| bridge_cpu.x[i] = r.x[i];
    bridge_cpu.sp = r.sp;
    bridge_cpu.pc = r.pc;
    bridge_cpu.nzcv = r.nzcv;
    bridge_cpu.fpcr = r.fpcr;
    bridge_cpu.fpsr = r.fpsr;
    bridge_cpu.tpidr_el0 = r.tpidr_el0;
    for (0..32) |i| bridge_cpu.v[i] = r.v[i];
}

fn cpuToRegs(r: *KwRegs) void {
    for (0..31) |i| r.x[i] = bridge_cpu.x[i];
    r.sp = bridge_cpu.sp;
    r.pc = bridge_cpu.pc;
    r.nzcv = bridge_cpu.nzcv;
    r.fpcr = bridge_cpu.fpcr;
    r.fpsr = bridge_cpu.fpsr;
    r.tpidr_el0 = bridge_cpu.tpidr_el0;
    for (0..32) |i| r.v[i] = bridge_cpu.v[i];
}

export fn kw_cpu_init(cpu: *KwCpu) callconv(.c) void {
    ensureInit();
    @memset(@as([*]u8, @ptrCast(cpu))[0..KW_CPU_SIZE], 0);
    cpu.jit_busy = 0;
    cpu.flush_all = 0;
}

export fn kw_abi_version() callconv(.c) u32 {
    return KW_ABI_VERSION;
}

export fn kw_dbg_icount() callconv(.c) u64 {
    return total_icount;
}

export fn kw_dbg_pc() callconv(.c) u64 {
    return bridge_cpu.pc;
}

export fn kw_dbg_sample(out_ptr: u64) callconv(.c) void {
    ensureInit();
    const out: [*]u64 = @ptrFromInt(@as(usize, @intCast(out_ptr)));
    out[0] = bridge_cpu.pc;
    out[1] = bridge_cpu.x[30];
    out[2] = bridge_cpu.x[0];
    out[3] = bridge_cpu.x[1];
    out[4] = bridge_cpu.x[2];
    out[5] = bridge_cpu.x[16];
    var fp = bridge_cpu.x[29];
    for (0..12) |i| {
        if (fp < 0x10000 or (fp & 7) != 0) {
            out[6 + i * 2] = 0;
            out[7 + i * 2] = 0;
            continue;
        }
        const p0 = bridge_cpu.mmu.hostPtr(fp, .read) catch {
            out[6 + i * 2] = 0;
            out[7 + i * 2] = 0;
            continue;
        };
        const p1 = bridge_cpu.mmu.hostPtr(fp + 8, .read) catch {
            out[6 + i * 2] = 0;
            out[7 + i * 2] = 0;
            continue;
        };
        var nfp: u64 = 0;
        for (0..8) |k| nfp |= @as(u64, p0[k]) << @intCast(8 * k);
        var lr: u64 = 0;
        for (0..8) |k| lr |= @as(u64, p1[k]) << @intCast(8 * k);
        out[6 + i * 2] = nfp;
        out[7 + i * 2] = lr;
        if (nfp <= fp) break;
        fp = nfp;
    }
}

var dbg_buf: [32]u64 = @splat(0);
export fn kw_dbg_buf() callconv(.c) u64 {
    return @intFromPtr(&dbg_buf);
}

/// This build implements ARMv8.0-A with FP and AdvSIMD only; no optional
/// ISA extensions (AES/PMULL/SHA/CRC32/LSE/SHA512/SHA3) are advertised.
export fn kw_isa_supported() callconv(.c) u64 {
    return 0;
}

export fn kw_set_isa(cpu: *KwCpu, isa: u64) callconv(.c) u64 {
    _ = cpu;
    return isa & kw_isa_supported();
}

export fn kw_host_reset(cpu: *KwCpu) callconv(.c) void {
    _ = cpu;
}

export fn kw_set_pgd(cpu: *KwCpu, pgd: u64) callconv(.c) void {
    cpu.pgd = pgd;
    ensureInit();
    if (bridge_mmu.pgd != pgd) {
        bridge_mmu.pgd = pgd;
        bridge_mmu.flushTlb();
    }
}

export fn kw_flush_tlb_all(cpu: *KwCpu) callconv(.c) void {
    _ = cpu;
    ensureInit();
    bridge_mmu.flushTlb();
}

export fn kw_flush_tlb_range(cpu: *KwCpu, start: u64, end: u64) callconv(.c) void {
    _ = cpu;
    ensureInit();
    bridge_mmu.flushTlbRange(start, end);
}

export fn kw_clear_reservation(cpu: *KwCpu) callconv(.c) void {
    _ = cpu;
}

fn accessOf(a: mmu.Access) u32 {
    return switch (a) {
        .read => KW_ACCESS_READ,
        .write => KW_ACCESS_WRITE,
        .exec => KW_ACCESS_EXEC,
    };
}

export fn kw_run(cpu: *KwCpu, regs: *KwRegs) callconv(.c) u32 {
    ensureInit();
    if (bridge_mmu.pgd != cpu.pgd or bridge_mmu.phys_base != cpu.phys_base) {
        bridge_mmu.pgd = cpu.pgd;
        bridge_mmu.phys_base = cpu.phys_base;
        bridge_mmu.flushTlb();
    }
    bridge_mmu.strict_ad = true;

    if (cpu.budget == 0) {
        cpu.ev = .{ .kind = KW_EV_BUDGET, .access = 0, .addr = bridge_cpu.pc, .insn = 0 };
        return KW_EV_BUDGET;
    }

    regsToCpu(regs);
    // Check the interrupt word before running, and between short slices so a
    // pending console interrupt is observed promptly.
    if (cpu.irq_pending != null and cpu.irq_pending.?.* != 0) {
        cpuToRegs(regs);
        cpu.ev = .{ .kind = KW_EV_INTERRUPT, .access = 0, .addr = bridge_cpu.pc, .insn = 0 };
        return KW_EV_INTERRUPT;
    }

    var remaining: u64 = cpu.budget;
    var executed: u64 = 0;
    var kind: u32 = KW_EV_BUDGET;
    while (remaining > 0) {
        const slice = @min(remaining, 64);
        const ev = bridge_cpu.run(slice);
        const used = slice - bridge_cpu.budget;
        remaining -= used;
        executed += used;
        switch (ev) {
            .ok => {},
            .budget => {
                if (remaining == 0) {
                    kind = KW_EV_BUDGET;
                    break;
                }
                if (cpu.irq_pending != null and cpu.irq_pending.?.* != 0) {
                    kind = KW_EV_INTERRUPT;
                    break;
                }
            },
            .syscall => {
                kind = KW_EV_SYSCALL;
                break;
            },
            .fault => {
                cpu.ev = .{
                    .kind = KW_EV_FAULT,
                    .access = accessOf(bridge_cpu.ev_fault.access),
                    .addr = bridge_cpu.ev_fault.addr,
                    .insn = 0,
                };
                kind = KW_EV_FAULT;
                cpu.budget = remaining;
                cpu.icount += executed;
                cpuToRegs(regs);
                return KW_EV_FAULT;
            },
            .illegal => {
                cpu.ev = .{
                    .kind = KW_EV_ILLEGAL,
                    .access = 0,
                    .addr = bridge_cpu.pc,
                    .insn = bridge_cpu.ev_insn,
                };
                kind = KW_EV_ILLEGAL;
                break;
            },
            .breakpoint => {
                cpu.ev = .{
                    .kind = KW_EV_BREAKPOINT,
                    .access = 0,
                    .addr = bridge_cpu.pc,
                    .insn = bridge_cpu.ev_insn,
                };
                kind = KW_EV_BREAKPOINT;
                break;
            },
        }
    }
    cpu.budget = remaining;
    cpu.icount += executed;
    total_icount += executed;
    cpu.ev = .{
        .kind = kind,
        .access = 0,
        .addr = bridge_cpu.pc,
        .insn = if (kind == KW_EV_ILLEGAL or kind == KW_EV_BREAKPOINT) bridge_cpu.ev_insn else 0,
    };
    cpuToRegs(regs);
    return kind;
}
