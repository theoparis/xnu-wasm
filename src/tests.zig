// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
const std = @import("std");
const cpu = @import("cpu.zig");
const mmu = @import("mmu.zig");

test "bitmask immediate decoding" {
    // Known ARM64 bitmask immediates: ORR x0, xzr, #0xff -> N=0 immr=0 imms=7
    const Cpu = cpu.Cpu;
    const f = comptime struct {
        fn mask(n: u1, immr: u6, imms: u6, sf: u1) ?u64 {
            return Cpu.bitmaskImm(n, immr, imms, sf);
        }
    }.mask;
    try std.testing.expectEqual(@as(?u64, 0xff), f(1, 0, 7, 1));
    try std.testing.expectEqual(@as(?u64, 0xf0f0_f0f0_f0f0_f0f0), f(0, 4, 51, 1));
    try std.testing.expectEqual(@as(?u64, 0x5555_5555_5555_5555), f(0, 0, 60, 1));
}

test "Sv48 map and translate" {
    var backing: [0x40000]u8 align(4096) = undefined;
    var alloc = mmu.Allocator.init(std.heap.page_allocator, @intFromPtr(&backing), backing.len);
    var m = mmu.Mmu.init(&alloc);
    const pa = try alloc.allocPages(1);
    try m.mapPage(0x1_0000, pa, mmu.pte_r | mmu.pte_w | mmu.pte_x | mmu.pte_u);
    try std.testing.expectEqual(pa, try m.translate(0x1_0020, .read));
    try std.testing.expectError(error.Fault, m.translate(0x2_0020, .read));
}

test "read-only exec page translation" {
    var backing: [0x40000]u8 align(4096) = undefined;
    var alloc = mmu.Allocator.init(std.heap.page_allocator, @intFromPtr(&backing), backing.len);
    var m = mmu.Mmu.init(&alloc);
    const pa = try alloc.allocPages(1);
    try m.mapPage(0x100004000, pa, mmu.pte_r | mmu.pte_x | mmu.pte_u);
    try std.testing.expectEqual(pa, try m.translate(0x1000045c4, .read));
    try std.testing.expectEqual(pa, try m.translate(0x1000045c4, .exec));
    try std.testing.expectError(error.Fault, m.translate(0x1000045c4, .write));
}

const TestCpu = struct {
    var backing: [0x100000]u8 align(4096) = undefined;
    var alloc: mmu.Allocator = undefined;
    var m: mmu.Mmu = undefined;
    var c: cpu.Cpu = undefined;
    var code_pa: u64 = 0;
    var data_pa: u64 = 0;

    fn reset() !void {
        alloc = mmu.Allocator.init(std.heap.page_allocator, @intFromPtr(&backing), backing.len);
        m = mmu.Mmu.init(&alloc);
        c = cpu.Cpu.init(&m);
        code_pa = try alloc.allocPages(4);
        try m.mapPage(0x1000000, code_pa, mmu.pte_r | mmu.pte_w | mmu.pte_x | mmu.pte_u);
        data_pa = try alloc.allocPages(4);
        try m.mapPage(0x2000000, data_pa, mmu.pte_r | mmu.pte_w | mmu.pte_u);
        c.pc = 0x1000000;
    }

    fn code(insns: []const u32) void {
        const p: [*]u32 = @ptrFromInt(@as(usize, @intCast(code_pa)));
        for (insns, 0..) |w, i| p[i] = w;
    }

    fn run(insns: []const u32) !void {
        code(insns);
        for (insns) |_| {
            const ev = c.run(1);
            if (ev == .illegal) return error.Illegal;
            if (ev == .fault) return error.Fault;
        }
    }
};

test "32-bit UBFM/LSL immediate" {
    try TestCpu.reset();
    // mov w8, #1 ; lsl w8, w8, #1 (UBFM w8, w8, #31, #30); mov w0, w8
    try TestCpu.run(&.{ 0x52800028, 0x531f7908 });
    try std.testing.expectEqual(@as(u64, 2), TestCpu.c.x[8]);
}

test "add/sub shifted register uses imm6 shift amount" {
    try TestCpu.reset();
    // movz x9, #0x100 ; movz x8, #2 ; add x0, x9, x8, lsl #5 ; sub x1, x9, x8, lsr #1
    try TestCpu.run(&.{
        0xd2802009,
        0xd2800048,
        0x8b081520,
        0xcb480521,
    });
    try std.testing.expectEqual(@as(u64, 0x140), TestCpu.c.x[0]);
    try std.testing.expectEqual(@as(u64, 0xff), TestCpu.c.x[1]);
}

test "ldrsb sign-extends byte into 64-bit register" {
    try TestCpu.reset();
    try TestCpu.c.writeMem(0x2000000, 1, 0xff);
    TestCpu.c.x[10] = 0x2000000;
    // ldrsb x0, [x10]
    try TestCpu.run(&.{0x39800140});
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffff), TestCpu.c.x[0]);
}

test "ldrsb into w0 zero-extends sign-extended 32-bit value" {
    try TestCpu.reset();
    try TestCpu.c.writeMem(0x2000000, 1, 0xff);
    TestCpu.c.x[10] = 0x2000000;
    // ldrsb w0, [x10] = 0x39c00140 -> sign extended 32-bit 0xffffffff, zero-extended to x0
    try TestCpu.run(&.{0x39c00140});
    try std.testing.expectEqual(@as(u64, 0x0000_0000_ffff_ffff), TestCpu.c.x[0]);
}

test "UMULH and SMULH" {
    try TestCpu.reset();
    TestCpu.c.x[8] = 0x8000_0000_0000_0000;
    TestCpu.c.x[9] = 2;
    // umulh x9, x8, x9 ; smulh x10, x8, x9
    try TestCpu.run(&.{ 0x9bc97d09, 0x9b497d0a });
    try std.testing.expectEqual(@as(u64, 1), TestCpu.c.x[9]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffff), TestCpu.c.x[10]);
}

test "AdvSIMD MOVI 16B broadcast and 2D bitmask" {
    try TestCpu.reset();
    // movi v0.16b, #0x0f ; movi v1.16b, #0x14 ; movi v2.2d, #0
    try TestCpu.run(&.{ 0x4f00e5e0, 0x4f00e681, 0x4f00e402 });
    try std.testing.expectEqual(@as(u64, 0x0f0f_0f0f_0f0f_0f0f), TestCpu.c.v[0][0]);
    try std.testing.expectEqual(@as(u64, 0x0f0f_0f0f_0f0f_0f0f), TestCpu.c.v[0][1]);
    try std.testing.expectEqual(@as(u64, 0x1414_1414_1414_1414), TestCpu.c.v[1][0]);
    try std.testing.expectEqual(@as(u64, 0), TestCpu.c.v[2][0]);
    try std.testing.expectEqual(@as(u64, 0), TestCpu.c.v[2][1]);
}

test "AdvSIMD LDP/STP Q registers copies 16 bytes each" {
    try TestCpu.reset();
    try TestCpu.c.writeMem(0x2000000, 8, 0x1122_3344_5566_7788);
    try TestCpu.c.writeMem(0x2000008, 8, 0x99aa_bbcc_ddee_ff00);
    try TestCpu.c.writeMem(0x2000010, 8, 0x0123_4567_89ab_cdef);
    try TestCpu.c.writeMem(0x2000018, 8, 0xfedc_ba98_7654_3210);
    TestCpu.c.x[10] = 0x2000000;
    TestCpu.c.x[12] = 0x2000100;
    // ldp q0, q1, [x10] ; stp q0, q1, [x12]
    try TestCpu.run(&.{ 0xad400540, 0xad000580 });
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), TestCpu.c.v[0][0]);
    try std.testing.expectEqual(@as(u64, 0x99aa_bbcc_ddee_ff00), TestCpu.c.v[0][1]);
    try std.testing.expectEqual(@as(u64, 0x0123_4567_89ab_cdef), TestCpu.c.v[1][0]);
    try std.testing.expectEqual(@as(u64, 0xfedc_ba98_7654_3210), TestCpu.c.v[1][1]);
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), try TestCpu.c.readMem(0x2000100, 8, false));
    try std.testing.expectEqual(@as(u64, 0x99aa_bbcc_ddee_ff00), try TestCpu.c.readMem(0x2000108, 8, false));
    try std.testing.expectEqual(@as(u64, 0x0123_4567_89ab_cdef), try TestCpu.c.readMem(0x2000110, 8, false));
    try std.testing.expectEqual(@as(u64, 0xfedc_ba98_7654_3210), try TestCpu.c.readMem(0x2000118, 8, false));
}

test "AdvSIMD UMINV and strlen probe" {
    try TestCpu.reset();
    // v0 = "abcdefghijklmnop" (no zero); v1 = "abcdefghijklmno\0"
    TestCpu.c.v[0] = .{ 0x6463626166656468, 0x716f6e6d6c6b6a69 };
    TestCpu.c.v[1] = .{ 0x6463626166656468, 0x006f6e6d6c6b6a69 };
    // uminv b2, v0.16b  (0x6e31a802) ; uminv b3, v1.16b (0x6e31a823)
    // fmov w4, s3 (0x1e260064)
    try TestCpu.run(&.{ 0x6e31a802, 0x6e31a823, 0x1e260064 });
    try std.testing.expectEqual(@as(u64, 0x61), TestCpu.c.v[2][0] & 0xff);
    try std.testing.expectEqual(@as(u64, 0x00), TestCpu.c.v[3][0] & 0xff);
    try std.testing.expectEqual(@as(u64, 0), TestCpu.c.x[4] & 0xffffffff);
}

test "AdvSIMD FMOV scalar immediate" {
    try TestCpu.reset();
    // fmov d10, #0.5 ; fmov d11, #1.0 ; fmov d13, #16.0 ; fmov s1, #-2.0
    try TestCpu.run(&.{ 0x1e6c100a, 0x1e6e100b, 0x1e66100d, 0x1e301001 });
    try std.testing.expectEqual(@as(u64, 0x3fe0_0000_0000_0000), TestCpu.c.v[10][0]);
    try std.testing.expectEqual(@as(u64, 0x3ff0_0000_0000_0000), TestCpu.c.v[11][0]);
    try std.testing.expectEqual(@as(u64, 0x4030_0000_0000_0000), TestCpu.c.v[13][0]);
    try std.testing.expectEqual(@as(u64, 0xc000_0000), TestCpu.c.v[1][0]);
}

test "AdvSIMD libpthread key-slot select sequence" {
    inline for (.{ [2]u64{ 1, 2 }, [2]u64{ 2, 1 } }) |mask| {
        try TestCpu.reset();
        TestCpu.c.sp = 0x2000800;
        TestCpu.c.x[13] = 0x2000100;
        TestCpu.c.x[9] = 0x2000200;
        TestCpu.c.x[20] = 0x1234;
        TestCpu.c.v[0] = .{ 0xffff_ffff_ffff_ffff, 0 };
        TestCpu.c.v[2] = mask;
        // fmov d1, x13 ; mov.d v1[1], x9 ; xtn.2s v0, v0 ; and.8b v0, v0, v2
        // umaxp.2s v0, v0, v0 ; fmov w9, s0 ; mov w10, #2 ; sub w9, w10, w9
        // mov x10, sp ; bfi x10, x9, #3, #1 ; and x9, x9, #0xff ; str q1, [sp] ; ldr x10, [x10]
        try TestCpu.run(&.{
            0x9e6701a1, 0x4e181d21, 0x0ea12800, 0x0e221c00, 0x2ea0a400, 0x1e260009,
            0x5280004a, 0x4b090149, 0x910003ea, 0xb37d012a, 0x92401d29, 0x3d8003e1,
            0xf940014a,
        });
        try std.testing.expect(TestCpu.c.x[10] == 0x2000100 or TestCpu.c.x[10] == 0x2000200);
    }
}
