// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Four-level 4 KiB page tables walked by the AArch64 interpreter.
//! PTE layout (little-endian u64): V(0) R(1) W(2) X(3) U(4) A(6) D(7),
//! bits 10..53 hold the physical page frame (PA >> 12). A leaf is only
//! recognised at level 0; intermediate levels hold table pointers (V only).

const std = @import("std");

pub const page_size: u64 = 4096;
pub const page_shift: u6 = 12;
pub const pte_v: u64 = 1 << 0;
pub const pte_r: u64 = 1 << 1;
pub const pte_w: u64 = 1 << 2;
pub const pte_x: u64 = 1 << 3;
pub const pte_u: u64 = 1 << 4;
pub const pte_a: u64 = 1 << 6;
pub const pte_d: u64 = 1 << 7;
pub const pte_ppn_mask: u64 = (@as(u64, 1) << 44) - 1;

pub const Access = enum { read, write, exec };

pub const Fault = struct {
    addr: u64,
    access: Access,
};
pub const TranslateError = error{Fault};

pub const TlbEntry = struct {
    vpn: u64 = ~@as(u64, 0),
    pa: u64 = 0,
    pte: u64 = 0,
};

pub const tlb_size: usize = 64;
pub const tlb_mask: usize = tlb_size - 1;

pub const Mmu = struct {
    phys_base: u64 = 0,
    pgd: u64 = 0,
    /// When true, the MMU never writes to PTEs: an access with A clear, or a
    /// write with D clear, faults so the kernel (XNU's pmap) can set the bits.
    /// This is the contract real XNU's osfmk/wasm/pmap.c expects from the CPU.
    strict_ad: bool = false,
    /// Optional direct-mapped page cache. Callers that enable it must invoke
    /// flushTlb / flushTlbRange on pgd switches and PTE changes.
    tlb_enabled: bool = false,
    tlb: [tlb_size]TlbEntry = @splat(.{}),
    // Allocated tables are tracked for teardown when an address space is destroyed.
    tables: std.ArrayList(u64) = .empty,
    alloc: *Allocator,

    pub fn flushTlb(self: *Mmu) void {
        for (&self.tlb) |*e| e.vpn = ~@as(u64, 0);
    }

    pub fn flushTlbRange(self: *Mmu, start: u64, end: u64) void {
        const s = start >> page_shift;
        const e = (end + page_size - 1) >> page_shift;
        if (e <= s) return;
        if (e - s >= tlb_size) {
            self.flushTlb();
            return;
        }
        var vpn = s;
        while (vpn < e) : (vpn += 1) {
            const slot = &self.tlb[@intCast(vpn & tlb_mask)];
            if (slot.vpn == vpn) slot.vpn = ~@as(u64, 0);
        }
    }

    pub fn init(alloc: *Allocator) Mmu {
        return .{ .alloc = alloc };
    }

    fn ptePtr(self: *const Mmu, table: u64, idx: u64) *u64 {
        const addr = self.phys_base +% table +% (idx * 8);
        return @as(*u64, @ptrFromInt(@as(usize, @intCast(addr))));
    }

    /// Allocate a zeroed 4 KiB page table (physical address).
    fn allocTable(self: *Mmu) !u64 {
        const pa = try self.alloc.allocPages(1);
        const ptr: [*]u64 = @ptrFromInt(@as(usize, @intCast(self.phys_base +% pa)));
        @memset(ptr[0..512], 0);
        try self.tables.append(self.alloc.allocator, pa);
        return pa;
    }

    pub fn mapPage(self: *Mmu, va: u64, pa: u64, flags: u64) !void {
        std.debug.assert((va & (page_size - 1)) == 0);
        std.debug.assert((pa & (page_size - 1)) == 0);
        if (self.pgd == 0) self.pgd = try self.allocTable();
        var table = self.pgd;
        var level: u6 = 3;
        while (true) : (level -= 1) {
            const idx = (va >> (page_shift + 9 * level)) & 511;
            const slot = self.ptePtr(table, idx);
            if (level == 0) {
                slot.* = ((pa >> page_shift) << 10) | flags | pte_v;
                return;
            }
            if (slot.* & pte_v == 0) {
                slot.* = (((try self.allocTable()) >> page_shift) << 10) | pte_v;
            }
            table = ((slot.* >> 10) & pte_ppn_mask) << page_shift;
        }
    }

    /// Update the permission bits of an already-mapped leaf PTE.
    pub fn protectPage(self: *Mmu, va: u64, flags: u64) bool {
        if (self.pgd == 0) return false;
        var table = self.pgd;
        var level: u6 = 3;
        while (true) {
            const idx = (va >> (page_shift + 9 * level)) & 511;
            const slot = self.ptePtr(table, idx);
            const e = slot.*;
            if (e & pte_v == 0) return false;
            if (level == 0) {
                if (e & (pte_r | pte_w | pte_x) == 0) return false;
                const keep = e & ~(pte_r | pte_w | pte_x | pte_u);
                slot.* = keep | (flags & (pte_r | pte_w | pte_x | pte_u)) | pte_a | pte_d;
                return true;
            }
            table = ((e >> 10) & pte_ppn_mask) << page_shift;
            level -= 1;
        }
    }

    pub fn unmapPage(self: *Mmu, va: u64) void {
        if (self.pgd == 0) return;
        var table = self.pgd;
        var level: u6 = 3;
        while (true) : (level -= 1) {
            const idx = (va >> (page_shift + 9 * level)) & 511;
            const slot = self.ptePtr(table, idx);
            if (slot.* & pte_v == 0) return;
            if (level == 0) {
                slot.* = 0;
                return;
            }
            table = ((slot.* >> 10) & pte_ppn_mask) << page_shift;
        }
    }

    pub fn lookup(self: *const Mmu, va: u64) ?u64 {
        if (self.pgd == 0) return null;
        var table = self.pgd;
        var level: u6 = 3;
        while (true) : (level -= 1) {
            const idx = (va >> (page_shift + 9 * level)) & 511;
            const e = self.ptePtr(table, idx).*;
            if (e & pte_v == 0) return null;
            if (e & (pte_r | pte_w | pte_x) != 0) {
                if (level != 0) return null;
                return ((e >> 10) & pte_ppn_mask) << page_shift;
            }
            if (level == 0) return null;
            table = ((e >> 10) & pte_ppn_mask) << page_shift;
        }
    }

    /// Translate a guest virtual address, raising a precise fault if it is
    /// unmapped or lacks the required permission. Sets accessed/dirty bits.
    pub fn translate(self: *Mmu, va_in: u64, access: Access) TranslateError!u64 {
        // ARM64 TBI0 (Top-Byte Ignore): Darwin enables top-byte tagging for EL0
        // data pointers (e.g. libobjc sets bit 63 on allocated metadata pointers).
        const va = if (access == .exec) va_in else (va_in & 0x00ff_ffff_ffff_ffff);
        if (va > std.math.maxInt(u48)) return error.Fault;
        if (self.pgd == 0) return error.Fault;
        const need = switch (access) {
            .read => pte_r | pte_u | pte_a,
            .write => pte_w | pte_u | pte_a | pte_d,
            .exec => pte_x | pte_u | pte_a,
        };
        const vpn = va >> page_shift;
        if (self.tlb_enabled) {
            const entry = self.tlb[@intCast(vpn & tlb_mask)];
            if (entry.vpn == vpn and (entry.pte & need) == need) {
                return entry.pa;
            }
        }
        var table = self.pgd;
        var level: u6 = 3;
        const pte: u64 = while (true) : (level -= 1) {
            const idx = (va >> (page_shift + 9 * level)) & 511;
            const slot = self.ptePtr(table, idx);
            const e = slot.*;
            if (e & pte_v == 0) return error.Fault;
            if (e & (pte_r | pte_w | pte_x) != 0) {
                if (level != 0) return error.Fault;
                if (self.strict_ad) {
                    // Never write PTEs; fault until the kernel sets A/D.
                    break e;
                }
                slot.* = e | pte_a | (if (access == .write) pte_d else 0);
                break e | pte_a | (if (access == .write) pte_d else 0);
            }
            if (level == 0) return error.Fault;
            table = ((e >> 10) & pte_ppn_mask) << page_shift;
        };
        if (pte & need != need) return error.Fault;
        const pa = ((pte >> 10) & pte_ppn_mask) << page_shift;
        if (self.tlb_enabled) {
            self.tlb[@intCast(vpn & tlb_mask)] = .{ .vpn = vpn, .pa = pa, .pte = pte };
        }
        return pa;
    }

    pub fn hostPtr(self: *Mmu, va: u64, access: Access) TranslateError![*]u8 {
        const pa = try self.translate(va, access);
        return @ptrFromInt(@as(usize, @intCast(self.phys_base +% pa +% (va & (page_size - 1)))));
    }
};

/// Simple physical page allocator over a fixed wasm64 RAM window.
pub const Allocator = struct {
    allocator: std.mem.Allocator,
    base: u64,
    end: u64,
    next: u64,

    pub fn init(allocator: std.mem.Allocator, base: u64, size: u64) Allocator {
        return .{ .allocator = allocator, .base = base, .end = base + size, .next = base };
    }

    pub fn allocPages(self: *Allocator, count: usize) !u64 {
        const bytes = count * page_size;
        const pa = self.next;
        if (pa + bytes > self.end) return error.OutOfMemory;
        self.next += bytes;
        const ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(pa)));
        @memset(ptr[0..@as(usize, @intCast(bytes))], 0);
        return pa;
    }
};
