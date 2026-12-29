// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Alternative host backend using WASI preview1 imports, used to run the
//! real wasm64 kernel + real XNU C objects under wasmtime 52+ (memory64)
//! for verification without a browser. Selected with `-Dwasi-host=true`.
//! Guest files are served from an embedded rootfs subset.

const std = @import("std");

extern "wasi_snapshot_preview1" fn fd_write(fd: i32, iovs: i32, iovs_len: i32, nwritten: i32) i32;

/// The iOS 27 file the sample guest reads (fetched via ipsw ranged streaming).
const system_version_plist = @embedFile("embedded_rootfs/SystemVersion.plist");
/// The guest Mach-O image (built by host/build-guest.sh).
const guest_macho = @embedFile("embedded_rootfs/hello.macho");

fn writeFd(fd: i32, bytes: []const u8) isize {
    var iov: [2]u32 = .{ @truncate(@intFromPtr(bytes.ptr)), @truncate(bytes.len) };
    var nw: u32 = 0;
    const rc = fd_write(fd, @intCast(@intFromPtr(&iov)), 1, @intCast(@intFromPtr(&nw)));
    if (rc != 0) return -5;
    return @intCast(nw);
}

var open_pos: usize = 0;
var open_kind: u8 = 0; // 0 none, 1 plist

pub fn write(fd: u32, ptr: [*]const u8, len: usize) isize {
    return writeFd(if (fd == 2) 2 else 1, ptr[0..len]);
}

pub fn log(ptr: [*]const u8, len: usize) void {
    _ = writeFd(2, ptr[0..len]);
}

pub fn open(path: [*]const u8, len: usize, flags: u32, mode: u32) i32 {
    _ = flags;
    _ = mode;
    const p = path[0..len];
    if (std.mem.eql(u8, p, "/System/Library/CoreServices/SystemVersion.plist")) {
        open_kind = 1;
        open_pos = 0;
        return 4;
    }
    if (std.mem.eql(u8, p, "/guest.macho")) {
        open_kind = 2;
        open_pos = 0;
        return 4;
    }
    return -2;
}

pub fn read(fd: i32, ptr: [*]u8, len: usize) isize {
    _ = fd;
    const data: []const u8 = if (open_kind == 2) guest_macho else if (open_kind == 1) system_version_plist else return -9;
    if (open_pos >= data.len) return 0;
    const n = @min(len, data.len - open_pos);
    @memcpy(ptr[0..n], data[open_pos .. open_pos + n]);
    open_pos += n;
    return @intCast(n);
}

pub fn lseek(fd: i32, off: i64, whence: i32) i64 {
    _ = fd;
    const data: []const u8 = if (open_kind == 2) guest_macho else if (open_kind == 1) system_version_plist else return -9;
    var pos: i64 = off;
    if (whence == 1) pos += @intCast(open_pos) else if (whence == 2) pos += @intCast(data.len);
    if (pos < 0) return -22;
    open_pos = @intCast(@min(@as(u64, @intCast(pos)), data.len));
    return pos;
}

fn writeStat(out: [*]u8, size: u64) void {
    @memset(out[0..76], 0);
    const b = out[0..76];
    std.mem.writeInt(u64, b[0..8], 0, .little);
    std.mem.writeInt(u64, b[8..16], 1, .little);
    std.mem.writeInt(u32, b[16..20], 0o100644, .little);
    std.mem.writeInt(u32, b[20..24], 1, .little);
    std.mem.writeInt(u64, b[64..72], size, .little);
}

pub fn stat(path: [*]const u8, len: usize, out: [*]u8) i32 {
    const p = path[0..len];
    if (std.mem.eql(u8, p, "/System/Library/CoreServices/SystemVersion.plist")) {
        writeStat(out, system_version_plist.len);
        return 0;
    }
    if (std.mem.eql(u8, p, "/guest.macho")) {
        writeStat(out, guest_macho.len);
        return 0;
    }
    return -2;
}

pub fn fstat(fd: i32, out: [*]u8) i32 {
    _ = fd;
    if (open_kind == 2) writeStat(out, guest_macho.len) else if (open_kind == 1) writeStat(out, system_version_plist.len) else return -9;
    return 0;
}

pub fn close(fd: i32) i32 {
    _ = fd;
    open_kind = 0;
    return 0;
}

pub fn clock() u64 {
    return 1_000_000;
}

pub fn exit(code: u32) noreturn {
    var buf: [48]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "\nxnu: guest exited ({d})\n", .{code}) catch "";
    _ = writeFd(1, s);
    @trap();
}
