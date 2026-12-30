// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Clean-room AArch64 (A64) interpreter for guest EL0 code.
//! Integer, branch, system and load/store instructions live here; FP/SIMD
//! decode is in fp.zig. Guest memory is accessed through the Mmu so that
//! page faults are delivered with the precise faulting PC.

const std = @import("std");
const mmu = @import("mmu.zig");
const fp = @import("fp.zig");

pub const Mmu = mmu.Mmu;
pub const Fault = mmu.Fault;
pub const Access = mmu.Access;

pub const Event = enum(u32) {
    ok = 0,
    budget = 1,
    syscall = 2,
    fault = 3,
    illegal = 4,
    breakpoint = 5,
};

const StepError = error{ MmuFault, Illegal };

pub const Cpu = struct {
    x: [31]u64 = @splat(0),
    sp: u64 = 0,
    pc: u64 = 0,
    nzcv: u32 = 0,
    fpcr: u32 = 0,
    fpsr: u32 = 0,
    tpidr_el0: u64 = 0,
    v: [32][2]u64 = @splat(.{ 0, 0 }),
    mmu: *Mmu,
    budget: u64 = 0,
    ev_fault: Fault = .{ .addr = 0, .access = .read },
    ev_insn: u32 = 0,

    pub fn init(m: *Mmu) Cpu {
        return .{ .mmu = m };
    }

    inline fn signExtend(v: u32, comptime bits: u5) i64 {
        const shift: u6 = @intCast(@as(u8, 32) - bits);
        return @as(i64, @as(i32, @bitCast(v << @intCast(shift)))) >> @intCast(shift);
    }

    pub inline fn r(self: *const Cpu, n: u5) u64 {
        return if (n == 31) 0 else self.x[n];
    }

    pub inline fn spOrR(self: *const Cpu, n: u5) u64 {
        return if (n == 31) self.sp else self.x[n];
    }

    pub inline fn setR(self: *Cpu, n: u5, val: u64) void {
        if (n != 31) self.x[n] = val;
    }

    pub inline fn setSpOrR(self: *Cpu, n: u5, val: u64) void {
        if (n == 31) self.sp = val else self.x[n] = val;
    }

    inline fn flag(n: bool, z: bool, c: bool, v: bool) u32 {
        return (@as(u32, @intFromBool(n)) << 31) | (@as(u32, @intFromBool(z)) << 30) |
            (@as(u32, @intFromBool(c)) << 29) | (@as(u32, @intFromBool(v)) << 28);
    }
    inline fn hasN(self: *const Cpu) bool {
        return (self.nzcv & (1 << 31)) != 0;
    }
    inline fn hasZ(self: *const Cpu) bool {
        return (self.nzcv & (1 << 30)) != 0;
    }
    pub inline fn hasC(self: *const Cpu) bool {
        return (self.nzcv & (1 << 29)) != 0;
    }
    inline fn hasV(self: *const Cpu) bool {
        return (self.nzcv & (1 << 28)) != 0;
    }

    fn cond(self: *const Cpu, c: u4) bool {
        return switch (c) {
            0x0 => self.hasZ(),
            0x1 => !self.hasZ(),
            0x2 => self.hasC(),
            0x3 => !self.hasC(),
            0x4 => self.hasN(),
            0x5 => !self.hasN(),
            0x6 => self.hasV(),
            0x7 => !self.hasV(),
            0x8 => self.hasC() and !self.hasZ(),
            0x9 => !self.hasC() or self.hasZ(),
            0xa => self.hasN() == self.hasV(),
            0xb => self.hasN() != self.hasV(),
            0xc => !self.hasZ() and (self.hasN() == self.hasV()),
            0xd => self.hasZ() or (self.hasN() != self.hasV()),
            0xe, 0xf => true,
        };
    }

    fn addWithCarry(a: u64, b: u64, carry: u64, sf: u1) struct { res: u64, n: bool, z: bool, c: bool, v: bool } {
        if (sf == 0) {
            const aa: u32 = @truncate(a);
            const bb: u32 = @truncate(b);
            const wide: u64 = @as(u64, aa) + @as(u64, bb) + carry;
            const res: u32 = @truncate(wide);
            return .{
                .res = res,
                .n = (res & 0x8000_0000) != 0,
                .z = res == 0,
                .c = wide > 0xffff_ffff,
                .v = (~(aa ^ bb) & (aa ^ res) & 0x8000_0000) != 0,
            };
        } else {
            const first = @addWithOverflow(a, b);
            const second = @addWithOverflow(first[0], carry);
            return .{
                .res = second[0],
                .n = (second[0] & (1 << 63)) != 0,
                .z = second[0] == 0,
                .c = first[1] != 0 or second[1] != 0,
                .v = (~(a ^ b) & (a ^ second[0]) & (1 << 63)) != 0,
            };
        }
    }

    /// ARMv8.0 bitmask immediate (N:immr:imms).
    pub fn bitmaskImm(n: u1, immr: u6, imms: u6, sf: u1) ?u64 {
        const inv: u7 = (@as(u7, n) << 6) | (~imms & 0x3f);
        if (inv == 0) return null; // all ones is UNDEFINED
        const len: u7 = 6 - @clz(inv); // HighestSetBit(immN:NOT(imms))
        const esize: u7 = @as(u7, 1) << @intCast(len);
        if (sf == 0 and esize > 32) return null;
        const s: u7 = @as(u7, imms) & (esize - 1);
        const rot: u7 = @as(u7, immr) & (esize - 1);
        const welem: u64 = (@as(u64, 1) << @intCast(s + 1)) - 1;
        const elem_mask: u64 = if (esize >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(esize)) - 1;
        const telem: u64 = if (rot == 0)
            welem
        else
            ((welem >> @intCast(rot)) | (welem << @intCast(esize - rot))) & elem_mask;
        // Replicate the esize-bit element across 64 bits.
        var result: u64 = telem;
        var shift: u7 = esize;
        while (shift < 64) : (shift += esize) {
            result |= telem << @intCast(shift);
        }
        return if (sf == 0) @as(u64, @as(u32, @truncate(result))) else result;
    }

    const BitMasks = struct { wmask: u64, tmask: u64 };
    fn decodeBitMasks(n: u1, imms: u6, immr: u6, datasize: u7, immediate: bool) ?BitMasks {
        const inv: u7 = (@as(u7, n) << 6) | (@as(u7, (~imms) & 0x3f));
        if (inv == 0 or inv == 1) return null;
        const len: u7 = 6 - @clz(inv);
        const esize: u7 = @as(u7, 1) << @intCast(len);
        if (esize > datasize) return null;
        const levels: u6 = @truncate((@as(u7, 1) << @intCast(len)) - 1);
        const s: u6 = imms & levels;
        const rotamt: u6 = immr & levels;
        if (immediate and s == levels) return null;
        const diff: u6 = s -% rotamt;
        const d: u6 = diff & levels;
        const ones = struct {
            fn f(k: u7) u64 {
                return if (k >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(k)) - 1;
            }
        }.f;
        const welem: u64 = ones(@as(u7, s) + 1);
        const telem: u64 = ones(@as(u7, d) + 1);
        const elem_mask: u64 = if (esize >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(esize)) - 1;
        const rot_welem: u64 = if (rotamt == 0) welem else ((welem >> @intCast(rotamt)) | (welem << @intCast(esize - rotamt))) & elem_mask;
        var wmask: u64 = rot_welem;
        var tmask: u64 = telem;
        var sh: u7 = esize;
        while (sh < 64) : (sh += esize) {
            wmask |= rot_welem << @intCast(sh);
            tmask |= telem << @intCast(sh);
        }
        if (datasize == 32) {
            wmask &= std.math.maxInt(u32);
            tmask &= std.math.maxInt(u32);
        }
        return .{ .wmask = wmask, .tmask = tmask };
    }

    fn shiftValue(v: u64, typ: u2, amount: u64, sf: u1) u64 {
        const bits: u7 = if (sf == 0) 32 else 64;
        const sh: u6 = @intCast(amount & (bits - 1));
        return switch (typ) {
            0 => if (sf == 0) @as(u64, (@as(u32, @truncate(v)) << @intCast(sh))) else v << @intCast(sh),
            1 => if (sf == 0) @as(u64, (@as(u32, @truncate(v)) >> @intCast(sh))) else v >> @intCast(sh),
            2 => if (sf == 0) @as(u64, @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v))))) >> @intCast(sh))) else @bitCast(@as(i64, @bitCast(v)) >> @intCast(sh)),
            3 => std.math.rotr(u64, if (sf == 0) @as(u64, @as(u32, @truncate(v))) else v, sh),
        };
    }

    pub fn extendValue(v: u64, typ: u3, shift: u6, sf: u1) u64 {
        const extended: u64 = switch (typ) {
            0 => @as(u64, @as(u8, @truncate(v))), // UXTB
            1 => @as(u64, @as(u16, @truncate(v))), // UXTH
            2 => @as(u64, @as(u32, @truncate(v))), // UXTW
            3 => v, // UXTX
            4 => @as(u64, @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(v))))))), // SXTB
            5 => @as(u64, @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(v))))))), // SXTH
            6 => @as(u64, @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v))))))), // SXTW
            7 => v, // SXTX
        };
        return shiftValue(extended, 0, shift, sf);
    }

    pub fn readMem(self: *Cpu, addr: u64, size: u64, signed: bool) StepError!u64 {
        if (size != 1 and size != 2 and size != 4 and size != 8 and size != 16) return error.Illegal;
        var v: u64 = 0;
        const count = @min(size, 8);
        const off = addr & (mmu.page_size - 1);
        if (off + count <= mmu.page_size) {
            const p = self.mmu.hostPtr(addr, .read) catch {
                self.ev_fault = .{ .addr = addr, .access = .read };
                return error.MmuFault;
            };
            const ptr: [*]align(1) const u8 = @ptrCast(p);
            v = switch (count) {
                1 => ptr[0],
                2 => std.mem.readInt(u16, ptr[0..2], .little),
                4 => std.mem.readInt(u32, ptr[0..4], .little),
                8 => std.mem.readInt(u64, ptr[0..8], .little),
                else => unreachable,
            };
        } else {
            for (0..count) |i| {
                const p = self.mmu.hostPtr(addr + i, .read) catch {
                    self.ev_fault = .{ .addr = addr + i, .access = .read };
                    return error.MmuFault;
                };
                v |= @as(u64, p[0]) << @intCast(8 * i);
            }
        }
        if (signed and size < 8) {
            const shift: u6 = @intCast(64 - 8 * size);
            v = @bitCast(@as(i64, @bitCast(v << shift)) >> shift);
        }
        return v;
    }

    pub fn readMem128(self: *Cpu, addr: u64) StepError![2]u64 {
        return .{ try self.readMem(addr, 8, false), try self.readMem(addr + 8, 8, false) };
    }

    pub fn writeMem(self: *Cpu, addr: u64, size: u64, val: u64) StepError!void {
        if (size != 1 and size != 2 and size != 4 and size != 8 and size != 16) return error.Illegal;
        const count = @min(size, 8);
        const off = addr & (mmu.page_size - 1);
        if (off + count <= mmu.page_size) {
            const p = self.mmu.hostPtr(addr, .write) catch {
                self.ev_fault = .{ .addr = addr, .access = .write };
                return error.MmuFault;
            };
            const ptr: [*]align(1) u8 = @ptrCast(p);
            switch (count) {
                1 => ptr[0] = @truncate(val),
                2 => std.mem.writeInt(u16, ptr[0..2], @truncate(val), .little),
                4 => std.mem.writeInt(u32, ptr[0..4], @truncate(val), .little),
                8 => std.mem.writeInt(u64, ptr[0..8], val, .little),
                else => unreachable,
            }
        } else {
            for (0..count) |i| {
                const p = self.mmu.hostPtr(addr + i, .write) catch {
                    self.ev_fault = .{ .addr = addr + i, .access = .write };
                    return error.MmuFault;
                };
                p[0] = @truncate(val >> @intCast(8 * i));
            }
        }
    }

    pub fn writeMem128(self: *Cpu, addr: u64, val: [2]u64) StepError!void {
        try self.writeMem(addr, 8, val[0]);
        try self.writeMem(addr + 8, 8, val[1]);
    }

    fn fetch(self: *Cpu, pc: u64) StepError!u32 {
        // TBI0: ignore top byte when bit 55 is clear.
        const clean = if ((pc & (1 << 55)) == 0) pc & 0x00ff_ffff_ffff_ffff else pc;
        const p = self.mmu.hostPtr(clean, .exec) catch {
            self.ev_fault = .{ .addr = clean, .access = .exec };
            return error.MmuFault;
        };
        const ptr: [*]align(1) const u8 = @ptrCast(p);
        return @as(u32, ptr[0]) | (@as(u32, ptr[1]) << 8) | (@as(u32, ptr[2]) << 16) | (@as(u32, ptr[3]) << 24);
    }

    pub fn run(self: *Cpu, budget: u64) Event {
        self.budget = budget;
        while (self.budget > 0) : (self.budget -= 1) {
            const pc = self.pc;
            const w = self.fetch(pc) catch |e| {
                self.pc = pc;
                return if (e == error.MmuFault) .fault else .illegal;
            };
            self.ev_insn = w;
            const next_pc = pc + 4;
            const outcome = self.step(w, next_pc) catch |e| {
                self.pc = pc;
                return if (e == error.MmuFault) .fault else .illegal;
            };
            switch (outcome) {
                .ok => self.pc = next_pc,
                .syscall => {
                    self.pc = next_pc;
                    return .syscall;
                },
                .breakpoint => {
                    self.pc = pc;
                    return .breakpoint;
                },
                .branch => {},
            }
        }
        return .budget;
    }

    const Step = enum { ok, branch, syscall, breakpoint };

    fn step(self: *Cpu, w: u32, next_pc: u64) StepError!Step {
        const sf: u1 = @truncate(w >> 31);
        const rd: u5 = @truncate(w);
        const rn: u5 = @truncate(w >> 5);
        const rm: u5 = @truncate(w >> 16);

        // ---- System / traps ------------------------------------------------------
        if ((w & 0xffe0_001f) == 0xd400_0001) return .syscall; // SVC #imm
        if ((w & 0xffe0_001f) == 0xd420_0000) return .breakpoint; // BRK #imm
        if ((w & 0xffe0_001f) == 0xd400_0000) return .ok; // HVC #imm (guest hint)
        if ((w & 0xffe0_001f) == 0xd440_0000) return error.Illegal; // SMC
        if ((w & 0xfff8_001f) == 0xd500_0000) {
            const op = (w >> 8) & 0x7f;
            if (op == 0) return .ok; // HINT (NOP, YIELD, ...)
            if (op == 0x20) return .breakpoint; // BRK
            return error.Illegal;
        }
        if ((w & 0xfff0_0000) == 0xd530_0000) { // MRS
            const sysreg = (((w >> 19) & 1) << 14) | ((w >> 5) & 0x3fff);
            switch (sysreg) {
                0x5e82 => self.setR(rd, self.tpidr_el0), // TPIDR_EL0
                0x5a20 => self.setR(rd, self.fpcr), // FPCR
                0x5a21 => self.setR(rd, self.fpsr), // FPSR
                0x5a10 => self.setR(rd, self.nzcv), // NZCV
                0x5f00 => self.setR(rd, 0), // CNTFRQ_EL0
                else => return error.Illegal,
            }
            return .ok;
        }
        if ((w & 0xfff0_0000) == 0xd510_0000) { // MSR (register)
            const sysreg = (((w >> 19) & 1) << 14) | ((w >> 5) & 0x3fff);
            const val = self.r(rd);
            switch (sysreg) {
                0x5e82 => self.tpidr_el0 = val, // TPIDR_EL0
                0x5a20 => self.fpcr = @truncate(val), // FPCR
                0x5a21 => self.fpsr = @truncate(val), // FPSR
                0x5a10 => self.nzcv = @truncate(val), // NZCV
                else => return error.Illegal,
            }
            return .ok;
        }
        if ((w & 0xffff_f01f) == 0xd503_201f or (w & 0xffff_f01f) == 0xd503_301f) return .ok; // HINT (NOP, PAC*SP, BTI, ...) and DSB/DMB/ISB/CLREX
        if ((w & 0xffff_0000) == 0xdac1_0000) return .ok; // PACIA/PACIB/AUTIA/AUTIB/PACDA/... (no PAC bits enforced)
        if ((w & 0xffe0_fc00) == 0x9ac0_3000) { // PACGA Xd, Xn, Xm (Rm=31 => SP)
            const a = self.r(rn);
            const b = self.spOrR(rm);
            var h = (a ^ (b *% 0x9e3779b97f4a7c15)) *% 0xbf58476d1ce4e5b9;
            h = (h ^ (h >> 30)) *% 0x94d049bb133111eb;
            h ^= h >> 31;
            self.setR(rd, h & 0xffff_ffff_0000_0000);
            return .ok;
        }

        // ---- Branches / PC-relative ---------------------------------------------
        if ((w & 0xfc00_0000) == 0x1400_0000 or (w & 0xfc00_0000) == 0x9400_0000) {
            const imm = signExtend((w & 0x03ff_ffff) << 2, 28);
            if ((w & (1 << 31)) != 0) self.x[30] = next_pc; // BL
            self.pc = self.pc +% @as(u64, @bitCast(imm));
            return .branch;
        }
        if ((w & 0xffff_fc1f) == 0xd61f_0000) { // BR [Rn]
            self.pc = self.r(rn) & 0x00ff_ffff_ffff_ffff;
            return .branch;
        }
        if ((w & 0xffff_f800) == 0xd61f_0800 or (w & 0xffff_f800) == 0xd71f_0800) { // BRAAZ/BRABZ, BRAA/BRAB
            self.pc = self.r(rn) & 0x00ff_ffff_ffff_ffff;
            return .branch;
        }
        if ((w & 0xffff_fc1f) == 0xd63f_0000) {
            const target = self.r(rn) & 0x00ff_ffff_ffff_ffff;
            self.x[30] = next_pc;
            self.pc = target;
            return .branch;
        }
        if ((w & 0xffff_f800) == 0xd63f_0800 or (w & 0xffff_f800) == 0xd73f_0800) { // BLRAAZ/BLRABZ, BLRAA/BLRAB
            const target = self.r(rn) & 0x00ff_ffff_ffff_ffff;
            self.x[30] = next_pc;
            self.pc = target;
            return .branch;
        }
        if ((w & 0xffff_fc1f) == 0xd65f_0000) { // RET [Rn]
            self.pc = self.r(rn) & 0x00ff_ffff_ffff_ffff;
            return .branch;
        }
        if ((w & 0xffff_fbff) == 0xd65f_0bff) { // RETAA/RETAB
            self.pc = self.r(30) & 0x00ff_ffff_ffff_ffff;
            return .branch;
        }
        if ((w & 0xff00_0010) == 0x5400_0000) { // B.cond
            const imm = signExtend((w >> 5) & 0x7ffff, 19) * 4;
            if (self.cond(@truncate(w))) {
                self.pc = self.pc +% @as(u64, @bitCast(imm));
                return .branch;
            }
            return .ok;
        }
        if ((w & 0x7e00_0000) == 0x3400_0000) { // CBZ / CBNZ
            const op = (w >> 24) & 1;
            const imm = signExtend((w >> 5) & 0x7fff, 15) * 4;
            const v: u64 = if (sf == 1) self.r(rd) else @as(u64, @as(u32, @truncate(self.r(rd))));
            if ((v == 0) == (op == 0)) {
                self.pc = self.pc +% @as(u64, @bitCast(imm));
                return .branch;
            }
            return .ok;
        }
        if ((w & 0x7e00_0000) == 0x3600_0000) { // TBZ / TBNZ
            const op = (w >> 24) & 1;
            const bit: u6 = @intCast((((w >> 31) & 1) << 5) | ((w >> 19) & 0x1f));
            const imm = signExtend((w >> 5) & 0x3fff, 14) * 4;
            if (((self.r(rd) >> bit) & 1) == op) {
                self.pc = self.pc +% @as(u64, @bitCast(imm));
                return .branch;
            }
            return .ok;
        }
        if ((w & 0x1f00_0000) == 0x1000_0000) { // ADR / ADRP
            const imm21 = ((w >> 29) & 3) | (((w >> 5) & 0x7ffff) << 2);
            const is_page = (w & (1 << 31)) != 0;
            const imm = signExtend(imm21, 21) * (if (is_page) @as(i64, 4096) else 1);
            const base = if (is_page) (self.pc & 0xffff_ffff_ffff_f000) else self.pc;
            self.setR(rd, base +% @as(u64, @bitCast(imm)));
            return .ok;
        }

        // ---- Data processing immediate ------------------------------------------
        if ((w & 0x1f00_0000) == 0x1100_0000) {
            const sub = (w >> 30) & 1;
            const set_flags = (w >> 29) & 1;
            const sh = (w >> 22) & 1;
            const imm12: u64 = (w >> 10) & 0xfff;
            const imm = if (sh == 1) imm12 << 12 else imm12;
            const a = self.spOrR(rn);
            const b = if (sub == 1) ~imm else imm;
            const res = addWithCarry(a, b, sub, sf);
            if (set_flags == 1) self.nzcv = flag(res.n, res.z, res.c, res.v);
            if (!(set_flags == 1 and rd == 31)) {
                self.setSpOrR(rd, if (set_flags == 1) res.res else (if (sf == 0) @as(u64, @as(u32, @truncate(res.res))) else res.res));
            }
            return .ok;
        }
        if ((w & 0x1f80_0000) == 0x1280_0000) { // MOVN / MOVZ / MOVK
            const opc = (w >> 29) & 3;
            const imm16: u64 = (w >> 5) & 0xffff;
            const hw: u6 = @intCast(((w >> 21) & 3) * 16);
            const val: u64 = switch (opc) {
                0 => ~(imm16 << hw), // MOVN
                2 => imm16 << hw, // MOVZ
                3 => blk: {
                    const mask: u64 = @as(u64, 0xffff) << hw;
                    break :blk (self.r(rd) & ~mask) | (imm16 << hw); // MOVK
                },
                else => return error.Illegal,
            };
            self.setR(rd, if (sf == 0) @as(u64, @as(u32, @truncate(val))) else val);
            return .ok;
        }
        if ((w & 0x1f80_0000) == 0x1200_0000) { // Logical immediate
            const opc = (w >> 29) & 3;
            const imm = bitmaskImm(@truncate((w >> 22) & 1), @truncate((w >> 16) & 0x3f), @truncate((w >> 10) & 0x3f), sf) orelse return error.Illegal;
            const a = self.r(rn);
            const res: u64 = switch (opc) {
                0, 3 => a & imm,
                1 => a | imm,
                2 => a ^ imm,
                else => unreachable,
            };
            const masked = if (sf == 0) @as(u64, @as(u32, @truncate(res))) else res;
            if (opc == 3) self.nzcv = flag((masked & (@as(u64, 1) << (if (sf == 0) 31 else 63))) != 0, masked == 0, false, false);
            self.setR(rd, masked);
            return .ok;
        }
        if ((w & 0x1f80_0000) == 0x1300_0000) { // Bitfield SBFM/UBFM/BFM
            const opc = (w >> 29) & 3;
            const immr: u6 = @truncate((w >> 16) & 0x3f);
            const imms: u6 = @truncate((w >> 10) & 0x3f);
            const n_bit: u1 = @truncate((w >> 22) & 1);
            if (opc == 3) return error.Illegal;
            if (sf == 1 and n_bit != 1) return error.Illegal;
            if (sf == 0 and (n_bit != 0 or immr >= 32 or imms >= 32)) return error.Illegal;
            const datasize: u7 = if (sf == 0) 32 else 64;
            const bm = decodeBitMasks(n_bit, imms, immr, datasize, false) orelse return error.Illegal;
            const src = if (sf == 0) @as(u64, @as(u32, @truncate(self.r(rn)))) else self.r(rn);
            const rotated: u64 = if (sf == 0)
                @as(u64, std.math.rotr(u32, @as(u32, @truncate(src)), @as(u5, @truncate(immr & 31))))
            else
                std.math.rotr(u64, src, @as(u6, immr & 63));
            const bot: u64 = rotated & bm.wmask;
            var res: u64 = 0;
            switch (opc) {
                0 => { // SBFM
                    const top: u64 = if (((src >> @intCast(imms & @as(u6, if (sf == 0) 31 else 63))) & 1) != 0) std.math.maxInt(u64) else 0;
                    res = (top & ~bm.tmask) | (bot & bm.tmask);
                },
                1 => { // BFM
                    const dst = if (sf == 0) @as(u64, @as(u32, @truncate(self.r(rd)))) else self.r(rd);
                    const inner = (dst & ~bm.wmask) | (rotated & bm.wmask);
                    res = (dst & ~bm.tmask) | (inner & bm.tmask);
                },
                2 => res = bot & bm.tmask, // UBFM
                else => unreachable,
            }
            if (sf == 0) res &= std.math.maxInt(u32);
            self.setR(rd, res);
            return .ok;
        }
        if ((w & 0x1f80_0000) == 0x1380_0000) { // EXTR
            const imms: u6 = @truncate((w >> 10) & 0x3f);
            const a = self.r(rn);
            const b = self.r(rm);
            const pair = (b << 32) | @as(u64, @as(u32, @truncate(a)));
            const res = if (sf == 0) std.math.rotr(u64, pair, imms) else std.math.rotr(u64, a, imms);
            self.setR(rd, if (sf == 0) @as(u64, @as(u32, @truncate(res))) else res);
            return .ok;
        }

        // ---- Data processing register -------------------------------------------
        if ((w & 0x1f20_0000) == 0x0b00_0000) { // ADD/SUB (shifted register)
            const sub = (w >> 30) & 1;
            const set_flags = (w >> 29) & 1;
            const shift: u2 = @truncate((w >> 22) & 3);
            const imm6: u64 = (w >> 10) & 0x3f;
            const op2 = shiftValue(self.r(rm), shift, imm6, sf);
            const a = self.r(rn);
            const res = addWithCarry(a, if (sub == 1) ~op2 else op2, sub, sf);
            if (set_flags == 1) self.nzcv = flag(res.n, res.z, res.c, res.v);
            self.setR(rd, if (sf == 0) @as(u64, @as(u32, @truncate(res.res))) else res.res);
            return .ok;
        }
        if ((w & 0x1f20_0000) == 0x0b20_0000) { // ADD/SUB (extended register)
            const sub = (w >> 30) & 1;
            const set_flags = (w >> 29) & 1;
            const option: u3 = @truncate((w >> 13) & 7);
            const shift: u6 = @truncate((w >> 10) & 7);
            const op2 = extendValue(self.r(rm), option, shift, sf);
            const res = addWithCarry(self.spOrR(rn), if (sub == 1) ~op2 else op2, sub, sf);
            if (set_flags == 1) self.nzcv = flag(res.n, res.z, res.c, res.v);
            if (!(set_flags == 1 and rd == 31)) {
                self.setSpOrR(rd, if (set_flags == 1) res.res else (if (sf == 0) @as(u64, @as(u32, @truncate(res.res))) else res.res));
            }
            return .ok;
        }
        if ((w & 0x1fe0_fc00) == 0x1a00_0000) { // ADC / ADCS / SBC / SBCS
            const sub = (w >> 30) & 1;
            const set_flags = (w >> 29) & 1;
            const carry: u64 = if (self.hasC()) 1 else 0;
            const b = self.r(rm);
            const res = addWithCarry(self.r(rn), if (sub == 1) ~b else b, carry, sf);
            if (set_flags == 1) self.nzcv = flag(res.n, res.z, res.c, res.v);
            self.setR(rd, if (sf == 0) @as(u64, @as(u32, @truncate(res.res))) else res.res);
            return .ok;
        }
        if ((w & 0x1f00_0000) == 0x0a00_0000) { // Logical shifted register
            const opc = (w >> 29) & 3;
            const invert = (w >> 21) & 1; // N: BIC/ORN/EON
            const shift: u2 = @truncate((w >> 22) & 3);
            const imm6: u64 = (w >> 10) & 0x3f;
            const a = self.r(rn);
            var b = shiftValue(self.r(rm), shift, imm6, sf);
            if (invert == 1) b = ~b;
            const res: u64 = switch (opc) {
                0 => a & b, // AND / BIC
                1 => a | b, // ORR / ORN
                2 => a ^ b, // EOR / EON
                3 => a & b, // ANDS / BICS
                else => unreachable,
            };
            const masked = if (sf == 0) @as(u64, @as(u32, @truncate(res))) else res;
            if (opc == 3) self.nzcv = flag((masked & (@as(u64, 1) << (if (sf == 0) 31 else 63))) != 0, masked == 0, false, false);
            self.setR(rd, masked);
            return .ok;
        }
        // Data-processing (1 source): RBIT/REV16/REV/CLZ/CLS
        if ((w & 0x7fe0_0000) == 0x5ac0_0000) {
            const opcode = (w >> 10) & 0x3f;
            const rn1: u5 = @truncate((w >> 5) & 0x1f);
            const a = if (sf == 0) @as(u64, @as(u32, @truncate(self.r(rn1)))) else self.r(rn1);
            const res: u64 = switch (opcode) {
                0 => if (sf == 0) @as(u64, @bitReverse(@as(u32, @truncate(a)))) else @bitReverse(a), // RBIT
                1 => blk: { // REV16
                    const w32: u32 = @truncate(a);
                    const swapped = (@as(u32, @byteSwap(@as(u16, @truncate(w32)))) |
                        (@as(u32, @byteSwap(@as(u16, @truncate(w32 >> 16)))) << 16));
                    break :blk @as(u64, swapped);
                },
                2, 3 => if (sf == 0) @as(u64, @byteSwap(@as(u32, @truncate(a)))) else @byteSwap(a), // REV
                4 => if (sf == 0) @as(u64, @clz(@as(u32, @truncate(a)))) else @as(u64, @clz(a)), // CLZ
                5 => if (sf == 0) blk: {
                    const w32: u32 = @truncate(a);
                    break :blk @as(u64, @clz((w32 ^ (w32 << 1)) | 1) - 1);
                } else blk: { // CLS
                    const x = a;
                    break :blk @as(u64, @clz((x ^ (x << 1)) | 1) - 1);
                },
                else => return error.Illegal,
            };
            self.setR(rd, if (sf == 0) @as(u64, @as(u32, @truncate(res))) else res);
            return .ok;
        }
        if ((w & 0x7fe0_f800) == 0x1ac0_0800) { // UDIV (opcode 000010) / SDIV (000011)
            const signed = (w >> 10) & 1;
            const a = self.r(rn);
            const b = self.r(rm);
            const aa = if (sf == 0) @as(u64, @as(u32, @truncate(a))) else a;
            const bb = if (sf == 0) @as(u64, @as(u32, @truncate(b))) else b;
            const res: u64 = if (bb == 0) 0 else if (signed == 1)
                (if (sf == 0) @as(u64, @bitCast(@as(i64, @divTrunc(@as(i32, @bitCast(@as(u32, @truncate(aa)))), @as(i32, @bitCast(@as(u32, @truncate(bb)))))))) else @bitCast(@divTrunc(@as(i64, @bitCast(aa)), @as(i64, @bitCast(bb)))))
            else
                aa / bb;
            self.setR(rd, if (sf == 0) @as(u64, @as(u32, @truncate(res))) else res);
            return .ok;
        }

        if ((w & 0x7fe0_0000) == 0x1ac0_0000) { // 2-source shifts/bitcounts
            const opcode = (w >> 10) & 0x3f;
            const shifted_rm: u5 = @truncate((w >> 16) & 0x1f);
            const a = if (sf == 0) @as(u64, @as(u32, @truncate(self.r(rn)))) else self.r(rn);
            const b = self.r(shifted_rm);
            const res: u64 = switch (opcode) {
                0x08 => shiftValue(a, 0, b, sf), // LSLV
                0x09 => shiftValue(a, 1, b, sf), // LSRV
                0x0a => shiftValue(a, 2, b, sf), // ASRV
                0x0b => shiftValue(a, 3, b, sf), // RORV
                else => return error.Illegal,
            };
            self.setR(rd, if (sf == 0) @as(u64, @as(u32, @truncate(res))) else res);
            return .ok;
        }
        if ((w & 0x3fe0_0000) == 0x1a80_0000) { // CSEL / CSINC / CSINV / CSNEG
            const op = (w >> 30) & 1;
            const op2 = (w >> 10) & 3;
            const cc: u4 = @truncate((w >> 12) & 0xf);
            const rn_val = self.r(rn);
            const rm_val = self.r(rm);
            const c = self.cond(cc);
            var res: u64 = if (c) rn_val else rm_val;
            if (op == 0 and op2 == 1) {
                res = if (c) rn_val else rm_val +% 1; // CSINC
            } else if (op == 1 and op2 == 0) {
                res = if (c) rn_val else ~rm_val; // CSINV
            } else if (op == 1 and op2 == 1) {
                res = if (c) rn_val else @as(u64, 0) -% rm_val; // CSNEG
            }
            self.setR(rd, if (sf == 0) @as(u64, @as(u32, @truncate(res))) else res);
            return .ok;
        }
        if ((w & 0x3fe0_0000) == 0x3a40_0000) { // CCMN / CCMP
            const op = (w >> 30) & 1;
            const cc: u4 = @truncate((w >> 12) & 0xf);
            const nzcv: u4 = @truncate(w & 0xf);
            if (!self.cond(cc)) {
                self.nzcv = @as(u32, nzcv) << 28;
            } else {
                const imm5: u64 = (w >> 16) & 0x1f;
                const b = if ((w >> 11) & 1 != 0) imm5 else self.r(rm);
                const res = addWithCarry(self.r(rn), if (op == 1) ~b else b, if (op == 1) 1 else 0, sf);
                self.nzcv = flag(res.n, res.z, res.c, res.v);
            }
            return .ok;
        }
        if ((w & 0x7fe0_0000) == 0x1b40_0000 or (w & 0x7fe0_0000) == 0x1bc0_0000) { // SMULH / UMULH
            const signed = ((w >> 23) & 1) == 0; // op31 010 = SMULH, 110 = UMULH
            const a = self.r(rn);
            const b = self.r(rm);
            const res: u64 = if (signed)
                @truncate(@as(u128, @bitCast((@as(i128, @as(i64, @bitCast(a))) * @as(i128, @as(i64, @bitCast(b)))) >> 64)))
            else
                @intCast((@as(u128, a) * @as(u128, b)) >> 64);
            self.setR(rd, res);
            return .ok;
        }
        if ((w & 0x7fe0_0000) == 0x1b20_0000 or (w & 0x7fe0_0000) == 0x1ba0_0000) { // SMADDL/UMADDL/SMSUBL/UMSUBL
            const signed = ((w >> 23) & 1) == 0; // bit23=0 => signed (op31 001), 1 => unsigned (101)
            const sub = (w >> 15) & 1;
            const ra = self.r(@truncate((w >> 10) & 0x1f));
            const a: i64 = if (signed) @as(i32, @bitCast(@as(u32, @truncate(self.r(rn))))) else @as(i64, @as(u32, @truncate(self.r(rn))));
            const b: i64 = if (signed) @as(i32, @bitCast(@as(u32, @truncate(self.r(rm))))) else @as(i64, @as(u32, @truncate(self.r(rm))));
            const prod: u64 = @bitCast(a *% b);
            const res = if (sub == 1) ra -% prod else ra +% prod;
            self.setR(rd, res);
            return .ok;
        }
        if ((w & 0x7fe0_0000) == 0x1b00_0000) { // MADD / MSUB
            const sub = (w >> 15) & 1;
            const ra = self.r(@truncate((w >> 10) & 0x1f));
            const prod: u64 = if (sf == 0)
                @as(u64, @as(u32, @truncate(self.r(rn)))) * @as(u64, @as(u32, @truncate(self.r(rm))))
            else
                self.r(rn) * self.r(rm);
            const res = if (sub == 1) ra -% prod else ra +% prod;
            self.setR(rd, if (sf == 0) @as(u64, @as(u32, @truncate(res))) else res);
            return .ok;
        }
        // ---- Loads and stores ----------------------------------------------------
        if (try self.loadStore(w)) return .ok;

        // ---- FP / SIMD -----------------------------------------------------------
        if (try fp.exec(self, w)) return .ok;

        return error.Illegal;
    }

    fn maskFor(size: u3) u64 {
        return switch (size) {
            0 => 0xff,
            1 => 0xffff,
            2 => 0xffff_ffff,
            else => 0xffff_ffff_ffff_ffff,
        };
    }

    fn loadStore(self: *Cpu, w: u32) StepError!bool {
        // SIMD/FP loads and stores (bit 26 = V = 1) are handled by fp.zig.
        if ((w & 0x0400_0000) != 0) return false;
        // Load/store exclusive, load-acquire/store-release (bits 29..24 = 0b001000)
        if ((w & 0x3f00_0000) == 0x0800_0000) {
            const size: u3 = @truncate((w >> 30) & 3);
            const bytes: u64 = @as(u64, 1) << size;
            const o2 = (w >> 23) & 1;
            const L = (w >> 22) & 1;
            const o1 = (w >> 21) & 1;
            const rs: u5 = @truncate((w >> 16) & 0x1f);
            const o0 = (w >> 15) & 1;
            const rt2: u5 = @truncate((w >> 10) & 0x1f);
            const rn: u5 = @truncate((w >> 5) & 0x1f);
            const rt: u5 = @truncate(w);
            // CAS/CASA/CASL/CASAL: o2=1, o1=1, Rt2=31; bit 22 = acquire,
            // bit 15 = release. Guest is single-threaded, so all are equivalent.
            if (o2 == 1 and o1 == 1 and rt2 == 0x1f) {
                const addr = self.spOrR(rn);
                const old = try self.readMem(addr, bytes, false);
                if ((old & maskFor(size)) == (self.r(rs) & maskFor(size))) {
                    try self.writeMem(addr, bytes, self.r(rt));
                }
                if (size < 3) {
                    self.setR(rs, @as(u64, @as(u32, @truncate(old))));
                } else {
                    self.setR(rs, old);
                }
                return true;
            }
            if (o2 == 0 and o1 == 0) {
                if (L == 1) {
                    // LDXR / LDAXR
                    const val = try self.readMem(self.spOrR(rn), bytes, false);
                    self.setR(rt, val);
                } else {
                    // STXR / STLXR; no concurrency in the guest, so always succeed
                    try self.writeMem(self.spOrR(rn), bytes, self.r(rt));
                    self.setR(rs, 0);
                }
                return true;
            }
            // CASP/CASPA/CASPL/CASPAL: bit31=0, o2=0, o1=1, Rt2=31;
            // bit30=sz (0 => 32-bit pair, 1 => 64-bit pair).
            if (((w >> 31) & 1) == 0 and o2 == 0 and o1 == 1 and rt2 == 0x1f) {
                const pair_bytes: u64 = if (size == 1) 8 else 4;
                const pair_mask: u64 = if (size == 1) 0xffff_ffff_ffff_ffff else 0xffff_ffff;
                const addr = self.spOrR(rn);
                const old_lo = try self.readMem(addr, pair_bytes, false) & pair_mask;
                const old_hi = try self.readMem(addr + pair_bytes, pair_bytes, false) & pair_mask;
                const cmp_lo = self.r(rs) & pair_mask;
                const cmp_hi = self.r(rs + 1) & pair_mask;
                if (old_lo == cmp_lo and old_hi == cmp_hi) {
                    try self.writeMem(addr, pair_bytes, self.r(rt) & pair_mask);
                    try self.writeMem(addr + pair_bytes, pair_bytes, self.r(rt + 1) & pair_mask);
                }
                self.setR(rs, old_lo);
                self.setR(rs + 1, old_hi);
                return true;
            }
            if (((w >> 31) & 1) == 1 and o2 == 0 and o1 == 1) {
                if (L == 1) {
                    // LDXP / LDAXP
                    const addr = self.spOrR(rn);
                    const a = try self.readMem(addr, bytes, false);
                    const b = try self.readMem(addr + bytes, bytes, false);
                    self.setR(rt, a);
                    self.setR(rt2, b);
                } else {
                    // STXP / STLXP
                    const addr = self.spOrR(rn);
                    try self.writeMem(addr, bytes, self.r(rt));
                    try self.writeMem(addr + bytes, bytes, self.r(rt2));
                    self.setR(rs, 0);
                }
                return true;
            }
            if (o2 == 1 and o1 == 0 and o0 == 1 and rs == 0x1f) {
                // LDAR / STLR
                if (L == 1) {
                    self.setR(rt, try self.readMem(self.spOrR(rn), bytes, false));
                } else {
                    try self.writeMem(self.spOrR(rn), bytes, self.r(rt));
                }
                return true;
            }
            return false;
        }
        // LDAPR (LDAPRB/LDAPRH/LDAPR W/LDAPR X, FEAT_LRCPC):
        //   size 111000 10 1 11111 1100 00 Rn Rt
        if ((w & 0x3fff_fc00) == 0x38bf_c000) {
            const size: u3 = @truncate((w >> 30) & 3);
            const bytes: u64 = @as(u64, 1) << size;
            const rn: u5 = @truncate((w >> 5) & 0x1f);
            const rt: u5 = @truncate(w);
            const val = try self.readMem(self.spOrR(rn), bytes, false);
            self.setR(rt, val & maskFor(size));
            return true;
        }
        // LSE atomic memory operations (bits 29..24 = 0b111000, bit 21 = 1)
        if ((w & 0x3f00_0000) == 0x3800_0000 and ((w >> 21) & 1) == 1 and ((w >> 10) & 3) == 0) {
            const size: u3 = @truncate((w >> 30) & 3);
            const bytes: u64 = @as(u64, 1) << size;
            const rs: u5 = @truncate((w >> 16) & 0x1f);
            const is_swp = (w >> 15) & 1;
            const opc = (w >> 12) & 7;
            if (is_swp == 1 and opc != 0) return false;
            const rn: u5 = @truncate((w >> 5) & 0x1f);
            const rt: u5 = @truncate(w);
            const addr = self.spOrR(rn);
            const mask = maskFor(size);
            const old = try self.readMem(addr, bytes, false);
            const arg = self.r(rs) & mask;
            var newval: u64 = old & mask;
            const old_m = old & mask;
            if (is_swp == 1) {
                newval = arg;
            } else switch (opc) {
                0 => newval = (old_m +% arg) & mask,
                1 => newval = old_m & ~arg,
                2 => newval = old_m ^ arg,
                3 => newval = old_m | arg,
                4 => {
                    const a: i64 = if (size == 3) @bitCast(old_m) else @as(i64, @as(i32, @bitCast(@as(u32, @truncate(old_m)))));
                    const b: i64 = if (size == 3) @bitCast(arg) else @as(i64, @as(i32, @bitCast(@as(u32, @truncate(arg)))));
                    newval = @as(u64, @bitCast(@max(a, b))) & mask;
                },
                5 => {
                    const a: i64 = if (size == 3) @bitCast(old_m) else @as(i64, @as(i32, @bitCast(@as(u32, @truncate(old_m)))));
                    const b: i64 = if (size == 3) @bitCast(arg) else @as(i64, @as(i32, @bitCast(@as(u32, @truncate(arg)))));
                    newval = @as(u64, @bitCast(@min(a, b))) & mask;
                },
                6 => newval = @max(old_m, arg),
                7 => newval = @min(old_m, arg),
                else => return false,
            }
            try self.writeMem(addr, bytes, newval);
            self.setR(rt, if (size < 3) @as(u64, @as(u32, @truncate(old_m))) else old_m);
            return true;
        }
        // LDRAA/LDRAB (authenticated 64-bit load)
        if ((w & 0xffe0_0400) == 0xf820_0400) {
            const imm9: i64 = signExtend((w >> 12) & 0x1ff, 9);
            const rn: u5 = @truncate((w >> 5) & 0x1f);
            const rt: u5 = @truncate(w);
            const addr = self.spOrR(rn) +% @as(u64, @bitCast(imm9));
            const val = try self.readMem(addr, 8, false);
            self.setR(rt, val & 0x00ff_ffff_ffff_ffff);
            return true;
        }
        // LDR/STR unsigned immediate (opc: 0=store, 1=load, 2=LDRSW, 3=PRFM)
        if ((w & 0x3b00_0000) == 0x3900_0000) {
            const size: u3 = @truncate((w >> 30) & 3);
            const opc: u2 = @truncate((w >> 22) & 3);
            if (size == 3 and opc >= 2) return true; // PRFM: no-op
            const imm12: u64 = ((w >> 10) & 0xfff) << size;
            const addr = self.spOrR(@truncate((w >> 5) & 0x1f)) +% imm12;
            const bytes: u64 = @as(u64, 1) << size;
            const rt: u5 = @truncate(w);
            if (opc != 0) {
                const signed = opc >= 2;
                const val = try self.readMem(addr, bytes, signed);
                const out: u64 = if (signed and opc == 3) @as(u64, @as(u32, @truncate(val))) else if (signed) val else (if (size < 3) @as(u64, @as(u32, @truncate(val))) else val);
                self.setR(rt, out);
            } else {
                try self.writeMem(addr, bytes, self.r(rt));
            }
            return true;
        }
        // LDR/STR register offset
        if ((w & 0x3b20_0c00) == 0x3820_0800) {
            const size: u3 = @truncate((w >> 30) & 3);
            const opc: u2 = @truncate((w >> 22) & 3);
            const option: u3 = @truncate((w >> 13) & 7);
            const s_bit: u2 = @truncate((w >> 12) & 1);
            const bytes: u64 = @as(u64, 1) << size;
            const base: u5 = @truncate((w >> 5) & 0x1f);
            const rt: u5 = @truncate(w);
            const rm: u5 = @truncate((w >> 16) & 0x1f);
            const amount: u6 = if (s_bit == 1) @intCast(size) else 0;
            const offset = extendValue(self.r(rm), option, amount, 1);
            const addr = self.spOrR(base) +% offset;
            if (opc != 0) {
                const signed = opc >= 2;
                const val = try self.readMem(addr, bytes, signed);
                const out: u64 = if (signed and opc == 3) @as(u64, @as(u32, @truncate(val))) else if (signed) val else (if (size < 3) @as(u64, @as(u32, @truncate(val))) else val);
                self.setR(rt, out);
            } else {
                try self.writeMem(addr, bytes, self.r(rt));
            }
            return true;
        }
        // LDR/STR pre/post indexed (bits 21..16 are zero; bit 21 = 0 selects immediate)
        if ((w & 0x3b20_0000) == 0x3800_0000) {
            const size: u3 = @truncate((w >> 30) & 3);
            const opc: u2 = @truncate((w >> 22) & 3);
            // bits 11..10: 00=unscaled (LDUR/STUR), 01=post-index,
            // 10=unprivileged (LDTR/STTR), 11=pre-index
            const mode = (w >> 10) & 3;
            const imm9: i64 = signExtend((w >> 12) & 0x1ff, 9);
            const base: u5 = @truncate((w >> 5) & 0x1f);
            const rt: u5 = @truncate(w);
            const b = self.spOrR(base);
            const offset = @as(u64, @bitCast(imm9));
            const addr = if (mode == 1) b else b +% offset;
            const bytes: u64 = @as(u64, 1) << size;
            if (opc != 0) {
                const signed = opc >= 2;
                const val = try self.readMem(addr, bytes, signed);
                const out: u64 = if (signed and opc == 3) @as(u64, @as(u32, @truncate(val))) else if (signed) val else (if (size < 3) @as(u64, @as(u32, @truncate(val))) else val);
                self.setR(rt, out);
            } else {
                try self.writeMem(addr, bytes, self.r(rt));
            }
            if (mode == 1) {
                self.setSpOrR(base, b +% offset); // post-index
            } else if (mode == 3) {
                self.setSpOrR(base, addr); // pre-index
            }
            return true;
        }
        // LDR literal: opc is bits 31..30 (00 LDR W, 01 LDR X, 10 LDRSW, 11 PRFM)
        if ((w & 0x3b00_0000) == 0x1800_0000) {
            const opc: u2 = @truncate((w >> 30) & 3);
            const imm19: i64 = signExtend((w >> 5) & 0x7ffff, 19) * 4; // encoded in 32-bit words
            const addr = self.pc +% @as(u64, @bitCast(imm19));
            const rt: u5 = @truncate(w);
            if (opc == 0) {
                self.setR(rt, try self.readMem(addr, 4, false));
            } else if (opc == 1) {
                self.setR(rt, try self.readMem(addr, 8, false));
            } else if (opc == 2) {
                self.setR(rt, try self.readMem(addr, 4, true));
            } else {
                // PRFM literal: no-op
            }
            return true;
        }
        // LDP / STP (general registers; SIMD pairs handled in fp.zig)
        if ((w & 0x3a00_0000) == 0x2800_0000 and ((w >> 26) & 1) == 0) {
            const opc: u2 = @truncate((w >> 30) & 3);
            const imm7: i64 = signExtend((w >> 15) & 0x7f, 7);
            const rt: u5 = @truncate(w);
            const rt2: u5 = @truncate((w >> 10) & 0x1f);
            const base: u5 = @truncate((w >> 5) & 0x1f);
            const bytes: u64 = if (opc == 0) 4 else 8;
            const b = self.spOrR(base);
            const offset = @as(u64, @bitCast(imm7 * @as(i64, @intCast(bytes))));
            const addr = if ((w & (1 << 24)) != 0) b +% offset else b; // bit 24 = offset before access
            const is_load = ((w >> 22) & 1) != 0;
            if (is_load) {
                const v1 = try self.readMem(addr, bytes, false);
                const v2 = try self.readMem(addr +% bytes, bytes, false);
                self.setR(rt, if (opc == 0) @as(u64, @as(u32, @truncate(v1))) else v1);
                self.setR(rt2, if (opc == 0) @as(u64, @as(u32, @truncate(v2))) else v2);
            } else {
                try self.writeMem(addr, bytes, self.r(rt));
                try self.writeMem(addr +% bytes, bytes, self.r(rt2));
            }
            if ((w & (1 << 23)) != 0) {
                self.setSpOrR(base, if ((w & (1 << 24)) == 0) b +% offset else addr);
            }
            return true;
        }
        return false;
    }
};
