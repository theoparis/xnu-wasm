// SPDX-License-Identifier: APL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! WASI entry point for running xnu-wasm.wasm under wasmtime 52+ (memory64).
//! Allows testing the real wasm64 kernel + real XNU C objects without a browser.
//! Args: <guest.macho> [budget] [--trace]

const std = @import("std");
const kernel = @import("kernel.zig");
const xnu_glue = @import("xnu_glue.zig");

comptime {
    _ = xnu_glue;
}

var guest_buf: [16 * 1024 * 1024]u8 align(16) = undefined;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var args_buf: [16][256]u8 = undefined;
    var arg_count: usize = 0;
    var arg_iters = init.minimal.args.iterate();
    while (arg_iters.next()) |a| {
        if (arg_count >= args_buf.len) break;
        const n = @min(a.len, args_buf[arg_count].len);
        @memcpy(args_buf[arg_count][0..n], a[0..n]);
        arg_count += 1;
    }
    if (arg_count < 2) {
        _ = std.Io.File.stdout().writeStreamingAll(io, "usage: xnu-wasm <guest.macho> [budget]\n") catch {};
        return 2;
    }
    const guest_len = blk: {
        var len: usize = 0;
        var it = init.minimal.args.iterate();
        _ = it.skip();
        const a = it.next() orelse break :blk 0;
        len = a.len;
        break :blk len;
    };
    _ = guest_len;
    var it = init.minimal.args.iterate();
    _ = it.skip();
    const guest_arg = it.next().?;
    const budget_arg = it.next();
    const budget: usize = if (budget_arg) |b|
        std.fmt.parseInt(usize, b, 10) catch 200_000_000
    else
        200_000_000;

    var guest_path: [256]u8 = undefined;
    const gp_len = @min(guest_arg.len, guest_path.len);
    @memcpy(guest_path[0..gp_len], guest_arg[0..gp_len]);

    const file = std.Io.Dir.openFileAbsolute(io, guest_path[0..gp_len], .{}) catch |e| {
        var msg: [128]u8 = undefined;
        const s = std.fmt.bufPrint(&msg, "xnu-wasm: cannot open {s}: {s}\n", .{ guest_path[0..gp_len], @errorName(e) }) catch "";
        _ = std.Io.File.stdout().writeStreamingAll(io, s) catch {};
        return 1;
    };
    defer file.close(io);
    const n = file.readStreaming(io, &guest_buf) catch 0;
    if (n == 0) return 1;

    kernel.init();
    const guest_data = guest_buf[0..n];
    const bias: u64 = 0;
    _ = kernel.loadMachO(guest_data, bias) catch |e| {
        var msg: [128]u8 = undefined;
        const s = std.fmt.bufPrint(&msg, "xnu-wasm: loadMachO failed: {s}\n", .{@errorName(e)}) catch "";
        _ = std.Io.File.stdout().writeStreamingAll(io, s) catch {};
        return 1;
    };

    var slices: usize = 0;
    while (slices < 100000) : (slices += 1) {
        const ev = kernel.xnu_run(budget);
        if (ev != 1) {
            var msg: [128]u8 = undefined;
            const s = std.fmt.bufPrint(&msg, "\nxnu: exit event={d} pc=0x{x} x0=0x{x}\n", .{ ev, kernel.xnu_get_pc(), kernel.xnu_get_x0() }) catch "";
            _ = std.Io.File.stdout().writeStreamingAll(io, s) catch {};
            return if (ev == 2) 0 else 1;
        }
    }
    return 1;
}
