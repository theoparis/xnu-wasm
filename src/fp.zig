// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! FP and AdvSIMD subset of the clean-room AArch64 interpreter.

const std = @import("std");
const Cpu = @import("cpu.zig").Cpu;
const StepError = error{ MmuFault, Illegal };

inline fn bits(w: u32, hi: u5, lo: u5) u32 {
    return (w >> lo) & ((@as(u32, 1) << (hi - lo + 1)) - 1);
}
inline fn fromF32(f: f32) u64 {
    return @as(u64, @as(u32, @bitCast(f)));
}
inline fn signExtend(v: u32, comptime n: u5) i64 {
    const shift: u6 = @intCast(@as(u8, 32) - n);
    return @as(i64, @as(i32, @bitCast(v << @intCast(shift)))) >> @intCast(shift);
}

fn readVec(cpu: *const Cpu, n: u5) [2]u64 {
    return cpu.v[n];
}
fn writeVec(cpu: *Cpu, n: u5, val: [2]u64) void {
    cpu.v[n] = val;
}

fn getLane(val: [2]u64, esize: u3, index: u5) u64 {
    const lanes = 128 / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
    const idx = index & (lanes - 1);
    const per = 128 / lanes;
    const word = idx / (64 / per);
    const off = (idx % (64 / per)) * per;
    const mask: u64 = if (per == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(per)) - 1;
    return (val[word] >> @intCast(off)) & mask;
}

fn setLane(val: [2]u64, esize: u3, index: u5, data: u64) [2]u64 {
    const lanes = 128 / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
    const idx = index & (lanes - 1);
    const per = 128 / lanes;
    const word = idx / (64 / per);
    const off = (idx % (64 / per)) * per;
    const mask: u64 = if (per == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(per)) - 1;
    var out = val;
    out[word] = (out[word] & ~(mask << @intCast(off))) | ((data & mask) << @intCast(off));
    return out;
}

fn condFromNzcv(nzcv: u32, c: u4) bool {
    const N = (nzcv & (1 << 31)) != 0;
    const Z = (nzcv & (1 << 30)) != 0;
    const C = (nzcv & (1 << 29)) != 0;
    const V = (nzcv & (1 << 28)) != 0;
    return switch (c) {
        0x0 => Z,
        0x1 => !Z,
        0x2 => C,
        0x3 => !C,
        0x4 => N,
        0x5 => !N,
        0x6 => V,
        0x7 => !V,
        0x8 => C and !Z,
        0x9 => !C or Z,
        0xa => N == V,
        0xb => N != V,
        0xc => !Z and (N == V),
        0xd => Z or (N != V),
        0xe, 0xf => true,
    };
}

fn setFcmp(cpu: *Cpu, fa: anytype, fb: @TypeOf(fa)) void {
    const nan = std.math.isNan(fa) or std.math.isNan(fb);
    const n = nan or (fa < fb);
    const z = !nan and fa == fb;
    const c = !nan and fa >= fb;
    cpu.nzcv = (@as(u32, @intFromBool(n)) << 31) | (@as(u32, @intFromBool(z)) << 30) | (@as(u32, @intFromBool(c)) << 29);
}

fn loadVec(cpu: *Cpu, addr: u64, bytes: u64) StepError![2]u64 {
    if (bytes == 16) return cpu.readMem128(addr);
    const lo = try cpu.readMem(addr, bytes, false);
    return .{ lo, 0 };
}
fn storeVec(cpu: *Cpu, addr: u64, bytes: u64, val: [2]u64) StepError!void {
    if (bytes == 16) {
        try cpu.writeMem(addr, 8, val[0]);
        try cpu.writeMem(addr + 8, 8, val[1]);
    } else {
        try cpu.writeMem(addr, bytes, val[0]);
    }
}

inline fn sval(v: u64, esize: u3) i64 {
    const sh: u6 = @intCast(64 - (@as(u32, 8) << esize));
    return @as(i64, @bitCast(v << @intCast(sh))) >> @intCast(sh);
}

const aes_sbox = [256]u8{
    0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
    0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
    0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
    0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
    0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
    0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
    0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
    0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
    0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
    0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
    0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
    0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
    0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
    0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
    0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
    0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16,
};

const aes_inv_sbox = [256]u8{
    0x52, 0x09, 0x6a, 0xd5, 0x30, 0x36, 0xa5, 0x38, 0xbf, 0x40, 0xa3, 0x9e, 0x81, 0xf3, 0xd7, 0xfb,
    0x7c, 0xe3, 0x39, 0x82, 0x9b, 0x2f, 0xff, 0x87, 0x34, 0x8e, 0x43, 0x44, 0xc4, 0xde, 0xe9, 0xcb,
    0x54, 0x7b, 0x94, 0x32, 0xa6, 0xc2, 0x23, 0x3d, 0xee, 0x4c, 0x95, 0x0b, 0x42, 0xfa, 0xc3, 0x4e,
    0x08, 0x2e, 0xa1, 0x66, 0x28, 0xd9, 0x24, 0xb2, 0x76, 0x5b, 0xa2, 0x49, 0x6d, 0x8b, 0xd1, 0x25,
    0x72, 0xf8, 0xf6, 0x64, 0x86, 0x68, 0x98, 0x16, 0xd4, 0xa4, 0x5c, 0xcc, 0x5d, 0x65, 0xb6, 0x92,
    0x6c, 0x70, 0x48, 0x50, 0xfd, 0xed, 0xb9, 0xda, 0x5e, 0x15, 0x46, 0x57, 0xa7, 0x8d, 0x9d, 0x84,
    0x90, 0xd8, 0xab, 0x00, 0x8c, 0xbc, 0xd3, 0x0a, 0xf7, 0xe4, 0x58, 0x05, 0xb8, 0xb3, 0x45, 0x06,
    0xd0, 0x2c, 0x1e, 0x8f, 0xca, 0x3f, 0x0f, 0x02, 0xc1, 0xaf, 0xbd, 0x03, 0x01, 0x13, 0x8a, 0x6b,
    0x3a, 0x91, 0x11, 0x41, 0x4f, 0x67, 0xdc, 0xea, 0x97, 0xf2, 0xcf, 0xce, 0xf0, 0xb4, 0xe6, 0x73,
    0x96, 0xac, 0x74, 0x22, 0xe7, 0xad, 0x35, 0x85, 0xe2, 0xf9, 0x37, 0xe8, 0x1c, 0x75, 0xdf, 0x6e,
    0x47, 0xf1, 0x1a, 0x71, 0x1d, 0x29, 0xc5, 0x89, 0x6f, 0xb7, 0x62, 0x0e, 0xaa, 0x18, 0xbe, 0x1b,
    0xfc, 0x56, 0x3e, 0x4b, 0xc6, 0xd2, 0x79, 0x20, 0x9a, 0xdb, 0xc0, 0xfe, 0x78, 0xcd, 0x5a, 0xf4,
    0x1f, 0xdd, 0xa8, 0x33, 0x88, 0x07, 0xc7, 0x31, 0xb1, 0x12, 0x10, 0x59, 0x27, 0x80, 0xec, 0x5f,
    0x60, 0x51, 0x7f, 0xa9, 0x19, 0xb5, 0x4a, 0x0d, 0x2d, 0xe5, 0x7a, 0x9f, 0x93, 0xc9, 0x9c, 0xef,
    0xa0, 0xe0, 0x3b, 0x4d, 0xae, 0x2a, 0xf5, 0xb0, 0xc8, 0xeb, 0xbb, 0x3c, 0x83, 0x53, 0x99, 0x61,
    0x17, 0x2b, 0x04, 0x7e, 0xba, 0x77, 0xd6, 0x26, 0xe1, 0x69, 0x14, 0x63, 0x55, 0x21, 0x0c, 0x7d,
};

fn vecByte(v: [2]u64, idx: u32) u8 {
    return @truncate(v[@intCast(idx >> 3)] >> @intCast((idx & 7) * 8));
}
fn vecSetByte(v: [2]u64, idx: u32, b: u8) [2]u64 {
    var out = v;
    const sh: u6 = @intCast((idx & 7) * 8);
    const wi: usize = @intCast(idx >> 3);
    out[wi] = (out[wi] & ~(@as(u64, 0xff) << sh)) | (@as(u64, b) << sh);
    return out;
}

// LD1/LD2/LD3/LD4 and ST1/ST2/ST3/ST4 (multiple structures).
fn ldstMultiple(cpu: *Cpu, w: u32) StepError!bool {
    if ((w & 0xbf00_0000) != 0x0c00_0000) return false;
    const q = (w >> 30) & 1;
    const post = (w >> 23) & 1;
    const is_load = (w >> 22) & 1;
    const rm: u5 = @truncate((w >> 16) & 0x1f);
    const opcode: u4 = @truncate((w >> 12) & 0xf);
    const size_bits: u2 = @truncate((w >> 10) & 3);
    const rn: u5 = @truncate((w >> 5) & 0x1f);
    const rt: u5 = @truncate(w);
    const nregs: u32 = switch (opcode) {
        0x0, 0x2 => 4, // LD4/ST4, LD1/ST1 (4 regs)
        0x4, 0x6 => 3, // LD3/ST3, LD1/ST1 (3 regs)
        0x7 => 1, // LD1/ST1 (1 reg)
        0x8, 0xa => 2, // LD2/ST2, LD1/ST1 (2 regs)
        else => return false,
    };
    const esize: u3 = @intCast(size_bits);
    const ebytes: u64 = @as(u64, 1) << size_bits;
    const lanes: u32 = (if (q == 1) @as(u32, 16) else 8) / @as(u32, @intCast(ebytes));
    const total: u64 = @as(u64, lanes) * @as(u64, nregs) * ebytes;
    const base = cpu.spOrR(rn);
    var addr = base;

    if (is_load != 0) {
        var regs: [4][2]u64 = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
        for (0..lanes) |lane| {
            for (0..nregs) |r| {
                const val = try cpu.readMem(addr, ebytes, false);
                addr += ebytes;
                regs[r] = setLane(regs[r], esize, @intCast(lane), val);
            }
        }
        for (0..nregs) |r| {
            const dst: u5 = @truncate(@as(u32, rt) + @as(u32, @intCast(r)));
            writeVec(cpu, dst, regs[r]);
        }
    } else {
        for (0..lanes) |lane| {
            for (0..nregs) |r| {
                const src: u5 = @truncate(@as(u32, rt) + @as(u32, @intCast(r)));
                const vv = readVec(cpu, src);
                const val = getLane(vv, esize, @intCast(lane));
                try cpu.writeMem(addr, ebytes, val);
                addr += ebytes;
            }
        }
    }
    if (post != 0) {
        const inc: u64 = if (rm == 31) total else cpu.r(rm);
        cpu.setSpOrR(rn, base +% inc);
    }
    return true;
}

// TBL / TBX (AdvSIMD table lookup).
fn execTable(cpu: *Cpu, w: u32) StepError!bool {
    if ((w & 0xbfe0_8c00) != 0x0e00_0000) return false;
    const q = (w >> 30) & 1;
    const len: u2 = @truncate((w >> 13) & 3);
    const tbx = (w >> 12) & 1;
    const rm: u5 = @truncate((w >> 16) & 0x1f);
    const rn: u5 = @truncate((w >> 5) & 0x1f);
    const rd: u5 = @truncate(w);
    const idx = readVec(cpu, rm);
    const old = readVec(cpu, rd);
    var out: [2]u64 = .{ 0, 0 };
    const nbytes: u32 = if (q == 1) 16 else 8;
    const table_bytes: u32 = (@as(u32, len) + 1) * 16;
    for (0..nbytes) |i| {
        const ii: u32 = @intCast(i);
        const ib = vecByte(idx, ii);
        var ob: u8 = 0;
        if (@as(u32, ib) < table_bytes) {
            const treg: u5 = @truncate(@as(u32, rn) + (@as(u32, ib) / 16));
            ob = vecByte(readVec(cpu, treg), @as(u32, ib) % 16);
        } else if (tbx != 0) {
            ob = vecByte(old, ii);
        }
        out = vecSetByte(out, ii, ob);
    }
    writeVec(cpu, rd, out);
    return true;
}

fn aesMul(a: u8, b: u8) u8 {
    var p: u8 = 0;
    var x = a;
    var y = b;
    var i: u8 = 0;
    while (i < 8) : (i += 1) {
        if ((y & 1) != 0) p ^= x;
        const hi = (x & 0x80) != 0;
        x <<= 1;
        if (hi) x ^= 0x1b;
        y >>= 1;
    }
    return p;
}

fn aesShiftRows(st: *[16]u8, inv: bool) void {
    var t: [16]u8 = undefined;
    for (0..4) |c| {
        for (0..4) |r| {
            const sc = if (inv) (c + 4 - r) & 3 else (c + r) & 3;
            t[4 * c + r] = st[4 * sc + r];
        }
    }
    st.* = t;
}

fn aesMixColumns(st: *[16]u8, inv: bool) void {
    var t: [16]u8 = undefined;
    for (0..4) |c| {
        const a0 = st[4 * c + 0];
        const a1 = st[4 * c + 1];
        const a2 = st[4 * c + 2];
        const a3 = st[4 * c + 3];
        if (!inv) {
            t[4 * c + 0] = aesMul(a0, 2) ^ aesMul(a1, 3) ^ a2 ^ a3;
            t[4 * c + 1] = a0 ^ aesMul(a1, 2) ^ aesMul(a2, 3) ^ a3;
            t[4 * c + 2] = a0 ^ a1 ^ aesMul(a2, 2) ^ aesMul(a3, 3);
            t[4 * c + 3] = aesMul(a0, 3) ^ a1 ^ a2 ^ aesMul(a3, 2);
        } else {
            t[4 * c + 0] = aesMul(a0, 14) ^ aesMul(a1, 11) ^ aesMul(a2, 13) ^ aesMul(a3, 9);
            t[4 * c + 1] = aesMul(a0, 9) ^ aesMul(a1, 14) ^ aesMul(a2, 11) ^ aesMul(a3, 13);
            t[4 * c + 2] = aesMul(a0, 13) ^ aesMul(a1, 9) ^ aesMul(a2, 14) ^ aesMul(a3, 11);
            t[4 * c + 3] = aesMul(a0, 11) ^ aesMul(a1, 13) ^ aesMul(a2, 9) ^ aesMul(a3, 14);
        }
    }
    st.* = t;
}

// AESE/AESD/AESMC/AESIMC.
fn execAes(cpu: *Cpu, w: u32) StepError!bool {
    if ((w & 0xffff_0c00) != 0x4e28_0800) return false;
    const op = (w >> 12) & 0xf;
    const rn: u5 = @truncate((w >> 5) & 0x1f);
    const rd: u5 = @truncate(w);
    const keyv = readVec(cpu, rn);
    const statev = readVec(cpu, rd);
    var st: [16]u8 = undefined;
    var kb: [16]u8 = undefined;
    for (0..16) |i| {
        st[i] = vecByte(statev, @intCast(i));
        kb[i] = vecByte(keyv, @intCast(i));
    }
    switch (op) {
        4 => { // AESE: AddRoundKey, SubBytes, ShiftRows
            for (0..16) |i| st[i] ^= kb[i];
            for (0..16) |i| st[i] = aes_sbox[st[i]];
            aesShiftRows(&st, false);
        },
        5 => { // AESD: InvShiftRows, InvSubBytes, AddRoundKey
            aesShiftRows(&st, true);
            for (0..16) |i| st[i] = aes_inv_sbox[st[i]];
            for (0..16) |i| st[i] ^= kb[i];
        },
        6 => aesMixColumns(&st, false), // AESMC
        7 => aesMixColumns(&st, true), // AESIMC
        else => return false,
    }
    var out: [2]u64 = .{ 0, 0 };
    for (0..16) |i| out = vecSetByte(out, @intCast(i), st[i]);
    writeVec(cpu, rd, out);
    return true;
}

fn shaChoose(x: u32, y: u32, z: u32) u32 {
    return ((y ^ z) & x) ^ z;
}

fn shaMajority(x: u32, y: u32, z: u32) u32 {
    return (x & y) | ((x | y) & z);
}

fn shaHashSigma0(x: u32) u32 {
    return std.math.rotr(u32, x, 2) ^ std.math.rotr(u32, x, 13) ^ std.math.rotr(u32, x, 22);
}

fn shaHashSigma1(x: u32) u32 {
    return std.math.rotr(u32, x, 6) ^ std.math.rotr(u32, x, 11) ^ std.math.rotr(u32, x, 25);
}

fn sha256Sigma0(x: u32) u32 {
    return std.math.rotr(u32, x, 7) ^ std.math.rotr(u32, x, 18) ^ (x >> 3);
}

fn sha256Sigma1(x: u32) u32 {
    return std.math.rotr(u32, x, 17) ^ std.math.rotr(u32, x, 19) ^ (x >> 10);
}

fn vecToU32x4(v: [2]u64) [4]u32 {
    return .{
        @truncate(v[0]),
        @truncate(v[0] >> 32),
        @truncate(v[1]),
        @truncate(v[1] >> 32),
    };
}

fn u32x4ToVec(a: [4]u32) [2]u64 {
    return .{
        @as(u64, a[0]) | (@as(u64, a[1]) << 32),
        @as(u64, a[2]) | (@as(u64, a[3]) << 32),
    };
}

// SHA256SU0, SHA256H, SHA256H2, SHA256SU1.
fn execSha256(cpu: *Cpu, w: u32) StepError!bool {
    const rn: u5 = @truncate((w >> 5) & 0x1f);
    const rd: u5 = @truncate(w);
    if ((w & 0xffff_fc00) == 0x5e28_2800) { // SHA256SU0
        const x = vecToU32x4(readVec(cpu, rd));
        const y = vecToU32x4(readVec(cpu, rn));
        const t = [4]u32{ x[1], x[2], x[3], y[0] };
        var res: [4]u32 = undefined;
        for (0..4) |e| res[e] = x[e] +% sha256Sigma0(t[e]);
        writeVec(cpu, rd, u32x4ToVec(res));
        return true;
    }
    if ((w & 0xffe0_8c00) == 0x5e00_0000) {
        const op = (w >> 12) & 0x7;
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        switch (op) {
            4, 5 => { // SHA256H (4), SHA256H2 (5)
                var x = vecToU32x4(readVec(cpu, rd));
                var y = vecToU32x4(readVec(cpu, rn));
                const wv = vecToU32x4(readVec(cpu, rm));
                for (0..4) |e| {
                    const chs = shaChoose(y[0], y[1], y[2]);
                    const maj = shaMajority(x[0], x[1], x[2]);
                    const t = y[3] +% shaHashSigma1(y[0]) +% chs +% wv[e];
                    const new_e = t +% x[3];
                    const new_a = t +% shaHashSigma0(x[0]) +% maj;
                    y = .{ new_e, y[0], y[1], y[2] };
                    x = .{ new_a, x[0], x[1], x[2] };
                }
                writeVec(cpu, rd, u32x4ToVec(if (op == 4) x else y));
                return true;
            },
            6 => { // SHA256SU1
                const x = vecToU32x4(readVec(cpu, rd));
                const y = vecToU32x4(readVec(cpu, rn));
                const z = vecToU32x4(readVec(cpu, rm));
                const t0 = [4]u32{ y[1], y[2], y[3], z[0] };
                var exp: [4]u32 = undefined;
                exp[0] = x[0] +% t0[0] +% sha256Sigma1(z[2]);
                exp[1] = x[1] +% t0[1] +% sha256Sigma1(z[3]);
                exp[2] = x[2] +% t0[2] +% sha256Sigma1(exp[0]);
                exp[3] = x[3] +% t0[3] +% sha256Sigma1(exp[1]);
                writeVec(cpu, rd, u32x4ToVec(exp));
                return true;
            },
            else => return false,
        }
    }
    return false;
}

/// Returns true when the instruction was handled; false to fall through to
/// generic integer decode (or illegal).
pub fn exec(cpu: *Cpu, w: u32) StepError!bool {
    const size: u2 = @truncate((w >> 30) & 3);

    if (try ldstMultiple(cpu, w)) return true;
    if (try execTable(cpu, w)) return true;
    if (try execAes(cpu, w)) return true;
    if (try execSha256(cpu, w)) return true;

    // SIMD/FP load/store (V=1, bits 29..27 = 111): byte size from size/opc.
    if ((w & 0x3e00_0000) == 0x3c00_0000) {
        const opc: u2 = @truncate((w >> 22) & 3);
        const rt: u5 = @truncate(w);
        const bytes: u64 = if (opc >= 2) 16 else @as(u64, 1) << size;
        const is_load = (opc & 1) == 1;
        if ((w & (1 << 24)) != 0) {
            // Unsigned immediate offset.
            const rn: u5 = @truncate((w >> 5) & 0x1f);
            const scale: u6 = if (opc >= 2) 4 else @intCast(size);
            const imm12: u64 = ((w >> 10) & 0xfff) << @as(u5, @intCast(scale));
            const addr = cpu.spOrR(rn) +% imm12;
            if (is_load) {
                writeVec(cpu, rt, try loadVec(cpu, addr, bytes));
            } else {
                try storeVec(cpu, addr, bytes, readVec(cpu, rt));
            }
            return true;
        }
        if ((w & (1 << 21)) != 0) {
            // Register offset: [Rn, Rm{, extend}{, #imm}]
            const rn: u5 = @truncate((w >> 5) & 0x1f);
            const rm: u5 = @truncate((w >> 16) & 0x1f);
            const option: u3 = @truncate((w >> 13) & 7);
            const s_bit: u2 = @truncate((w >> 12) & 1);
            const scale: u6 = if (opc >= 2) 4 else @intCast(size);
            const amount: u6 = if (s_bit == 1) scale else 0;
            const addr = cpu.spOrR(rn) +% Cpu.extendValue(cpu.r(rm), option, amount, 1);
            if (is_load) {
                writeVec(cpu, rt, try loadVec(cpu, addr, bytes));
            } else {
                try storeVec(cpu, addr, bytes, readVec(cpu, rt));
            }
            return true;
        }
        // Unscaled / post-index / pre-index: bits 11..10 select the mode.
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const mode = (w >> 10) & 3;
        const imm9: i64 = signExtend((w >> 12) & 0x1ff, 9);
        const b = cpu.spOrR(rn);
        const offset = @as(u64, @bitCast(imm9));
        const addr = if (mode == 1) b else b +% offset;
        if (is_load) {
            writeVec(cpu, rt, try loadVec(cpu, addr, bytes));
        } else {
            try storeVec(cpu, addr, bytes, readVec(cpu, rt));
        }
        if (mode == 1) {
            cpu.setSpOrR(rn, b +% offset);
        } else if (mode == 3) {
            cpu.setSpOrR(rn, addr);
        }
        return true;
    }
    // SIMD/FP LDR/STR literal
    if ((w & 0x3f00_0000) == 0x1c00_0000) {
        const opc: u2 = @truncate((w >> 22) & 3);
        const imm19: i64 = signExtend((w >> 5) & 0x7ffff, 19) * 4;
        const addr = cpu.pc +% @as(u64, @bitCast(imm19));
        const rt: u5 = @truncate(w);
        const bytes: u64 = if (opc >= 2) 16 else @as(u64, 1) << size;
        writeVec(cpu, rt, try loadVec(cpu, addr, bytes));
        return true;
    }
    // LDP/STP SIMD 64-bit and 128-bit
    if ((w & 0x3a00_0000) == 0x2800_0000 and ((w >> 26) & 1) == 1) {
        const opc: u2 = @truncate((w >> 30) & 3);
        const imm7: i64 = signExtend((w >> 15) & 0x7f, 7);
        const rt: u5 = @truncate(w);
        const rt2: u5 = @truncate((w >> 10) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        // opc: 00 = S (4 bytes), 01 = D (8 bytes), 10 = Q (16 bytes)
        const bytes: u64 = switch (opc) {
            0 => 4,
            1 => 8,
            2 => 16,
            else => return false,
        };
        const b = cpu.spOrR(rn);
        const offset = @as(u64, @bitCast(imm7 * @as(i64, @intCast(bytes))));
        const addr = if ((w & (1 << 24)) != 0) b +% offset else b;
        if ((w & (1 << 22)) != 0) {
            writeVec(cpu, rt, try loadVec(cpu, addr, bytes));
            writeVec(cpu, rt2, try loadVec(cpu, addr +% bytes, bytes));
        } else {
            try storeVec(cpu, addr, bytes, readVec(cpu, rt));
            try storeVec(cpu, addr +% bytes, bytes, readVec(cpu, rt2));
        }
        if ((w & (1 << 23)) != 0) {
            cpu.setSpOrR(rn, if ((w & (1 << 24)) == 0) b +% offset else addr);
        }
        return true;
    }

    // FMOV (scalar, immediate): 0 0 0 11110 ftype(2) 1 imm8 100 00000 Rd
    //   ftype 0 = single, 1 = double (VFPExpandImm).
    if ((w & 0xff20_1fe0) == 0x1e20_1000 and ((w >> 22) & 3) <= 1) {
        const ftype: u2 = @truncate((w >> 22) & 3);
        const imm8: u8 = @intCast((w >> 13) & 0xff);
        const rd: u5 = @truncate(w);
        const a: u64 = (imm8 >> 7) & 1;
        const b: u64 = (imm8 >> 6) & 1;
        const cd: u64 = (imm8 >> 4) & 3;
        const efgh: u64 = imm8 & 0xf;
        if (ftype == 0) {
            const exp8: u64 = ((b ^ 1) << 7) | (if (b == 1) @as(u64, 0x1f) << 2 else 0) | cd;
            const bits32: u32 = @intCast((a << 31) | (exp8 << 23) | (efgh << 19));
            writeVec(cpu, rd, .{ @as(u64, bits32), 0 });
        } else {
            const exp11: u64 = ((b ^ 1) << 10) | (if (b == 1) @as(u64, 0xff) << 2 else 0) | cd;
            const bits64: u64 = (a << 63) | (exp11 << 52) | (efgh << 48);
            writeVec(cpu, rd, .{ bits64, 0 });
        }
        return true;
    }

    // FMOV (general register) <-> FP, and FMOV scalar register:
    //   0 0 0 11110 00 type(2) 1 rmode(2) opcode(3) 000000 Rn Rd
    //   opcode bit16 (op): 1 = GPR -> FP, 0 = FP -> GPR
    //   rmode bit19: 1 = 64-bit GPR transfer, 0 = 32-bit
    const fmov_candidate = (w & 0x7f20_0000) == 0x1e200000;
    if (fmov_candidate) {
        const sf_bit: u1 = @truncate(w >> 31);
        const ftype: u2 = @truncate((w >> 22) & 3);
        const rmode: u2 = @truncate((w >> 19) & 3);
        const opcode: u3 = @truncate((w >> 16) & 7);
        const rt: u5 = @truncate(w);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        _ = sf_bit;
        if (ftype > 1) {
            // Not an FMOV scalar form; fall through to other FP decoders.
        } else {
            if (opcode == 0 and rmode == 0) {
                // FMOV Fd, Fn (scalar register)
                writeVec(cpu, rt, .{ readVec(cpu, rn)[0], 0 });
                return true;
            }
            if (opcode == 6 and rmode == 1) {
                // FMOV Fd, #imm8 (8-bit IEEE 754 immediate, VFPExpandImm):
                //   imm8 = a b c d e f g h; sign = a; exp<MSB> = NOT(b);
                //   exp<mid> = replicate(b); exp<1:0> = c:d; frac = e:f:g:h:0...
                const imm8: u8 = @intCast((w >> 13) & 0xff);
                const a: u64 = (imm8 >> 7) & 1;
                const b: u64 = (imm8 >> 6) & 1;
                const cd: u64 = (imm8 >> 4) & 3;
                const efgh: u64 = imm8 & 0xf;
                if (ftype == 0) {
                    // f32: 1 sign + 8 exp + 23 frac; exp = NOT(b) : Replicate(b,5) : cd
                    const exp8: u64 = ((b ^ 1) << 7) | (if (b == 1) @as(u64, 0x1f) << 2 else 0) | cd;
                    const bits32: u32 = @intCast((a << 31) | (exp8 << 23) | (efgh << 19));
                    writeVec(cpu, rt, .{ @as(u64, bits32), 0 });
                } else {
                    // f64: 1 sign + 11 exp + 52 frac; exp = NOT(b) : Replicate(b,8) : cd
                    const exp11: u64 = ((b ^ 1) << 10) | (if (b == 1) @as(u64, 0xff) << 2 else 0) | cd;
                    const bits64: u64 = (a << 63) | (exp11 << 52) | (efgh << 48);
                    writeVec(cpu, rt, .{ bits64, 0 });
                }
                return true;
            }
            if (opcode == 7 and rmode == 0) {
                // FMOV Fd, Xn/Wn (GPR -> FP); ftype 0 = single (W), 1 = double (X)
                const raw = cpu.r(rn);
                const val: u64 = if (ftype == 0) @as(u64, @as(u32, @truncate(raw))) else raw;
                writeVec(cpu, rt, .{ val, 0 });
                return true;
            }
            if (opcode == 6 and rmode == 0) {
                // FMOV Xd/Wd, Fn (FP -> GPR)
                const raw = readVec(cpu, rn)[0];
                const val: u64 = if (ftype == 0) @as(u64, @as(u32, @truncate(raw))) else raw;
                cpu.setR(rt, val);
                return true;
            }
        }
    }

    // ---- Scalar FP data-processing -------------------------------------------
    // Fused multiply-add: 0 0 0 11111 ftype(2) o1 Ra Rm o0 0 Rn Rd
    if ((w & 0xff00_0000) == 0x1f00_0000) {
        const ftype: u2 = @truncate((w >> 22) & 3);
        if (ftype > 1) return false;
        const is_double = ftype == 1;
        const o1 = (w >> 21) & 1;
        const o0 = (w >> 15) & 1;
        const ra: u5 = @truncate((w >> 10) & 0x1f);
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        if (is_double) {
            var fa: f64 = @bitCast(readVec(cpu, rn)[0]);
            const fb: f64 = @bitCast(readVec(cpu, rm)[0]);
            const fc: f64 = @bitCast(readVec(cpu, ra)[0]);
            if (o1 == 1) fa = -fa;
            var v = @mulAdd(f64, fa, fb, fc);
            if (o0 == 1) v = -v;
            writeVec(cpu, rd, .{ @bitCast(v), 0 });
        } else {
            var fa: f32 = @bitCast(@as(u32, @truncate(readVec(cpu, rn)[0])));
            const fb: f32 = @bitCast(@as(u32, @truncate(readVec(cpu, rm)[0])));
            const fc: f32 = @bitCast(@as(u32, @truncate(readVec(cpu, ra)[0])));
            if (o1 == 1) fa = -fa;
            var v = @mulAdd(f32, fa, fb, fc);
            if (o0 == 1) v = -v;
            writeVec(cpu, rd, .{ fromF32(v), 0 });
        }
        return true;
    }

    if ((w & 0x7f00_0000) == 0x1e00_0000) {
        const ftype: u2 = @truncate((w >> 22) & 3);
        if (ftype > 1) return false;
        const is_double = ftype == 1;
        const sf31 = (w >> 31) & 1;
        const bit21 = (w >> 21) & 1;
        const b14_10: u5 = @truncate((w >> 10) & 0x1f);
        const op4: u4 = @truncate((w >> 12) & 0xf);
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);

        // 2-source FP arithmetic: M=0, S=0, bit21=1, bits 11..10 = 10, op4 = bits 15..12
        // 0=FMUL 1=FDIV 2=FADD 3=FSUB 4=FMAX 5=FMIN 6=FMAXNM 7=FMINNM 8=FNMUL
        if (sf31 == 0 and bit21 == 1 and (w & 0x0000_0c00) == 0x0000_0800 and op4 <= 8) {
            if (is_double) {
                const fa: f64 = @bitCast(readVec(cpu, rn)[0]);
                const fb: f64 = @bitCast(readVec(cpu, rm)[0]);
                const res: f64 = switch (op4) {
                    0 => fa * fb,
                    1 => fa / fb,
                    2 => fa + fb,
                    3 => fa - fb,
                    4 => @max(fa, fb),
                    5 => @min(fa, fb),
                    6 => @max(fa, fb),
                    7 => @min(fa, fb),
                    8 => -(fa * fb),
                    else => unreachable,
                };
                writeVec(cpu, rd, .{ @bitCast(res), 0 });
            } else {
                const fa: f32 = @bitCast(@as(u32, @truncate(readVec(cpu, rn)[0])));
                const fb: f32 = @bitCast(@as(u32, @truncate(readVec(cpu, rm)[0])));
                const res: f32 = switch (op4) {
                    0 => fa * fb,
                    1 => fa / fb,
                    2 => fa + fb,
                    3 => fa - fb,
                    4 => @max(fa, fb),
                    5 => @min(fa, fb),
                    6 => @max(fa, fb),
                    7 => @min(fa, fb),
                    8 => -(fa * fb),
                    else => unreachable,
                };
                writeVec(cpu, rd, .{ fromF32(res), 0 });
            }
            return true;
        }

        // FP compare: M=0, S=0, bit21=1, bits 15..10 = 001000
        if (sf31 == 0 and bit21 == 1 and (w & 0x0000_fc00) == 0x0000_2000) {
            const zero = (w & 0x8) != 0;
            if (is_double) {
                const fa: f64 = @bitCast(readVec(cpu, rn)[0]);
                const fb: f64 = if (zero) 0.0 else @bitCast(readVec(cpu, rm)[0]);
                setFcmp(cpu, fa, fb);
            } else {
                const fa: f32 = @bitCast(@as(u32, @truncate(readVec(cpu, rn)[0])));
                const fb: f32 = if (zero) 0.0 else @bitCast(@as(u32, @truncate(readVec(cpu, rm)[0])));
                setFcmp(cpu, fa, fb);
            }
            return true;
        }

        // FCSEL: M=0, S=0, bit21=1, bits 11..10 = 11, cc = bits 15..12
        if (sf31 == 0 and bit21 == 1 and (w & 0x0000_0c00) == 0x0000_0c00) {
            const cc: u4 = @truncate((w >> 12) & 0xf);
            const val = if (condFromNzcv(cpu.nzcv, cc)) readVec(cpu, rn)[0] else readVec(cpu, rm)[0];
            writeVec(cpu, rd, .{ val, 0 });
            return true;
        }

        // 1-source FP: M=0, S=0, bit21=1, bits 14..10 = 10000, opcode6 = bits 20..15
        // 0=FMOV 1=FABS 2=FNEG 3=FSQRT 4=FCVT(->S) 5=FCVT(->D)
        // 8=FRINTN 9=FRINTP 10=FRINTM 11=FRINTZ 12=FRINTA 13=FRINTX 14=FRINTI
        if (sf31 == 0 and bit21 == 1 and b14_10 == 0x10) {
            const op6: u6 = @truncate((w >> 15) & 0x3f);
            if (op6 == 4 and is_double) {
                // FCVT Sd, Dn
                const f: f64 = @bitCast(readVec(cpu, rn)[0]);
                writeVec(cpu, rd, .{ fromF32(@floatCast(f)), 0 });
                return true;
            }
            if (op6 == 5 and !is_double) {
                // FCVT Dd, Sn
                const f: f32 = @bitCast(@as(u32, @truncate(readVec(cpu, rn)[0])));
                writeVec(cpu, rd, .{ @bitCast(@as(f64, f)), 0 });
                return true;
            }
            if (is_double) {
                const fa: f64 = @bitCast(readVec(cpu, rn)[0]);
                const res: f64 = switch (op6) {
                    0 => fa,
                    1 => @abs(fa),
                    2 => -fa,
                    3 => @sqrt(fa),
                    8 => @round(fa),
                    9 => @ceil(fa),
                    10 => @floor(fa),
                    11 => @trunc(fa),
                    12 => @round(fa),
                    13 => @round(fa),
                    14 => @round(fa),
                    else => return false,
                };
                writeVec(cpu, rd, .{ @bitCast(res), 0 });
            } else {
                const fa: f32 = @bitCast(@as(u32, @truncate(readVec(cpu, rn)[0])));
                const res: f32 = switch (op6) {
                    0 => fa,
                    1 => @abs(fa),
                    2 => -fa,
                    3 => @sqrt(fa),
                    8 => @round(fa),
                    9 => @ceil(fa),
                    10 => @floor(fa),
                    11 => @trunc(fa),
                    12 => @round(fa),
                    13 => @round(fa),
                    14 => @round(fa),
                    else => return false,
                };
                writeVec(cpu, rd, .{ fromF32(res), 0 });
            }
            return true;
        }

        // FP <-> integer conversions / FCVT: bits 15..10 = 000000
        // rm field (bits 20..16): 2=SCVTF 3=UCVTF 4=FCVTAS 5=FCVTAU
        // 24=FCVTZS 25=FCVTZU 0=FMOV(general etc handled earlier)
        if ((w & 0x0000_3c00) == 0x0000_0000) {
            const sf_bit = (w >> 31) & 1;
            switch (rm) {
                2 => { // SCVTF
                    const raw = cpu.r(rn);
                    if (is_double) {
                        const v: f64 = if (sf_bit == 1) @floatFromInt(@as(i64, @bitCast(raw))) else @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw)))));
                        writeVec(cpu, rd, .{ @bitCast(v), 0 });
                    } else {
                        const v: f32 = if (sf_bit == 1) @floatFromInt(@as(i64, @bitCast(raw))) else @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw)))));
                        writeVec(cpu, rd, .{ fromF32(v), 0 });
                    }
                    return true;
                },
                3 => { // UCVTF
                    const raw = cpu.r(rn);
                    if (is_double) {
                        const v: f64 = if (sf_bit == 1) @floatFromInt(raw) else @floatFromInt(@as(u32, @truncate(raw)));
                        writeVec(cpu, rd, .{ @bitCast(v), 0 });
                    } else {
                        const v: f32 = if (sf_bit == 1) @floatFromInt(raw) else @floatFromInt(@as(u32, @truncate(raw)));
                        writeVec(cpu, rd, .{ fromF32(v), 0 });
                    }
                    return true;
                },
                24, 25 => { // FCVTZS / FCVTZU
                    const signed = rm == 24;
                    if (is_double) {
                        const fa: f64 = @bitCast(readVec(cpu, rn)[0]);
                        if (signed) {
                            const iv: i64 = @intFromFloat(fa);
                            cpu.setR(rd, if (sf_bit == 0) @as(u64, @as(u32, @truncate(@as(u64, @bitCast(iv))))) else @bitCast(iv));
                        } else {
                            const uv: u64 = @intFromFloat(@max(fa, 0));
                            cpu.setR(rd, if (sf_bit == 0) @as(u64, @as(u32, @truncate(uv))) else uv);
                        }
                    } else {
                        const fa: f32 = @bitCast(@as(u32, @truncate(readVec(cpu, rn)[0])));
                        if (signed) {
                            const iv: i64 = @intFromFloat(fa);
                            cpu.setR(rd, if (sf_bit == 0) @as(u64, @as(u32, @truncate(@as(u64, @bitCast(iv))))) else @bitCast(iv));
                        } else {
                            const uv: u64 = @intFromFloat(@max(fa, 0));
                            cpu.setR(rd, if (sf_bit == 0) @as(u64, @as(u32, @truncate(uv))) else uv);
                        }
                    }
                    return true;
                },
                else => return false,
            }
        }
        return false;
    }

    // AdvSIMD three-same (integer and logical):
    //   0 Q U 01110 size 1 Rm opcode(5) 1 Rn Rd
    // opcode = bits 15..11. For opcode 3, U and size select the logical op.
    if ((w & 0x9f20_0400) == 0x0e20_0400) {
        const q = (w >> 30) & 1;
        const u = (w >> 29) & 1;
        const esize: u3 = @truncate((w >> 22) & 3);
        const opc: u5 = @truncate((w >> 11) & 0x1f);
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        const a = readVec(cpu, rn);
        const b = readVec(cpu, rm);
        var res: [2]u64 = .{ 0, 0 };
        if (opc == 0x03) {
            const d = readVec(cpu, rd);
            for (0..2) |li| {
                if (q == 0 and li == 1) continue;
                res[li] = switch ((u << 2) | esize) {
                    0 => a[li] & b[li], // AND
                    1 => a[li] & ~b[li], // BIC
                    2 => a[li] | b[li], // ORR
                    3 => a[li] | ~b[li], // ORN
                    4 => a[li] ^ b[li], // EOR
                    5 => (a[li] & b[li]) | (~a[li] & d[li]), // BSL
                    6 => (a[li] & b[li]) | (~a[li] & d[li]), // BIT
                    7 => (a[li] & ~b[li]) | (~a[li] & d[li]), // BIF
                    else => unreachable,
                };
            }
            writeVec(cpu, rd, res);
            return true;
        }
        const lane_bits: u7 = @intCast(@as(u32, 8) << esize);
        const mask: u64 = if (esize == 3) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(lane_bits))) - 1;
        const lanes: u32 = (if (q == 1) @as(u32, 128) else 64) / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
        for (0..lanes) |li| {
            const va = getLane(a, esize, @intCast(li));
            const vb = getLane(b, esize, @intCast(li));
            const sa = sval(va, esize);
            const sb = sval(vb, esize);
            const r: u64 = switch (opc) {
                0x01 => blk: { // SQADD / UQADD
                    if (u == 1) break :blk @min(@as(u64, mask), va +| vb);
                    const sum: i128 = @as(i128, sa) + @as(i128, sb);
                    const max: i128 = (@as(i128, 1) << @intCast(lane_bits - 1)) - 1;
                    const min: i128 = -max - 1;
                    const clamped: i64 = @intCast(@max(min, @min(max, sum)));
                    break :blk @as(u64, @bitCast(clamped)) & mask;
                },
                0x05 => blk: { // SQSUB / UQSUB
                    if (u == 1) break :blk if (va > vb) va - vb else 0;
                    const diff: i128 = @as(i128, sa) - @as(i128, sb);
                    const max: i128 = (@as(i128, 1) << @intCast(lane_bits - 1)) - 1;
                    const min: i128 = -max - 1;
                    const clamped: i64 = @intCast(@max(min, @min(max, diff)));
                    break :blk @as(u64, @bitCast(clamped)) & mask;
                },
                0x06 => if (u == 1) (if (va > vb) mask else 0) else (if (sa > sb) mask else 0), // CMHI / CMGT
                0x07 => if (u == 1) (if (va >= vb) mask else 0) else (if (sa >= sb) mask else 0), // CMHS / CMGE
                0x08 => blk: { // SSHL / USHL
                    if (u == 1) {
                        if (vb >= lane_bits) break :blk 0;
                        break :blk (va << @intCast(vb)) & mask;
                    }
                    if (sb >= 0) {
                        if (sb >= lane_bits) break :blk 0;
                        break :blk (va << @intCast(sb)) & mask;
                    }
                    const sh = -sb;
                    if (sh >= lane_bits) break :blk if (sa < 0) mask else 0;
                    break :blk @as(u64, @bitCast(sa >> @intCast(sh))) & mask;
                },
                0x0a => blk: { // SRSHL / URSHL (rounding)
                    if (sb >= 0) {
                        if (sb >= lane_bits) break :blk 0;
                        break :blk (va << @intCast(sb)) & mask;
                    }
                    const sh = -sb;
                    if (sh >= lane_bits) break :blk 0;
                    const base = if (u == 1) va else @as(u64, @bitCast(sa));
                    const round: u64 = if (sh > 0) @as(u64, 1) << @intCast(sh - 1) else 0;
                    const sum = base +% round;
                    break :blk (if (u == 1) (sum >> @intCast(sh)) else @as(u64, @bitCast(@as(i64, @bitCast(sum)) >> @intCast(sh)))) & mask;
                },
                0x0c => if (u == 1) @max(va, vb) else @as(u64, @bitCast(@max(sa, sb))) & mask, // UMAX/SMAX
                0x0d => if (u == 1) @min(va, vb) else @as(u64, @bitCast(@min(sa, sb))) & mask, // UMIN/SMIN
                0x0e => if (u == 1) (if (va > vb) va - vb else vb - va) else @as(u64, @bitCast(if (sa > sb) sa - sb else sb - sa)) & mask, // UABD/SABD
                0x10 => if (u == 1) (va -% vb) & mask else (va +% vb) & mask, // SUB/ADD
                0x11 => if (u == 1) (if (va == vb) mask else 0) else (if ((va & vb) != 0) mask else 0), // CMEQ/CMTST
                0x12 => blk: { // MLS / MLA
                    const prod = (va *% vb) & mask;
                    break :blk if (u == 1) (getLane(res, esize, @intCast(li)) +% prod) & mask else (va *% vb) & mask;
                },
                0x13 => (va *% vb) & mask, // MUL
                0x14 => blk: { // SMAXP / UMAXP (pairwise)
                    const other = if (li & 1 == 0) li + 1 else li - 1;
                    const vo = getLane(if (li & 1 == 0) a else b, esize, @intCast(other));
                    const so = sval(vo, esize);
                    break :blk if (u == 1) @max(va, vo) else @as(u64, @bitCast(@max(sa, so))) & mask;
                },
                0x15 => blk: { // SMINP / UMINP
                    const other = if (li & 1 == 0) li + 1 else li - 1;
                    const vo = getLane(if (li & 1 == 0) a else b, esize, @intCast(other));
                    const so = sval(vo, esize);
                    break :blk if (u == 1) @min(va, vo) else @as(u64, @bitCast(@min(sa, so))) & mask;
                },
                0x17 => blk: { // ADDP
                    if (li & 1 == 1) break :blk 0;
                    const va1 = getLane(a, esize, @intCast(li));
                    const vb1 = getLane(b, esize, @intCast(li));
                    const va2 = getLane(a, esize, @intCast(li + 1));
                    break :blk (va1 +% vb1 +% va2) & mask;
                },
                else => return false,
            };
            res = setLane(res, esize, @intCast(li), r);
        }
        writeVec(cpu, rd, res);
        return true;
    }

    // AdvSIMD scalar pairwise ADDP Dd, Vn.2D: 0 1 0 11110 11 11000 11011 10 Rn Rd
    if ((w & 0xffff_fc00) == 0x5ef1_b800) {
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        const a = readVec(cpu, rn);
        writeVec(cpu, rd, .{ a[0] +% a[1], 0 });
        return true;
    }

    // AdvSIMD across vectors (integer reductions):
    //   0 Q U 01110 size 11000 opcode(5) 10 Rn Rd
    // opcode: 01010=MAXV(S/U), 11010=MINV(S/U), 11011=ADDV
    if ((w & 0x9f3e_0c00) == 0x0e30_0800) {
        const u = (w >> 29) & 1;
        const esize: u3 = @truncate((w >> 22) & 3);
        const opc: u5 = @truncate((w >> 12) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        const a = readVec(cpu, rn);
        const lane_bits: u7 = @intCast(@as(u32, 8) << esize);
        const mask: u64 = if (esize == 3) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(lane_bits))) - 1;
        const lanes: u32 = 128 / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
        var acc: u64 = getLane(a, esize, 0);
        for (1..lanes) |li| {
            const v = getLane(a, esize, @intCast(li));
            acc = switch (opc) {
                0x0a => if (u == 1) @max(acc, v) else blk: {
                    const x = sval(acc, esize);
                    const y = sval(v, esize);
                    break :blk if (x > y) acc else v;
                },
                0x1a => if (u == 1) @min(acc, v) else blk: {
                    const x = sval(acc, esize);
                    const y = sval(v, esize);
                    break :blk if (x < y) acc else v;
                },
                0x1b => (acc +% v) & mask,
                else => return false,
            };
        }
        writeVec(cpu, rd, .{ acc & mask, 0 });
        return true;
    }

    // AdvSIMD two-register miscellaneous (integer):
    //   0 Q U 01110 size 10000 opcode(5) 10 Rn Rd
    if ((w & 0x9f3e_0c00) == 0x0e20_0800) {
        const q = (w >> 30) & 1;
        const u = (w >> 29) & 1;
        const sz: u2 = @truncate((w >> 22) & 3);
        const esize: u3 = @intCast(sz);
        const opc: u5 = @truncate((w >> 12) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        const a = readVec(cpu, rn);
        var res: [2]u64 = .{ 0, 0 };
        const lane_bits: u7 = @intCast(@as(u32, 8) << esize);
        const mask: u64 = if (esize == 3) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(lane_bits))) - 1;
        const lanes: u32 = (if (q == 1) @as(u32, 128) else 64) / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
        switch (opc) {
            0x00 => { // REV64 (U=0) / REV32 (U=1)
                const grp: u32 = if (u == 0) 64 else 32;
                const gran = grp / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
                for (0..lanes) |li| {
                    const src_lane = (li / gran) * gran + (gran - 1 - (li % gran));
                    res = setLane(res, esize, @intCast(li), getLane(a, esize, @intCast(src_lane)));
                }
            },
            0x01 => { // REV16
                const gran = 16 / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
                for (0..lanes) |li| {
                    const src_lane = (li / gran) * gran + (gran - 1 - (li % gran));
                    res = setLane(res, esize, @intCast(li), getLane(a, esize, @intCast(src_lane)));
                }
            },
            0x05 => {
                if (u == 1) { // NOT / MVN
                    for (0..lanes) |li| res = setLane(res, esize, @intCast(li), ~getLane(a, esize, @intCast(li)) & mask);
                } else { // CNT
                    for (0..lanes) |li| res = setLane(res, esize, @intCast(li), @popCount(getLane(a, esize, @intCast(li))));
                }
            },
            0x08 => { // CMGT #0 (U=0) / CMGE #0 (U=1), signed
                for (0..lanes) |li| {
                    const sv = sval(getLane(a, esize, @intCast(li)), esize);
                    const cond = if (u == 1) sv >= 0 else sv > 0;
                    res = setLane(res, esize, @intCast(li), if (cond) mask else 0);
                }
            },
            0x09 => { // CMEQ #0 (U=0) / CMLE #0 (U=1), signed
                for (0..lanes) |li| {
                    const sv = sval(getLane(a, esize, @intCast(li)), esize);
                    const cond = if (u == 1) sv <= 0 else sv == 0;
                    res = setLane(res, esize, @intCast(li), if (cond) mask else 0);
                }
            },
            0x0a => { // CMLT #0, signed
                for (0..lanes) |li| {
                    const sv = sval(getLane(a, esize, @intCast(li)), esize);
                    res = setLane(res, esize, @intCast(li), if (sv < 0) mask else 0);
                }
            },
            0x0b => { // ABS (U=0) / NEG (U=1)
                for (0..lanes) |li| {
                    const sv = sval(getLane(a, esize, @intCast(li)), esize);
                    const out = if (u == 1) -%sv else (if (sv < 0) -%sv else sv);
                    res = setLane(res, esize, @intCast(li), @as(u64, @bitCast(out)) & mask);
                }
            },
            0x12, 0x14 => { // XTN / SQXTN / UQXTN / SQXTUN
                if (sz == 3) return false;
                const dst_bits: u6 = @intCast(@as(u32, 8) << esize);
                const dst_lanes: u32 = 128 / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
                const dst_mask: u64 = (@as(u64, 1) << dst_bits) - 1;
                const start: u32 = if (q == 1) dst_lanes / 2 else 0;
                const src_count: u32 = if (q == 1) dst_lanes / 2 else dst_lanes / 2;
                // For Q=0, source contains src_lanes = dst_lanes/2 lanes.
                const s_esize: u3 = @intCast(sz + 1);
                // Destination initialization: Q=0 zeroes upper half; Q=1 keeps old upper half?
                // xtn2 writes upper half and preserves lower half.
                if (q == 1) res = a;
                var li: u32 = 0;
                while (li < src_count) : (li += 1) {
                    const sv = sval(getLane(a, s_esize, @intCast(li)), s_esize);
                    var out: u64 = 0;
                    const is_sqxtn = (opc == 0x14 and u == 0);
                    const is_uqxtn = (opc == 0x14 and u == 1);
                    const is_sqxtun = (opc == 0x12 and u == 1);
                    if (is_sqxtn) {
                        const max = (@as(i64, 1) << @intCast(dst_bits - 1)) - 1;
                        const min = -max - 1;
                        out = @as(u64, @bitCast(@max(min, @min(max, sv)))) & dst_mask;
                    } else if (is_uqxtn) {
                        out = if (sv < 0) 0 else @min(@as(u64, @bitCast(sv)), dst_mask);
                    } else if (is_sqxtun) {
                        const max = (@as(i64, 1) << @intCast(dst_bits)) - 1;
                        out = if (sv < 0) 0 else @min(@as(u64, @bitCast(sv)), @as(u64, @bitCast(max)));
                    } else {
                        out = getLane(a, s_esize, @intCast(li)) & dst_mask;
                    }
                    res = setLane(res, esize, @intCast(start + li), out);
                }
            },
            else => return false,
        }
        writeVec(cpu, rd, res);
        return true;
    }

    // AdvSIMD DUP (element) scalar: 0 1 0 11110 000 imm5 0000 1 Rn Rd
    // and vector:                   0 Q 0 01110 000 imm5 0000 1 Rn Rd
    if ((w & 0xffe0_fc00) == 0x5e00_0400 or (w & 0xbfe0_fc00) == 0x0e00_0400) {
        const is_scalar = (w & 0x1000_0000) != 0;
        const q = (w >> 30) & 1;
        const imm5: u5 = @truncate((w >> 16) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        if (imm5 == 0) return false;
        const esize: u3 = @intCast(@ctz(imm5));
        if (esize > 3) return false;
        const index: u5 = imm5 >> @intCast(esize + 1);
        const val = getLane(readVec(cpu, rn), esize, index);
        if (is_scalar) {
            writeVec(cpu, rd, .{ val, 0 });
        } else {
            const lanes: u32 = (if (q == 1) @as(u32, 128) else 64) / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
            var res: [2]u64 = .{ 0, 0 };
            for (0..lanes) |li| res = setLane(res, esize, @intCast(li), val);
            writeVec(cpu, rd, res);
        }
        return true;
    }

    // AdvSIMD copy (general register): 0 Q 0 01110 000 imm5 opcode 1 Rn Rd
    //   opcode 1 = DUP (general), 3 = INS (general), 5 = SMOV, 7 = UMOV/MOV
    if ((w & 0xbfe0_0400) == 0x0e00_0400) {
        const q = (w >> 30) & 1;
        const imm5: u5 = @truncate((w >> 16) & 0x1f);
        const opc: u5 = @truncate((w >> 11) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        if (imm5 == 0) return false;
        const esize: u3 = @intCast(@ctz(imm5));
        if (esize > 3) return false;
        const index: u5 = imm5 >> @intCast(esize + 1);
        const lane_bits: u7 = @intCast(@as(u8, 8) << esize);
        const mask: u64 = if (esize == 3) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(lane_bits))) - 1;
        switch (opc) {
            0x01 => { // DUP (general)
                const raw: u64 = cpu.r(rn);
                const src: u64 = if (esize == 3) raw else raw & mask;
                const lanes: u32 = (if (q == 1) @as(u32, 128) else 64) / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
                var res: [2]u64 = .{ 0, 0 };
                for (0..lanes) |li| res = setLane(res, esize, @intCast(li), src);
                writeVec(cpu, rd, res);
                return true;
            },
            0x03 => { // INS (general)
                const old = readVec(cpu, rd);
                const val = cpu.r(rn) & mask;
                writeVec(cpu, rd, setLane(old, esize, index, val));
                return true;
            },
            0x05 => { // SMOV
                if (esize == 3) return false;
                const a = readVec(cpu, rn);
                const raw = getLane(a, esize, index);
                const sv = sval(raw, esize);
                const out: u64 = if (q == 1) @bitCast(sv) else @as(u64, @as(u32, @truncate(@as(u64, @bitCast(sv)))));
                cpu.setR(rd, out);
                return true;
            },
            0x07 => { // UMOV / MOV (vector to general)
                const a = readVec(cpu, rn);
                const raw = getLane(a, esize, index);
                const out: u64 = if (q == 1 and esize == 3) raw else @as(u64, @as(u32, @truncate(raw)));
                cpu.setR(rd, out);
                return true;
            },
            else => return false,
        }
    }

    // AdvSIMD INS (element): 0 1 1 01110 000 imm5 0 imm4 1 Rn Rd
    // Copies one element from Vn into element dst_index of Vd.
    if ((w & 0xbfe0_0400) == 0x2e00_0400) {
        const imm5: u5 = @truncate((w >> 16) & 0x1f);
        const imm4: u4 = @truncate((w >> 11) & 0xf);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        if (imm5 == 0) return false;
        const esize: u3 = @intCast(@ctz(imm5));
        if (esize > 3) return false;
        const dst_index: u5 = imm5 >> @intCast(esize + 1);
        const src_index: u5 = @as(u5, imm4) >> @intCast(esize);
        const src = readVec(cpu, rn);
        const dst = readVec(cpu, rd);
        const val = getLane(src, esize, src_index);
        writeVec(cpu, rd, setLane(dst, esize, dst_index, val));
        return true;
    }

    // AdvSIMD EXT: 0 Q 1 01110 000 Rm 0 imm4 0 Rn Rd
    if ((w & 0xbfe0_8400) == 0x2e00_0000) {
        const q = (w >> 30) & 1;
        const imm4: u4 = @truncate((w >> 11) & 0xf);
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        if (q == 0 and imm4 >= 8) return false;
        const a = readVec(cpu, rn);
        const b = readVec(cpu, rm);
        if (q == 0) {
            var ab: [16]u8 = undefined;
            std.mem.writeInt(u64, ab[0..8], a[0], .little);
            std.mem.writeInt(u64, ab[8..16], b[0], .little);
            var out: [8]u8 = undefined;
            for (0..8) |i| out[i] = ab[@as(usize, imm4) + i];
            writeVec(cpu, rd, .{ std.mem.readInt(u64, out[0..8], .little), 0 });
        } else {
            var ab: [32]u8 = undefined;
            std.mem.writeInt(u64, ab[0..8], a[0], .little);
            std.mem.writeInt(u64, ab[8..16], a[1], .little);
            std.mem.writeInt(u64, ab[16..24], b[0], .little);
            std.mem.writeInt(u64, ab[24..32], b[1], .little);
            var out: [16]u8 = undefined;
            for (0..16) |i| out[i] = ab[@as(usize, imm4) + i];
            writeVec(cpu, rd, .{
                std.mem.readInt(u64, out[0..8], .little),
                std.mem.readInt(u64, out[8..16], .little),
            });
        }
        return true;
    }

    // AdvSIMD permute: UZP/ZIP/TRN: 0 Q 0 01110 size 0 Rm opcode(3) 10 Rn Rd
    if ((w & 0xbf20_0c00) == 0x0e00_0800) {
        const q = (w >> 30) & 1;
        const esize: u3 = @truncate((w >> 22) & 3);
        const op3: u3 = @truncate((w >> 12) & 7);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        const a = readVec(cpu, rn);
        const b = readVec(cpu, rm);
        const lanes: u32 = (if (q == 1) @as(u32, 128) else 64) / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
        const half: u32 = lanes / 2;
        var res: [2]u64 = .{ 0, 0 };
        switch (op3) {
            1, 5 => { // UZP1 / UZP2
                const off: u32 = if (op3 == 1) 0 else 1;
                for (0..half) |j| {
                    res = setLane(res, esize, @intCast(j), getLane(a, esize, @intCast(2 * j + off)));
                    res = setLane(res, esize, @intCast(half + j), getLane(b, esize, @intCast(2 * j + off)));
                }
            },
            3, 7 => { // ZIP1 / ZIP2
                const base: u32 = if (op3 == 3) 0 else half;
                for (0..half) |j| {
                    res = setLane(res, esize, @intCast(2 * j), getLane(a, esize, @intCast(base + j)));
                    res = setLane(res, esize, @intCast(2 * j + 1), getLane(b, esize, @intCast(base + j)));
                }
            },
            2, 6 => { // TRN1 / TRN2
                const off: u32 = if (op3 == 2) 0 else 1;
                for (0..half) |j| {
                    res = setLane(res, esize, @intCast(2 * j), getLane(a, esize, @intCast(2 * j + off)));
                    res = setLane(res, esize, @intCast(2 * j + 1), getLane(b, esize, @intCast(2 * j + off)));
                }
            },
            else => return false,
        }
        writeVec(cpu, rd, res);
        return true;
    }

    // AdvSIMD MOVI / MVNI / ORR / BIC immediate (encoding 0x0f00_0000)
    // Per ARM ARM AdvSIMDExpandImm:
    //   cmode<3:2> = 00: 32-bit element imm8 << (8*cmode<1:0>)
    //   cmode<3:2> = 01: 16-bit element imm8 << (8*cmode<1:0>)
    //   cmode = 12: 32-bit (imm8 << 8) | 0xff  (MSL #8)
    //   cmode = 13: 32-bit (imm8 << 16) | 0xffff (MSL #16)
    //   cmode = 14: op=0 -> 8-bit broadcast imm8; op=1 -> MOVI 2D bitmask
    //   cmode = 15: FMOV vector immediate (handled elsewhere)
    // For cmode<0> = 1 and cmode < 12, the instruction is ORR (op=0) or BIC
    // (op=1) combining with the old Vd; otherwise MOVI (op=0) / MVNI (op=1).
    if ((w & 0x1f80_0000) == 0x0f00_0000) {
        const q = (w >> 30) & 1;
        const cmode: u4 = @truncate((w >> 12) & 0xf);
        const op = (w >> 29) & 1;
        const imm8: u8 = @intCast((((w >> 16) & 7) << 5) | ((w >> 5) & 0x1f));
        const rd: u5 = @truncate(w);
        if (cmode == 0xf) return false; // FMOV vector immediate
        var lane_val: u64 = 0;
        var lane_bits: u7 = 32;
        if (cmode < 12) {
            switch (cmode >> 1) {
                0 => {
                    lane_bits = 32;
                    lane_val = @as(u64, imm8);
                },
                1 => {
                    lane_bits = 32;
                    lane_val = @as(u64, imm8) << 8;
                },
                2 => {
                    lane_bits = 32;
                    lane_val = @as(u64, imm8) << 16;
                },
                3 => {
                    lane_bits = 32;
                    lane_val = @as(u64, imm8) << 24;
                },
                4 => {
                    lane_bits = 16;
                    lane_val = @as(u64, imm8);
                },
                5 => {
                    lane_bits = 16;
                    lane_val = @as(u64, imm8) << 8;
                },
                else => unreachable,
            }
        } else if (cmode == 12) {
            lane_bits = 32;
            lane_val = (@as(u64, imm8) << 8) | 0xff;
        } else if (cmode == 13) {
            lane_bits = 32;
            lane_val = (@as(u64, imm8) << 16) | 0xffff;
        } else { // cmode == 14
            lane_bits = 8;
            lane_val = @as(u64, imm8);
        }
        const is_logic = (cmode < 12) and ((cmode & 1) == 1);
        if (is_logic) {
            // ORR (op=0) / BIC (op=1) with expanded immediate pattern.
            var pattern: u64 = 0;
            var sh: u7 = 0;
            while (sh < 64) : (sh += lane_bits) pattern |= lane_val << @intCast(sh);
            const old = readVec(cpu, rd);
            var res: [2]u64 = .{ 0, 0 };
            for (0..2) |i| {
                if (q == 0 and i == 1) continue;
                res[i] = if (op == 0) old[i] | pattern else old[i] & ~pattern;
            }
            writeVec(cpu, rd, res);
            return true;
        }
        if (cmode == 14 and op == 1) {
            // MOVI Vd.2D, #imm64: expand imm8 as a 64-bit bitmask
            var rep: u64 = 0;
            for (0..8) |i| {
                if ((imm8 >> @intCast(i)) & 1 != 0) rep |= @as(u64, 0xff) << @intCast(8 * i);
            }
            writeVec(cpu, rd, .{ rep, if (q == 1) rep else 0 });
            return true;
        }
        if (op == 1) {
            // MVNI: invert within the lane width
            const mask: u64 = (@as(u64, 1) << @intCast(lane_bits)) - 1;
            lane_val = ~lane_val & mask;
        }
        var pattern: u64 = 0;
        var sh: u7 = 0;
        while (sh < 64) : (sh += lane_bits) pattern |= lane_val << @intCast(sh);
        writeVec(cpu, rd, .{ pattern, if (q == 1) pattern else 0 });
        return true;
    }

    // AdvSIMD scalar FP three-same / two-register (FADD/FMUL/FDIV/FSUB Vd.2S etc.)
    if ((w & 0x7e20_0000) == 0x0e20_0000 and ((w >> 22) & 3) == 3) return false;

    return false;
}
