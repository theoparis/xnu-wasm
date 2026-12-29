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
    if (n != 31) cpu.v[n] = val;
}

fn getLane(val: [2]u64, esize: u3, index: u3) u64 {
    const lanes = 128 / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
    const idx = index & (lanes - 1);
    const per = 128 / lanes;
    const word = idx / (64 / per);
    const off = (idx % (64 / per)) * per;
    const mask: u64 = if (per == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(per)) - 1;
    return (val[word] >> @intCast(off)) & mask;
}

fn setLane(val: [2]u64, esize: u3, index: u3, data: u64) [2]u64 {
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

/// Returns true when the instruction was handled; false to fall through to
/// generic integer decode (or illegal).
pub fn exec(cpu: *Cpu, w: u32) StepError!bool {
    const size: u2 = @truncate((w >> 30) & 3);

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
        const imm19: i64 = signExtend((w >> 5) & 0x7ffff, 19);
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
        const b14_10: u5 = @truncate((w >> 10) & 0x1f);
        const op4: u4 = @truncate((w >> 12) & 0xf);
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);

        // 2-source FP arithmetic: bits 14..10 = 10000, op4 = bits 15..12
        // 0=FMUL 1=FDIV 2=FADD 3=FSUB 4=FMAX 5=FMIN 6=FMAXNM 7=FMINNM 8=FNMUL
        if (b14_10 == 0x10 and op4 <= 8) {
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

        // FP compare: bits 15..10 = 001000
        if ((w & 0x0000_3c00) == 0x0000_2000) {
            const zero = rm == 0;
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

        // FCSEL: bits 15..10 = 000011, cc = bits 15..12
        if ((w & 0x0000_3c00) == 0x0000_0c00) {
            const cc: u4 = @truncate((w >> 12) & 0xf);
            const val = if (condFromNzcv(cpu.nzcv, cc)) readVec(cpu, rn)[0] else readVec(cpu, rm)[0];
            writeVec(cpu, rd, .{ val, 0 });
            return true;
        }

        // 1-source FP: bits 14..10 = 10000, opcode6 = bits 20..15
        // 0=FMOV 1=FABS 2=FNEG 3=FSQRT 4=FCVT(->S) 5=FCVT(->D)
        // 8=FRINTN 9=FRINTP 10=FRINTM 11=FRINTZ 12=FRINTA 13=FRINTX 14=FRINTI
        if (b14_10 == 0x10) {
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

    // AdvSIMD three-same / two-reg / modified immediate on integer vectors
    if ((w & 0x7e00_0000) == 0x0e20_0000) {
        const q = (w >> 30) & 1;
        const size2: u3 = @truncate((w >> 22) & 3);
        const opcode: u5 = @truncate((w >> 12) & 0x1f);
        const rm: u5 = @truncate((w >> 16) & 0x1f);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const rd: u5 = @truncate(w);
        const esize: u3 = @intCast(size + 2); // 8, 16, 32, 64 bits
        const lanes: u32 = (if (q == 1) @as(u32, 128) else 64) / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
        const a = readVec(cpu, rn);
        const b = readVec(cpu, rm);
        var res: [2]u64 = .{ 0, 0 };
        const mask: u64 = if (esize == 3) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(@as(u8, 8) << esize))) - 1;
        for (0..lanes) |i| {
            const va = getLane(a, esize, @intCast(i));
            const vb = getLane(b, esize, @intCast(i));
            const r: u64 = switch (opcode) {
                0x00 => (va + vb) & mask, // ADD (8B/16H/32S)
                0x01 => switch (size2) {
                    0 => ((va & 0xff) + (vb & 0xff)) & 0xffff, // ADD pairwise partial
                    else => (va + vb) & mask,
                },
                0x02 => (va + vb + @intFromBool(cpu.hasC())) & mask, // ADC
                0x03 => (va - vb) & mask, // SUB
                0x04 => (va - vb - @intFromBool(cpu.hasC())) & mask, // SBC
                0x08 => va + vb, // ADD 64-bit
                0x0a => va - vb, // SUB 64-bit
                0x0f => va ^ vb, // EOR
                0x11 => va & vb, // AND
                0x13 => va | vb, // ORR
                0x10 => va & ~vb, // BIC
                0x1f => va | ~vb, // ORN
                0x16 => if (vb >= 64) 0 else va << @intCast(vb), // USHL/LSL
                0x17 => if (vb >= 64) 0 else va >> @intCast(vb), // USHR
                0x18 => @bitCast(@as(i64, @bitCast(va)) >> @intCast(@min(vb, 63))), // SSHR
                else => return false,
            };
            res = setLane(res, esize, @intCast(i), r);
        }
        writeVec(cpu, rd, res);
        return true;
    }

    // AdvSIMD DUP (general register): 0 Q 0 01110000 imm5 000011 Rn Rd
    if ((w & 0xbf00_0000) == 0x0e00_0000 and ((w >> 10) & 0x3f) == 0x03) {
        const q = (w >> 30) & 1;
        const imm5: u5 = @truncate((w >> 16) & 0x1f);
        const rd: u5 = @truncate(w);
        const rn: u5 = @truncate((w >> 5) & 0x1f);
        const esize: u3 = @intCast(@ctz(imm5));
        const raw: u64 = cpu.r(rn);
        const lane_bits: u6 = @intCast(@as(u8, 8) << esize);
        const src: u64 = if (esize == 3) raw else raw & ((@as(u64, 1) << lane_bits) - 1);
        const lanes: u32 = (if (q == 1) @as(u32, 128) else 64) / (@as(u32, 1) << @as(u5, @intCast(esize + 3)));
        var res: [2]u64 = .{ 0, 0 };
        for (0..lanes) |i| res = setLane(res, esize, @intCast(i), src);
        writeVec(cpu, rd, res);
        return true;
    }

    // AdvSIMD three-same logical (AND/BIC/ORR/ORN/EOR/BSL/BIT/BIF)
    if ((w & 0x1f00_0000) == 0x0e00_0000 and ((w >> 10) & 0x3f) == 0x07) {
        const q = (w >> 30) & 1;
        const u = (w >> 29) & 1;
        const lsize: u2 = @truncate((w >> 22) & 3);
        const a = readVec(cpu, @truncate((w >> 5) & 0x1f));
        const b = readVec(cpu, @truncate((w >> 16) & 0x1f));
        const d = readVec(cpu, @truncate(w));
        var res: [2]u64 = .{ 0, 0 };
        for (0..2) |i| {
            res[i] = switch ((u << 2) | lsize) {
                0 => a[i] & b[i], // AND
                1 => a[i] & ~b[i], // BIC
                2 => a[i] | b[i], // ORR
                3 => a[i] | ~b[i], // ORN
                4 => a[i] ^ b[i], // EOR
                5 => (a[i] & b[i]) | (~a[i] & d[i]), // BSL
                6 => (a[i] & b[i]) | (~a[i] & d[i]), // BIT (approx)
                7 => (a[i] & ~b[i]) | (~a[i] & d[i]), // BIF (approx)
                else => unreachable,
            };
        }
        if (q == 0) res[1] = 0;
        writeVec(cpu, @truncate(w), res);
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
                0 => { lane_bits = 32; lane_val = @as(u64, imm8); },
                1 => { lane_bits = 32; lane_val = @as(u64, imm8) << 8; },
                2 => { lane_bits = 32; lane_val = @as(u64, imm8) << 16; },
                3 => { lane_bits = 32; lane_val = @as(u64, imm8) << 24; },
                4 => { lane_bits = 16; lane_val = @as(u64, imm8); },
                5 => { lane_bits = 16; lane_val = @as(u64, imm8) << 8; },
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
