// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! zstd decompression for the wasm XNU kernel's boot initrd.

const std = @import("std");
const zstd = std.compress.zstd;

const magic: u32 = 0xFD2FB528;

fn parseHeader(data: []const u8) ?zstd.Decompress.Frame.Zstandard.Header {
    if (data.len < 4) return null;
    var in: std.Io.Reader = .fixed(data);
    const m = in.takeInt(u32, .little) catch return null;
    if (m != magic) return null;
    return zstd.Decompress.Frame.Zstandard.Header.decode(&in) catch null;
}

/// Size of the decompressed archive, from the zstd frame header; 0 on error.
export fn wasm_zstd_size(src: [*]const u8, size: u64) callconv(.c) u64 {
    const data = src[0..@intCast(size)];
    const hdr = parseHeader(data) orelse return 0;
    return hdr.content_size orelse 0;
}

/// Decompress src into dst; returns bytes written, or -1 on error.
/// dst must have room for the content size plus one zstd block (128 KiB).
export fn wasm_zstd_decompress(src: [*]const u8, size: u64, dst: [*]u8, cap: u64) callconv(.c) i64 {
    const data = src[0..@intCast(size)];
    const out = dst[0..@intCast(cap)];
    const hdr = parseHeader(data) orelse return -1;
    const win = hdr.windowSize() orelse return -1;
    if (win == 0 or win > std.math.maxInt(u32)) return -1;
    var in: std.Io.Reader = .fixed(data);
    var w: std.Io.Writer = .fixed(out);
    var d: zstd.Decompress = .init(&in, &.{}, .{ .window_len = @intCast(win) });
    const n = d.reader.streamRemaining(&w) catch return -1;
    return @intCast(n);
}
