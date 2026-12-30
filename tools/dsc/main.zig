// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Build a monolithic `dyld_shared_cache_arm64e` from minimal-export dylibs
//! produced by `xnu-dsc-helper` plus the helper's resolved page blobs
//! (`stubs.bin`, `gotpages.bin`, optional `datapages.bin`).
//!
//! Design:
//!   - Every 4 KiB page from dylib segments, cache stubs, cache GOT pages and
//!     target data pages is kept intact (original bytes, code, section offsets)
//!     and packed into 4 contiguous mappings by protection class:
//!       0: header / image tables / path strings (r--)
//!       1: shared cache data pages (GOT + fetched data pages) (rw-)
//!       2: executable pages (dylib __TEXT + cache stubs) (r-x)
//!       3: dylib data pages (rw-)
//!     Mapping i satisfies Address - FileOffset == SharedRegionStart, so
//!     byte at VA V is stored at file offset V - SharedRegionStart.
//!   - All pointers written by the helper carry a helper slide (`slide0`).
//!     We pre-bind data and GOT slots directly to their target's final unslid
//!     VA inside this cache and emit classic `LC_DYLD_INFO_ONLY` rebase
//!     streams (type pointer only, zero bind opcodes) so dyld never runs
//!     cross-library symbol lookups for these images.
//!   - ADRP and B/BL instructions are relocated arithmetically in the packed
//!     executable pages (page/branch immediates only; low-12 offsets of pages
//!     and bytes inside pages are preserved).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

fn align_up(x: anytype, a: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    const aa: T = @intCast(a);
    return (x + aa - 1) & ~(aa - 1);
}
const PAGE: u64 = 0x1000;

fn readU32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}
fn readU64(b: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, b[off..][0..8], .little);
}
fn writeU32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}
fn writeU64(b: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, b[off..][0..8], v, .little);
}
fn putUleb(list: *std.ArrayList(u8), alloc: Allocator, v_in: u64) !void {
    var v = v_in;
    while (true) {
        var byte: u8 = @truncate(v & 0x7f);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        try list.append(alloc, byte);
        if (v == 0) break;
    }
}
fn readUleb(b: []const u8, pos: *usize) u64 {
    var result: u64 = 0;
    var shift: u7 = 0;
    while (pos.* < b.len) {
        const byte = b[pos.*];
        pos.* += 1;
        if (shift < 64) {
            result |= @as(u64, byte & 0x7f) << @intCast(shift);
        }
        if ((byte & 0x80) == 0) break;
        shift +|= 7;
    }
    return result;
}

const TrieNode = struct {
    term: []const u8 = &.{},
    edges: []TrieEdge = &.{},
    out_off: u32 = 0,
};
const TrieEdge = struct {
    label: []const u8,
    child: *TrieNode,
};

fn parseAndRelocTrie(
    alloc: Allocator,
    raw: []const u8,
    off: usize,
    old_text_va: u64,
    new_text_va: u64,
    pages: *std.AutoHashMap(u64, *Page),
    visited: *std.AutoHashMap(usize, *TrieNode),
    reloc_count: *usize,
    miss_count: *usize,
) !*TrieNode {
    if (visited.get(off)) |existing| return existing;
    const node = try alloc.create(TrieNode);
    node.* = .{};
    try visited.put(alloc, off, node);
    var p = off;
    const tsz: usize = @intCast(readUleb(raw, &p));
    if (tsz > 0 and p + tsz <= raw.len) {
        const tend = p + tsz;
        const tstart = p;
        const flags = readUleb(raw, &p);
        const kind = flags & 0x03;
        const is_reexport = (flags & 0x08) != 0;
        const is_stub_resolver = (flags & 0x10) != 0;
        if (!is_reexport and kind != 0x02) {
            var out: std.ArrayList(u8) = .empty;
            try putUleb(&out, alloc, flags);
            const addr = readUleb(raw, &p);
            const old_va = old_text_va +% addr;
            if (pages.get(old_va & ~@as(u64, 0xfff))) |pg| {
                const new_va = pg.new_va + (old_va & 0xfff);
                try putUleb(&out, alloc, new_va -% new_text_va);
                reloc_count.* += 1;
            } else {
                try putUleb(&out, alloc, addr);
                miss_count.* += 1;
            }
            if (is_stub_resolver and p < tend) {
                const resolver = readUleb(raw, &p);
                const old_r = old_text_va +% resolver;
                if (pages.get(old_r & ~@as(u64, 0xfff))) |pg| {
                    const new_r = pg.new_va + (old_r & 0xfff);
                    try putUleb(&out, alloc, new_r -% new_text_va);
                    reloc_count.* += 1;
                } else {
                    try putUleb(&out, alloc, resolver);
                    miss_count.* += 1;
                }
            }
            if (p < tend) try out.appendSlice(alloc, raw[p..tend]);
            node.term = out.items;
        } else {
            node.term = raw[tstart..tend];
        }
        p = tend;
    }
    if (p < raw.len) {
        const nchild = raw[p];
        p += 1;
        const edges = try alloc.alloc(TrieEdge, nchild);
        var ci: usize = 0;
        while (ci < nchild and p < raw.len) : (ci += 1) {
            const z = std.mem.indexOfScalarPos(u8, raw, p, 0) orelse raw.len;
            const label = raw[p..z];
            p = if (z < raw.len) z + 1 else raw.len;
            const child_off: usize = @intCast(readUleb(raw, &p));
            const child = if (child_off < raw.len)
                try parseAndRelocTrie(alloc, raw, child_off, old_text_va, new_text_va, pages, visited, reloc_count, miss_count)
            else
                try alloc.create(TrieNode);
            edges[ci] = .{ .label = label, .child = child };
        }
        node.edges = edges[0..ci];
    }
    return node;
}

fn collectTrieOrder(alloc: Allocator, node: *TrieNode, order: *std.ArrayList(*TrieNode), seen: *std.AutoHashMap(*TrieNode, void)) !void {
    if (seen.contains(node)) return;
    try seen.put(alloc, node, {});
    try order.append(alloc, node);
    for (node.edges) |e| try collectTrieOrder(alloc, e.child, order, seen);
}

fn relocateExportTrie(
    alloc: Allocator,
    raw: []const u8,
    old_text_va: u64,
    new_text_va: u64,
    pages: *std.AutoHashMap(u64, *Page),
    reloc_count: *usize,
    miss_count: *usize,
) ![]u8 {
    if (raw.len == 0) return &.{};
    var visited: std.AutoHashMap(usize, *TrieNode) = .empty;
    const root = try parseAndRelocTrie(alloc, raw, 0, old_text_va, new_text_va, pages, &visited, reloc_count, miss_count);
    var order: std.ArrayList(*TrieNode) = .empty;
    var seen: std.AutoHashMap(*TrieNode, void) = .empty;
    try collectTrieOrder(alloc, root, &order, &seen);
    var out: std.ArrayList(u8) = .empty;
    var iter: usize = 0;
    while (iter < 12) : (iter += 1) {
        var changed = false;
        var pos: u32 = 0;
        for (order.items) |n| {
            if (n.out_off != pos) {
                n.out_off = pos;
                changed = true;
            }
            var tmp: std.ArrayList(u8) = .empty;
            try putUleb(&tmp, alloc, n.term.len);
            pos += @intCast(tmp.items.len + n.term.len + 1);
            for (n.edges) |e| {
                tmp.clearRetainingCapacity();
                try putUleb(&tmp, alloc, e.child.out_off);
                pos += @intCast(e.label.len + 1 + tmp.items.len);
            }
        }
        if (!changed and iter > 0) break;
    }
    for (order.items) |n| {
        try putUleb(&out, alloc, n.term.len);
        try out.appendSlice(alloc, n.term);
        try out.append(alloc, @intCast(n.edges.len));
        for (n.edges) |e| {
            try out.appendSlice(alloc, e.label);
            try out.append(alloc, 0);
            try putUleb(&out, alloc, e.child.out_off);
        }
    }
    return out.items;
}

fn sext(v: u64, bits: u6) i64 {
    const shift: u6 = @intCast(64 - @as(u7, bits));
    const u: i64 = @bitCast(v << shift);
    return u >> shift;
}

const ImgInfo = struct { text_va: u64, text_size: u32, path: []const u8 };

const Seg = struct {
    name: []const u8,
    vmaddr: u64,
    vmsize: u64,
    fileoff: u64,
    filesize: u64,
    maxprot: u32,
    initprot: u32,
    flags: u32,
    orig_cmd: []const u8,
    nsects: u32,
    kept: bool,
    copy_size: u64 = 0,
    new_vmaddr: u64 = 0,
    new_vmsize: u64 = 0,
    new_fileoff: u64 = 0,
    new_idx: u32 = 0,
};

const Image = struct {
    name: []const u8,
    cpu: u32,
    sub: u32,
    flags: u32,
    install_name: []const u8 = "",
    uuid_bytes: []const u8 = &.{},
    segs: std.ArrayList(Seg) = .empty,
    other_cmds: std.ArrayList([]const u8) = .empty,
    trie: []const u8 = &.{},
    trie_cmd: []const u8 = &.{},
    text_seg_idx: usize = 0,
    first_text_sec_off: u32 = 0x10000,
    new_text_vmaddr: u64 = 0,
    rebase_blob: std.ArrayList(u8) = .empty,
    link_trie_off_in_seg: u64 = 0,
    link_new_fileoff: u64 = 0,
    rebase_new_fileoff: u64 = 0,
    rebase_new_size: u32 = 0,
    extra_got_seg: bool = false, // this image hosts the shared GOT segment
    extra_got_seg_idx: u32 = 0,
};

const Page = struct {
    old_va: u64,
    data: [4096]u8 = @splat(0),
    prot: u8 = 1, // R=1 W=2 X=4 (union of needed permissions)
    group: u8 = 0, // 0 unassigned, 1 RX, 2 dylib data, 3 shared GOT/data
    in_seg: bool = false,
    has_data: bool = false, // populated from segment/stub/got/datapage bytes
    insn_bits: [128]u8 = @splat(0), // 1 bit per 4-byte word that is an instruction
    new_va: u64 = 0,
};

fn pageGroupForSeg(initprot: u32) u8 {
    if ((initprot & 4) != 0) return 1;
    return 2;
}

fn isZerofillFlags(sflags: u32) bool {
    const t = sflags & 0xff;
    return t == 0x1 or t == 0xc or t == 0x12;
}

fn loadPageBlob(io: Io, alloc: Allocator, path: []const u8, magic: u32, pages: *std.AutoHashMap(u64, *Page), kind: enum { stubs, got, data }) !usize {
    const scratch = std.heap.page_allocator;
    const raw = Dir.cwd().readFileAlloc(io, path, scratch, .unlimited) catch return 0;
    defer scratch.free(raw);
    if (raw.len < 8 or readU32(raw, 0) != magic) return 0;
    const count = readU32(raw, 4);
    var off: usize = 8;
    var done: usize = 0;
    var i: u32 = 0;
    while (i < count and off + 4104 <= raw.len) : (i += 1) {
        const va = readU64(raw, off);
        const pdata = raw[off + 8 .. off + 8 + 4096];
        off += 4104;
        const gop = try pages.getOrPut(alloc, va & ~@as(u64, 0xfff));
        if (!gop.found_existing) {
            const p = try alloc.create(Page);
            p.* = .{ .old_va = va & ~@as(u64, 0xfff) };
            gop.value_ptr.* = p;
        }
        const p = gop.value_ptr.*;
        switch (kind) {
            .stubs => {
                if (!p.in_seg) {
                    @memcpy(&p.data, pdata);
                    p.has_data = true;
                }
                @memset(&p.insn_bits, 0xff);
                p.prot |= 5;
                if (p.group == 0) p.group = 1;
            },
            .got => {
                // Overlay only non-zero resolved GOT qwords so segment bytes on
                // a shared page stay intact.
                var q: usize = 0;
                while (q < 512) : (q += 1) {
                    const v = readU64(pdata, q * 8);
                    if (v != 0) writeU64(&p.data, q * 8, v);
                }
                p.prot |= 3;
                if (p.group == 0) p.group = if (p.in_seg) 2 else 3;
            },
            .data => {
                if (!p.has_data and !p.in_seg) {
                    @memcpy(&p.data, pdata);
                    p.has_data = true;
                }
                p.prot |= 3;
                if (p.group == 0) p.group = 3;
            },
        }
        done += 1;
    }
    return done;
}

fn buildImagePages(alloc: Allocator, pages: *std.AutoHashMap(u64, *Page), img: *Image, raw: []const u8) !void {
    for (img.segs.items) |*sg| {
        if (!sg.kept) continue;
        // __LINKEDIT is given a unique per-image synthetic range below so images
        // that share a placeholder __LINKEDIT VA do not overwrite each other's
        // export tries or rebase streams.
        if (std.mem.eql(u8, sg.name, "__LINKEDIT")) continue;
        // Back pages covering the file data we actually have (bss pages
        // beyond copy_size are only backed for small segments).
        const span_len = @max(sg.copy_size, if (sg.vmsize <= 16 * 1024 * 1024) sg.vmsize else 0);
        const span_end = align_up(sg.vmaddr + span_len, PAGE);
        const first_page = sg.vmaddr & ~@as(u64, 0xfff);
        var pv = first_page;
        while (pv < span_end) : (pv += PAGE) {
            const gop = try pages.getOrPut(alloc, pv);
            if (!gop.found_existing) {
                const p = try alloc.create(Page);
                p.* = .{ .old_va = pv };
                gop.value_ptr.* = p;
            }
            const p = gop.value_ptr.*;
            p.in_seg = true;
            p.prot |= @intCast(sg.initprot & 7);
            p.group = pageGroupForSeg(sg.initprot);
        }
        // Copy segment file bytes into pages.
        var copied: u64 = 0;
        while (copied < sg.copy_size) : (copied += 1) {
            const old_a = sg.vmaddr + copied;
            const page_va = old_a & ~@as(u64, 0xfff);
            const p = pages.get(page_va).?;
            p.data[old_a & 0xfff] = raw[sg.fileoff + copied];
            p.has_data = true;
        }
        // Mark 4-byte words covered by instruction sections in insn_bits.
        var sj: u32 = 0;
        while (sj < sg.nsects and 72 + sj * 80 + 80 <= sg.orig_cmd.len) : (sj += 1) {
            const sflags_sec = readU32(sg.orig_cmd, 72 + sj * 80 + 64);
            if ((sflags_sec & 0x80000400) == 0) continue;
            const sa = readU64(sg.orig_cmd, 72 + sj * 80 + 32);
            const ssz = readU64(sg.orig_cmd, 72 + sj * 80 + 40);
            var wva = align_up(sa, 4);
            const send = sa + ssz;
            while (wva + 4 <= send) : (wva += 4) {
                const wp = pages.get(wva & ~@as(u64, 0xfff)) orelse continue;
                const wi: u32 = @intCast((wva & 0xfff) / 4);
                wp.insn_bits[wi / 8] |= @as(u8, 1) << @intCast(wi % 8);
            }
        }
    }
}

pub fn main(init: std.process.Init) !u8 {
    const alloc = init.arena.allocator();
    const io = init.io;
    const scratch = std.heap.page_allocator;
    const args = try std.process.Args.toSlice(init.minimal.args, alloc);

    var in_dir: []const u8 = "";
    var out_path: []const u8 = "";
    var slide0: u64 = 0x180000000;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--in") and i + 1 < args.len) {
            i += 1;
            in_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--slide") and i + 1 < args.len) {
            i += 1;
            slide0 = std.fmt.parseInt(u64, args[i], 0) catch slide0;
        }
    }
    if (in_dir.len == 0) {
        std.debug.print("usage: xnu-dsc --in <dir> [--out dyld_shared_cache_arm64e] [--slide 0x180000000]\n", .{});
        return 2;
    }
    if (out_path.len == 0) {
        out_path = try std.fs.path.join(alloc, &.{ in_dir, "dyld_shared_cache_arm64e" });
    }

    const SHARED_BASE: u64 = 0x180000000;
    const HEADER_SIZE: u64 = 0x10000; // 64 KiB reserved for header, mappings, image tables and paths

    var images: std.ArrayList(*Image) = .empty;
    var pages: std.AutoHashMap(u64, *Page) = .empty;

    var dir = try Dir.cwd().openDir(io, in_dir, .{ .iterate = true });
    defer dir.close(io);
    var dylib_names: std.ArrayList([]const u8) = .empty;
    {
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (!std.mem.endsWith(u8, e.name, ".dylib")) continue;
            try dylib_names.append(alloc, try alloc.dupe(u8, e.name));
        }
    }
    // Sorted order matters: overlapping segment pages are filled in this order.
    std.sort.heap([]const u8, dylib_names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (dylib_names.items) |dylib_name| {
        const path = try std.fs.path.join(alloc, &.{ in_dir, dylib_name });
        const raw = try Dir.cwd().readFileAlloc(io, path, scratch, .unlimited);
        defer scratch.free(raw);
        if (raw.len < 32 or readU32(raw, 0) != 0xfeedfacf) continue;
        // Keep only the Mach-O header and load commands in the long-lived
        // arena; segment bytes are copied into pages while `raw` is alive.
        const cmds_size: usize = readU32(raw, 20);
        const hdr_copy = try alloc.dupe(u8, raw[0..@min(raw.len, 32 + cmds_size)]);
        const img = try alloc.create(Image);
        img.* = .{
            .name = dylib_name,
            .cpu = readU32(raw, 4),
            .sub = readU32(raw, 8),
            .flags = readU32(raw, 24),
        };
        const ncmds = readU32(raw, 16);
        var off: usize = 32;
        var k: u32 = 0;
        while (k < ncmds and off + 8 <= hdr_copy.len) : (k += 1) {
            const cmd = readU32(hdr_copy, off);
            const csize = readU32(hdr_copy, off + 4);
            if (csize < 8 or off + csize > hdr_copy.len) break;
            const cb = hdr_copy[off .. off + csize];
            switch (cmd) {
                0x19 => { // LC_SEGMENT_64
                    const segname_full = hdr_copy[off + 8 .. off + 24];
                    const zpos = std.mem.indexOfScalar(u8, segname_full, 0) orelse 16;
                    const sname = segname_full[0..zpos];
                    const vmaddr = readU64(cb, 24);
                    const vmsize = readU64(cb, 32);
                    const fileoff = readU64(cb, 40);
                    const filesize = readU64(cb, 48);
                    const maxprot = readU32(cb, 56);
                    const initprot = readU32(cb, 60);
                    const nsects = readU32(cb, 64);
                    const sflags = readU32(cb, 68);
                    const is_text = std.mem.eql(u8, sname, "__TEXT");
                    var min_sec: u32 = 1 << 30;
                    var sj: u32 = 0;
                    while (sj < nsects and 72 + sj * 80 + 80 <= cb.len) : (sj += 1) {
                        const so = readU32(cb, 72 + sj * 80 + 48);
                        const s_addr = readU64(cb, 72 + sj * 80 + 32);
                        if (is_text and so > 0 and so < min_sec) min_sec = so;
                        if (is_text and (s_addr >= vmaddr + vmsize or s_addr < vmaddr)) {}
                    }
                    if (is_text) {
                        img.text_seg_idx = img.segs.items.len;
                        img.first_text_sec_off = if (min_sec == 1 << 30) 0x4000 else min_sec;
                    }
                    const kept = !std.mem.eql(u8, sname, "__PAGEZERO") and filesize > 0 and (@as(u64, fileoff) + filesize <= raw.len);
                    try img.segs.append(alloc, .{
                        .name = sname,
                        .vmaddr = vmaddr,
                        .vmsize = vmsize,
                        .fileoff = fileoff,
                        .filesize = filesize,
                        .maxprot = maxprot,
                        .initprot = initprot,
                        .flags = sflags,
                        .orig_cmd = cb,
                        .nsects = nsects,
                        .kept = kept,
                        .copy_size = @min(filesize, if (fileoff < raw.len) raw.len - fileoff else 0),
                    });
                },
                0xd => { // LC_ID_DYLIB
                    const no = readU32(cb, 8);
                    if (no < csize) {
                        const rem = cb[no..];
                        const z = std.mem.indexOfScalar(u8, rem, 0) orelse rem.len;
                        img.install_name = rem[0..z];
                    }
                    try img.other_cmds.append(alloc, cb);
                },
                0x1b => {
                    if (cb.len >= 24) img.uuid_bytes = cb[8..24];
                    try img.other_cmds.append(alloc, cb);
                },
                0x32, 0x2a, 0xc, 0x20, 0x80000018, 0x8000001f, 0x80000023 => {
                    // build/source version and dylib dependency commands
                    try img.other_cmds.append(alloc, cb);
                },
                0x80000033 => {
                    const do = readU32(cb, 8);
                    const ds = readU32(cb, 12);
                    img.trie_cmd = cb;
                    if (@as(u64, do) + ds <= raw.len) img.trie = try alloc.dupe(u8, raw[do .. do + ds]);
                },
                else => {},
            }
            off += csize;
        }
        try buildImagePages(alloc, &pages, img, raw);
        try images.append(alloc, img);
    }
    std.sort.heap(*Image, images.items, {}, struct {
        fn less(_: void, a: *Image, b: *Image) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    if (images.items.len == 0) {
        std.debug.print("no .dylib files found in {s}\n", .{in_dir});
        return 1;
    }

    const n_stubs = try loadPageBlob(io, alloc, try std.fs.path.join(alloc, &.{ in_dir, "stubs.bin" }), 0x42545358, &pages, .stubs);
    const n_got = try loadPageBlob(io, alloc, try std.fs.path.join(alloc, &.{ in_dir, "gotpages.bin" }), 0x50544758, &pages, .got);
    const n_data = try loadPageBlob(io, alloc, try std.fs.path.join(alloc, &.{ in_dir, "datapages.bin" }), 0x47504458, &pages, .data);
    std.debug.print("pages: stubs={d} got={d} data={d} total={d}\n", .{ n_stubs, n_got, n_data, pages.count() });

    // Assign each image a unique non-overlapping synthetic __LINKEDIT range
    // holding its export trie followed by reserved space for its rebase stream.
    var next_link_va: u64 = 0x300000000;
    for (images.items) |img| {
        const link_extra: u64 = if (std.mem.eql(u8, img.name, "libobjc.A.dylib")) 0x100000 else 0x40000;
        for (img.segs.items) |*sg| {
            if (std.mem.eql(u8, sg.name, "__LINKEDIT") and sg.kept) {
                const need = align_up(@max(sg.copy_size, img.trie.len) + link_extra, PAGE);
                sg.vmaddr = next_link_va;
                sg.vmsize = need;
                next_link_va += need;
                var pv = sg.vmaddr;
                while (pv < sg.vmaddr + need) : (pv += PAGE) {
                    const gop = try pages.getOrPut(alloc, pv);
                    if (!gop.found_existing) {
                        const p = try alloc.create(Page);
                        p.* = .{ .old_va = pv };
                        gop.value_ptr.* = p;
                    }
                    const p = gop.value_ptr.*;
                    p.in_seg = true;
                    p.prot |= 1;
                    p.group = 2;
                }
                // Copy this image's export trie into offset 0 of its __LINKEDIT.
                for (img.trie, 0..) |b, ti| {
                    const old_a = sg.vmaddr + ti;
                    const p = pages.get(old_a & ~@as(u64, 0xfff)).?;
                    p.data[old_a & 0xfff] = b;
                    p.has_data = true;
                }
            }
        }
    }

    // 2. Pack pages into groups 1 (shared GOT/data, group==3), 2 (RX, group==1),
    //    3 (dylib data, group==2) in sorted old_va order -> contiguous new VAs.
    var g_shared: std.ArrayList(*Page) = .empty;
    var g_rx: std.ArrayList(*Page) = .empty;
    var g_data: std.ArrayList(*Page) = .empty;
    {
        var itp = pages.valueIterator();
        while (itp.next()) |pp| {
            const p = pp.*;
            switch (p.group) {
                3 => try g_shared.append(alloc, p),
                1 => try g_rx.append(alloc, p),
                else => try g_data.append(alloc, p),
            }
        }
    }
    const byOldVa = struct {
        fn less(_: void, a: *Page, b: *Page) bool {
            return a.old_va < b.old_va;
        }
    }.less;
    std.sort.heap(*Page, g_shared.items, {}, byOldVa);
    std.sort.heap(*Page, g_rx.items, {}, byOldVa);
    std.sort.heap(*Page, g_data.items, {}, byOldVa);

    // dyld's mapSplitCachePrivate requires mapping[0] to have fileOffset=0 and
    // maxProt=r-x (5), and (when mappingCount >= 2) mappings[last].maxProt = r-- (1).
    // Mappings must also be contiguous in file offsets, ascending in VA.
    const MAP_ALIGN: u64 = 0x4000; // dyld validates/mmaps in 16 KiB pages
    var cursor = SHARED_BASE + HEADER_SIZE; // header block is at start of mapping 0
    for (g_rx.items) |p| {
        p.new_va = cursor;
        cursor += PAGE;
    }
    const map0_end = align_up(cursor, MAP_ALIGN);
    cursor = map0_end;
    const map0_sz = map0_end - SHARED_BASE;

    const shared_start = cursor;
    for (g_shared.items) |p| {
        p.new_va = cursor;
        cursor += PAGE;
    }
    const shared_map_end = align_up(cursor, MAP_ALIGN);
    cursor = shared_map_end;
    const shared_size = shared_map_end - shared_start;

    const data_start = cursor;
    for (g_data.items) |p| {
        p.new_va = cursor;
        cursor += PAGE;
    }
    const objc_hi_rw_va = align_up(cursor, MAP_ALIGN);
    const objc_hi_rw_size: u64 = 0x14000; // header(8) + 8192 * 8 bytes for objc_headeropt_rw_t
    cursor = objc_hi_rw_va + objc_hi_rw_size;
    const data_map_end = align_up(cursor, MAP_ALIGN);
    cursor = data_map_end;
    const data_size = data_map_end - data_start;

    const ro_tail_start = cursor;
    cursor += MAP_ALIGN;
    const ro_tail_size: u64 = MAP_ALIGN;

    const total_cache_size = cursor - SHARED_BASE;

    // Helper: map an old unslid address to its new unslid address inside cache.
    const mapVaFn = struct {
        fn map(pm: *std.AutoHashMap(u64, *Page), old_a: u64) ?u64 {
            const pv = old_a & ~@as(u64, 0xfff);
            if (pm.get(pv)) |p| return p.new_va + (old_a & 0xfff);
            return null;
        }
    }.map;

    // Compute new segment vmaddr/vmsize/fileoff. Because pages of a segment
    // all share a group and are packed in old VA order, each segment's pages
    // remain linear (new_byte_va - new_seg_vmaddr == old_byte_va - old_vmaddr).
    for (images.items) |img| {
        var kept_idx: u32 = 0;
        for (img.segs.items) |*sg| {
            if (!sg.kept) continue;
            sg.new_idx = kept_idx;
            kept_idx += 1;
            const first_old_page = sg.vmaddr & ~@as(u64, 0xfff);
            const pfirst = pages.get(first_old_page).?;
            sg.new_vmaddr = pfirst.new_va + (sg.vmaddr & 0xfff);
            // Last page covering copy_size (or vmsize for small bss):
            const last_old_va = sg.vmaddr + @max(sg.copy_size, @min(sg.vmsize, sg.copy_size));
            const last_page_va = (if (sg.copy_size > 0) last_old_va else sg.vmaddr) & ~@as(u64, 0xfff);
            const plast = pages.get(last_page_va) orelse pfirst;
            const end_after_pages = plast.new_va + PAGE;
            sg.new_vmsize = if (end_after_pages > sg.new_vmaddr) end_after_pages - sg.new_vmaddr else align_up(sg.vmsize, PAGE);
            sg.new_fileoff = sg.new_vmaddr - SHARED_BASE;
            if (std.mem.eql(u8, sg.name, "__LINKEDIT")) {
                img.link_trie_off_in_seg = 0;
                img.link_new_fileoff = sg.new_fileoff;
            }
        }
        img.new_text_vmaddr = img.segs.items[img.text_seg_idx].new_vmaddr;
    }

    // Relocate every image's LC_DYLD_EXPORTS_TRIE symbol offsets from
    // (old_sym_va - old_text_va) to (new_sym_va - new_text_vmaddr) so dyld
    // resolves data exports (e.g. _environ, ___progname) to their packed VAs.
    {
        var trie_reloc: usize = 0;
        var trie_miss: usize = 0;
        for (images.items) |img| {
            if (img.trie.len == 0) continue;
            const old_text_va = img.segs.items[img.text_seg_idx].vmaddr;
            const new_trie = try relocateExportTrie(alloc, img.trie, old_text_va, img.new_text_vmaddr, &pages, &trie_reloc, &trie_miss);
            img.trie = new_trie;
            // Rewrite the image's relocated trie into offset 0 of its __LINKEDIT.
            for (img.segs.items) |*sg| {
                if (std.mem.eql(u8, sg.name, "__LINKEDIT") and sg.kept) {
                    if (img.trie.len > sg.vmsize) {
                        std.debug.print("trie overflow for {s}: {d} > {d}\n", .{ img.name, img.trie.len, sg.vmsize });
                        return 1;
                    }
                    for (img.trie, 0..) |b, ti| {
                        const old_a = sg.vmaddr + ti;
                        const p = pages.get(old_a & ~@as(u64, 0xfff)).?;
                        p.data[old_a & 0xfff] = b;
                    }
                    break;
                }
            }
        }
        std.debug.print("trie: relocated={d} missing={d}\n", .{ trie_reloc, trie_miss });
    }

    // 3. Pre-bind data pointers (dylib data pages and shared GOT/data pages).
    //    Helper stored (target_old + slide0) for rebases and binds. We rewrite
    //    to new_target_unslid and emit rebase records so slide is added by dyld.
    const min_old_page: u64 = blk: {
        var m: u64 = ~@as(u64, 0);
        var itp = pages.keyIterator();
        while (itp.next()) |k| {
            if (k.* < m) m = k.*;
        }
        break :blk m;
    };
    const max_old_page: u64 = blk: {
        var m: u64 = 0;
        var itp = pages.keyIterator();
        while (itp.next()) |k| {
            if (k.* > m) m = k.*;
        }
        break :blk m + PAGE;
    };
    std.debug.print("old page VA span: {x}..{x}, shared GOT block size={x}, map0 size={x}, dylib data size={x}\n", .{ min_old_page, max_old_page, shared_size, map0_sz, data_size });

    var seen_slots: std.AutoHashMap(u64, void) = .empty; // new slot VA -> claimed
    var total_bound: usize = 0;
    var total_unresolved_ptr: usize = 0;

    // Helper closure-like function via a small struct:
    const Binder = struct {
        fn tryBind(a: Allocator, pm: *std.AutoHashMap(u64, *Page), seen: *std.AutoHashMap(u64, void), slot_old_va: u64, slot_new_va: u64, page_byte_off: usize, sl0: u64, min_old: u64, max_old: u64, unres: *usize) !bool {
            const p = pm.get(slot_old_va & ~@as(u64, 0xfff)).?;
            const v = readU64(&p.data, page_byte_off);
            var u_opt: ?u64 = null;
            if (v >= sl0 + min_old) {
                const u = v - sl0;
                if (u >= min_old and u < max_old) u_opt = u;
            } else if (v >= min_old and v < max_old) {
                u_opt = v;
            }
            if (u_opt) |u| {
                const tp = pm.get(u & ~@as(u64, 0xfff)) orelse {
                    unres.* += 1;
                    return false;
                };
                const new_target = tp.new_va + (u & 0xfff);
                writeU64(&p.data, page_byte_off, new_target);
                _ = try seen.getOrPut(a, slot_new_va);
                return true;
            }
            return false;
        }
    };

    // Build per-image per-segment rebase offset lists.
    const PageSeg = struct { ii: usize, seg_idx: u32, seg_new_vm: u64 };
    var page_owner: std.AutoHashMap(u64, PageSeg) = .empty;
    var all_rebases = try alloc.alloc(std.AutoHashMap(u32, std.ArrayList(u32)), images.items.len);
    for (all_rebases, 0..) |*m, ii| {
        m.* = .empty;
        const img = images.items[ii];
        for (img.segs.items) |*sg| {
            if (!sg.kept) continue;
            var off: u64 = 0;
            while (off + 8 <= sg.copy_size) : (off += 8) {
                const old_a = sg.vmaddr + off;
                const new_a = mapVaFn(&pages, old_a) orelse continue;
                const gop = try seen_slots.getOrPut(alloc, new_a);
                if (gop.found_existing) continue;
                const po = @as(usize, @intCast(old_a & 0xfff));
                try page_owner.put(alloc, new_a & ~@as(u64, 0xfff), .{ .ii = ii, .seg_idx = sg.new_idx, .seg_new_vm = sg.new_vmaddr });
                const ok = try Binder.tryBind(alloc, &pages, &seen_slots, old_a, new_a, po, slide0, min_old_page, max_old_page, &total_unresolved_ptr);
                if (ok) {
                    const rel_off = new_a - sg.new_vmaddr;
                    const g2 = try m.getOrPut(alloc, sg.new_idx);
                    if (!g2.found_existing) g2.value_ptr.* = .empty;
                    try g2.value_ptr.append(alloc, @intCast(rel_off));
                    total_bound += 1;
                }
            }
        }
    }

    // Shared GOT/data pages -> hosted by an extra LC_SEGMENT_64 on an image
    // with generous header slack (prefer libSystem.B.dylib).
    var host_idx: usize = 0;
    var best_slack: i64 = -1;
    for (images.items, 0..) |img, ii| {
        const slack: i64 = @as(i64, img.first_text_sec_off) - @as(i64, @intCast(32 + sumOtherCmdSizes(img))) - 140;
        const bonus: i64 = if (std.mem.eql(u8, img.name, "libSystem.B.dylib")) 10000 else 0;
        if (slack + bonus > best_slack) {
            best_slack = slack + bonus;
            host_idx = ii;
        }
    }
    {
        const host = images.items[host_idx];
        var seg_count: u32 = 0;
        for (host.segs.items) |sg| {
            if (sg.kept) seg_count += 1;
        }
        host.extra_got_seg = true;
        host.extra_got_seg_idx = seg_count;
        for (0..2) |pass| {
            const plist = if (pass == 0) g_shared.items else g_data.items;
            for (plist) |p| {
                var po: usize = 0;
                while (po < 4096) : (po += 8) {
                    const old_a = p.old_va + po;
                    const new_a = p.new_va + po;
                    if (seen_slots.get(new_a) != null) continue;
                    const ok = try Binder.tryBind(alloc, &pages, &seen_slots, old_a, new_a, po, slide0, min_old_page, max_old_page, &total_unresolved_ptr);
                    if (ok) {
                        if (page_owner.get(new_a & ~@as(u64, 0xfff))) |own| {
                            if (new_a >= own.seg_new_vm) {
                                const rel = new_a - own.seg_new_vm;
                                const g2 = try all_rebases[own.ii].getOrPut(alloc, own.seg_idx);
                                if (!g2.found_existing) g2.value_ptr.* = .empty;
                                try g2.value_ptr.append(alloc, @intCast(rel));
                            } else if (new_a >= shared_start) {
                                const rel = new_a - shared_start;
                                const g2 = try all_rebases[host_idx].getOrPut(alloc, host.extra_got_seg_idx);
                                if (!g2.found_existing) g2.value_ptr.* = .empty;
                                try g2.value_ptr.append(alloc, @intCast(rel));
                            }
                        } else if (new_a >= shared_start) {
                            const rel = new_a - shared_start;
                            const g2 = try all_rebases[host_idx].getOrPut(alloc, host.extra_got_seg_idx);
                            if (!g2.found_existing) g2.value_ptr.* = .empty;
                            try g2.value_ptr.append(alloc, @intCast(rel));
                        }
                        total_bound += 1;
                    }
                }
            }
        }
    }

    // Encode classic REBASE streams for each image.
    for (images.items, 0..) |img, ii| {
        const m = &all_rebases[ii];
        // Collect segment indices and sort them.
        var seg_idxs: std.ArrayList(u32) = .empty;
        var itm = m.keyIterator();
        while (itm.next()) |k| try seg_idxs.append(alloc, k.*);
        std.sort.heap(u32, seg_idxs.items, {}, struct {
            fn less(_: void, a: u32, b: u32) bool {
                return a < b;
            }
        }.less);
        const rb = &img.rebase_blob;
        try rb.append(alloc, 0x11); // REBASE_OPCODE_SET_TYPE_IMM (REBASE_TYPE_POINTER = 1)
        for (seg_idxs.items) |si| {
            if (si >= 16) return error.SegmentIndexTooLarge;
            const list = m.getPtr(si).?;
            std.sort.heap(u32, list.items, {}, struct {
                fn less(_: void, a: u32, b: u32) bool {
                    return a < b;
                }
            }.less);
            if (list.items.len == 0) continue;
            try rb.append(alloc, 0x20 | @as(u8, @intCast(si))); // SET_SEGMENT_AND_OFFSET_ULEB
            try putUleb(rb, alloc, list.items[0]);
            var last_in_run = list.items[0];
            var run: u32 = 1;
            var cur_cursor = list.items[0];
            var idx: usize = 1;
            while (idx < list.items.len) : (idx += 1) {
                const nxt = list.items[idx];
                if (nxt == last_in_run + 8 and run < 15) {
                    run += 1;
                    last_in_run = nxt;
                } else {
                    try rb.append(alloc, 0x50 | @as(u8, @intCast(run))); // DO_REBASE_IMM_TIMES
                    cur_cursor = last_in_run + 8;
                    const gap = nxt - cur_cursor;
                    if (gap != 0) {
                        try rb.append(alloc, 0x30); // ADD_ADDR_ULEB
                        try putUleb(rb, alloc, gap);
                    }
                    last_in_run = nxt;
                    run = 1;
                }
            }
            try rb.append(alloc, 0x50 | @as(u8, @intCast(run)));
        }
        try rb.append(alloc, 0x00); // REBASE_OPCODE_DONE
    }

    // Write rebase streams into __LINKEDIT pages after the export trie.
    for (images.items) |img| {
        var link_sg: ?*Seg = null;
        for (img.segs.items) |*sg| {
            if (std.mem.eql(u8, sg.name, "__LINKEDIT") and sg.kept) link_sg = sg;
        }
        if (link_sg) |sg| {
            const aligned_trie_len = align_up(img.trie.len, 8);
            const total_need = aligned_trie_len + img.rebase_blob.items.len;
            const reserve: u64 = if (std.mem.eql(u8, img.name, "libobjc.A.dylib")) 0x100000 else 0x40000;
            if (total_need > reserve + align_up(sg.copy_size, PAGE)) {
                std.debug.print("{s}: rebase stream {d} exceeds __LINKEDIT reserve\n", .{ img.name, img.rebase_blob.items.len });
                return 1;
            }
            // Write into __LINKEDIT pages via old VA mapping (linear inside seg).
            const start_old_va = sg.vmaddr + aligned_trie_len;
            var w: usize = 0;
            while (w < img.rebase_blob.items.len) : (w += 1) {
                const old_a = start_old_va + w;
                const p = pages.get(old_a & ~@as(u64, 0xfff)).?;
                p.data[old_a & 0xfff] = img.rebase_blob.items[w];
            }
            img.rebase_new_fileoff = (sg.new_vmaddr + aligned_trie_len) - SHARED_BASE;
            img.rebase_new_size = @intCast(img.rebase_blob.items.len);
            const end_needed = aligned_trie_len + img.rebase_blob.items.len;
            sg.new_vmsize = @max(sg.new_vmsize, align_up((sg.new_vmaddr - sg.vmaddr) + sg.vmaddr + end_needed - sg.new_vmaddr, PAGE));
            // Ensure vmsize covers the whole rebase stream from new_vmaddr:
            const stream_end_va = sg.new_vmaddr + end_needed;
            sg.new_vmsize = @max(sg.new_vmsize, stream_end_va - sg.new_vmaddr);
        }
    }

    // 4. Relocate ADRP and B/BL/cond-branch immediates in RX pages.
    var adrp_patched: usize = 0;
    var adrp_missing: usize = 0;
    var br_patched: usize = 0;
    var b_bl_missing: usize = 0;
    var stub_patched: usize = 0;
    var stub_missing: usize = 0;
    var cond_overflow: usize = 0;
    for (g_rx.items) |p| {
        var o: usize = 0;
        while (o + 4 <= 4096) : (o += 4) {
            if ((p.insn_bits[o / 32] & (@as(u8, 1) << @intCast((o / 4) & 7))) == 0) continue;
            var w = readU32(&p.data, o);
            const pc_old = p.old_va + o;
            const pc_new = p.new_va + o;
            if ((w & 0x9f00_0000) == 0x9000_0000) { // ADRP
                const immlo = (w >> 29) & 3;
                const immhi = (w >> 5) & 0x7ffff;
                const imm21: u32 = (immhi << 2) | immlo;
                const simm: i64 = sext(imm21, 21);
                const old_page_i = @as(i64, @intCast(pc_old & ~@as(u64, 0xfff))) + (simm << 12);
                if (old_page_i >= 0) {
                    const old_target_page: u64 = @intCast(old_page_i);
                    if (pages.get(old_target_page)) |tp| {
                        const new_target_page: u64 = tp.new_va;
                        const new_pc_page: i64 = @intCast(pc_new & ~@as(u64, 0xfff));
                        const disp_pages: i64 = (@as(i64, @intCast(new_target_page)) - new_pc_page) >> 12;
                        if (disp_pages >= -(1 << 20) and disp_pages < (1 << 20)) {
                            const u21v: u32 = @bitCast(@as(i32, @intCast(disp_pages)));
                            const u21m = u21v & 0x1fffff;
                            w = 0x9000_0000 | (w & 0x1f) |
                                ((u21m & 3) << 29) |
                                (((u21m >> 2) & 0x7ffff) << 5);
                            writeU32(&p.data, o, w);
                            adrp_patched += 1;
                        }
                    } else {
                        adrp_missing += 1;
                    }
                }
            } else if (o + 16 <= 4096 and (w & 0x9f00_001f) == 0x1000_0010 and
                (readU32(&p.data, o + 4) & 0xffe0_001f) == 0xd280_0011 and
                (readU32(&p.data, o + 8) == 0xcb11_5610 or readU32(&p.data, o + 8) == 0x8b11_5610) and
                readU32(&p.data, o + 12) == 0xd61f_0200)
            {
                // Compressed iOS 27 shared-cache stub:
                //   adr  x16, #imm21
                //   movz x17, #imm16
                //   sub/add x16, x16, x17, lsl #21
                //   br   x16
                const w1 = readU32(&p.data, o + 4);
                const w2 = readU32(&p.data, o + 8);
                const immlo = (w >> 29) & 3;
                const immhi = (w >> 5) & 0x7ffff;
                const simm: i64 = sext((immhi << 2) | immlo, 21);
                const hi21: i64 = @as(i64, (w1 >> 5) & 0xffff) << 21;
                const tgt_i = @as(i64, @intCast(pc_old)) + simm + (if (w2 == 0xcb11_5610) -hi21 else hi21);
                if (tgt_i > 0) {
                    const tgt_old: u64 = @intCast(tgt_i);
                    if (pages.get(tgt_old & ~@as(u64, 0xfff))) |tp| {
                        const tgt_new: u64 = tp.new_va + (tgt_old & 0xfff);
                        const disp: i64 = @as(i64, @intCast(tgt_new)) - @as(i64, @intCast(pc_new));
                        if ((disp & 3) == 0 and (disp >> 2) >= -(1 << 25) and (disp >> 2) < (1 << 25)) {
                            const i26v: u32 = @bitCast(@as(i32, @intCast(disp >> 2)));
                            writeU32(&p.data, o, 0x1400_0000 | (i26v & 0x03ff_ffff));
                            stub_patched += 1;
                            o += 12; // skip remaining 3 words of stub
                        }
                    } else {
                        stub_missing += 1;
                    }
                }
            } else if ((w & 0xfc00_0000) == 0x1400_0000 or (w & 0xfc00_0000) == 0x9400_0000) { // B / BL
                const imm26 = w & 0x03ff_ffff;
                const simm: i64 = sext(imm26, 26);
                const tgt_i = @as(i64, @intCast(pc_old)) + (simm << 2);
                if (tgt_i > 0) {
                    const tgt_old: u64 = @intCast(tgt_i);
                    const tpage = tgt_old & ~@as(u64, 0xfff);
                    if (pages.get(tpage)) |tp| {
                        const tgt_new: u64 = tp.new_va + (tgt_old & 0xfff);
                        const disp: i64 = @as(i64, @intCast(tgt_new)) - @as(i64, @intCast(pc_new));
                        if ((disp & 3) == 0 and (disp >> 2) >= -(1 << 25) and (disp >> 2) < (1 << 25)) {
                            const i26v: u32 = @bitCast(@as(i32, @intCast(disp >> 2)));
                            w = (w & 0xfc00_0000) | (i26v & 0x03ff_ffff);
                            writeU32(&p.data, o, w);
                            br_patched += 1;
                        }
                    } else {
                        b_bl_missing += 1;
                    }
                }
            } else if ((w & 0xff00_0010) == 0x5400_0000 or (w & 0x7e00_0000) == 0x3400_0000) { // B.cond / CBZ / CBNZ
                const imm19 = (w >> 5) & 0x7ffff;
                const simm: i64 = sext(imm19, 19);
                const tgt_i = @as(i64, @intCast(pc_old)) + (simm << 2);
                if (tgt_i > 0) {
                    const tgt_old: u64 = @intCast(tgt_i);
                    if (pages.get(tgt_old & ~@as(u64, 0xfff))) |tp| {
                        const tgt_new: u64 = tp.new_va + (tgt_old & 0xfff);
                        const disp: i64 = @as(i64, @intCast(tgt_new)) - @as(i64, @intCast(pc_new));
                        if ((disp & 3) == 0 and (disp >> 2) >= -(1 << 18) and (disp >> 2) < (1 << 18)) {
                            const i19v: u32 = @bitCast(@as(i32, @intCast(disp >> 2)));
                            w = (w & ~@as(u32, 0x00ff_ffe0)) | ((i19v & 0x7ffff) << 5);
                            writeU32(&p.data, o, w);
                        } else {
                            cond_overflow += 1;
                        }
                    }
                }
            } else if ((w & 0x7e00_0000) == 0x3600_0000) { // TBZ / TBNZ
                const imm14 = (w >> 5) & 0x3fff;
                const simm: i64 = sext(imm14, 14);
                const tgt_i = @as(i64, @intCast(pc_old)) + (simm << 2);
                if (tgt_i > 0) {
                    const tgt_old: u64 = @intCast(tgt_i);
                    if (pages.get(tgt_old & ~@as(u64, 0xfff))) |tp| {
                        const tgt_new: u64 = tp.new_va + (tgt_old & 0xfff);
                        const disp: i64 = @as(i64, @intCast(tgt_new)) - @as(i64, @intCast(pc_new));
                        if ((disp & 3) == 0 and (disp >> 2) >= -(1 << 13) and (disp >> 2) < (1 << 13)) {
                            const i14v: u32 = @bitCast(@as(i32, @intCast(disp >> 2)));
                            w = (w & ~@as(u32, 0x0007_ffe0)) | ((i14v & 0x3fff) << 5);
                            writeU32(&p.data, o, w);
                        } else {
                            cond_overflow += 1;
                        }
                    }
                }
            }
        }
    }
    std.debug.print("code: adrp_patched={d} adrp_missing={d} b_bl_patched={d} b_bl_missing={d} stub_patched={d} stub_missing={d} cond_overflow={d}; rebase ptrs={d} unresolved_ptr={d}\n", .{ adrp_patched, adrp_missing, br_patched, b_bl_missing, stub_patched, stub_missing, cond_overflow, total_bound, total_unresolved_ptr });

    // 4b. Rewrite small-direct ObjC method list selector offsets (entsize & 0xe0000000)
    //     from (old_sel_va - 0x1f62a1ee0) to (new_sel_va - new_sel_base) so they match
    //     the repacked __OBJC_RO selector pool pages and libobjc/objc_msgSend's base.
    {
        const OLD_SEL_BASE: u64 = 0x1f62a1ee0;
        if (mapVaFn(&pages, OLD_SEL_BASE)) |new_sel_base| {
            var by_new: std.AutoHashMap(u64, *Page) = .empty;
            var itn = pages.valueIterator();
            while (itn.next()) |pp| {
                if (pp.*.new_va >= SHARED_BASE) try by_new.put(alloc, pp.*.new_va, pp.*);
            }
            const readNewU32 = struct {
                fn r(bm: *std.AutoHashMap(u64, *Page), va: u64) ?u32 {
                    const p = bm.get(va & ~@as(u64, 0xfff)) orelse return null;
                    const o: usize = @intCast(va & 0xfff);
                    if (o + 4 > 4096) return null;
                    return readU32(&p.data, o);
                }
            }.r;
            const readNewU64 = struct {
                fn r(bm: *std.AutoHashMap(u64, *Page), va: u64) ?u64 {
                    const p = bm.get(va & ~@as(u64, 0xfff)) orelse return null;
                    const o: usize = @intCast(va & 0xfff);
                    if (o + 8 > 4096) return null;
                    return readU64(&p.data, o);
                }
            }.r;
            const writeNewU32 = struct {
                fn w(bm: *std.AutoHashMap(u64, *Page), va: u64, v: u32) void {
                    const p = bm.get(va & ~@as(u64, 0xfff)) orelse return;
                    const o: usize = @intCast(va & 0xfff);
                    if (o + 4 <= 4096) writeU32(&p.data, o, v);
                }
            }.w;
            const writeNewU64 = struct {
                fn w(bm: *std.AutoHashMap(u64, *Page), va: u64, v: u64) void {
                    const p = bm.get(va & ~@as(u64, 0xfff)) orelse return;
                    const o: usize = @intCast(va & 0xfff);
                    if (o + 8 <= 4096) writeU64(&p.data, o, v);
                }
            }.w;
            var sel_patched: usize = 0;
            var sel_missing: usize = 0;
            var preopt_cleared: usize = 0;
            var rll_fixed: usize = 0;
            var nsobject_cls_ml: u64 = 0;
            var nsobject_meta_ml: u64 = 0;
            // Rewrite every small-direct method list (entsize & 0xe0000000) in
            // all __objc_methlist sections (including NSObject's lists which are
            // referenced through a relative_list_list_t rather than directly).
            for (images.items) |img| {
                const is_libobjc = std.mem.eql(u8, img.name, "libobjc.A.dylib");
                for (img.segs.items) |*sg| {
                    if (!sg.kept) continue;
                    var sj: u32 = 0;
                    while (sj < sg.nsects and 72 + sj * 80 + 80 <= sg.orig_cmd.len) : (sj += 1) {
                        const sn_raw = sg.orig_cmd[72 + sj * 80 ..][0..16];
                        const sn_z = std.mem.indexOfScalar(u8, sn_raw, 0) orelse 16;
                        if (!std.mem.eql(u8, sn_raw[0..sn_z], "__objc_methlist")) continue;
                        const old_sec = readU64(sg.orig_cmd, 72 + sj * 80 + 32);
                        const sec_sz = readU64(sg.orig_cmd, 72 + sj * 80 + 40);
                        const ml_start = mapVaFn(&pages, old_sec) orelse continue;
                        if (is_libobjc) {
                            nsobject_meta_ml = ml_start;
                            nsobject_cls_ml = ml_start + 0x288;
                        }
                        var pos: u64 = ml_start;
                        const end: u64 = ml_start + sec_sz;
                        while (pos + 8 <= end) {
                            const entsz = readNewU32(&by_new, pos) orelse break;
                            const cnt = readNewU32(&by_new, pos + 4) orelse break;
                            if ((entsz & 0xe0000000) != 0xe0000000 or cnt == 0 or cnt > 4096) {
                                pos += 4;
                                continue;
                            }
                            var j: u32 = 0;
                            while (j < cnt) : (j += 1) {
                                const entry_va = pos + 8 + @as(u64, j) * 12;
                                const old_off = readNewU32(&by_new, entry_va) orelse continue;
                                if (mapVaFn(&pages, OLD_SEL_BASE + old_off)) |new_sel| {
                                    if (new_sel >= new_sel_base and new_sel - new_sel_base <= 0xffffffff) {
                                        writeNewU32(&by_new, entry_va, @intCast(new_sel - new_sel_base));
                                        sel_patched += 1;
                                    } else {
                                        sel_missing += 1;
                                    }
                                } else {
                                    sel_missing += 1;
                                }
                            }
                            pos += 8 + @as(u64, cnt) * 12;
                        }
                    }
                }
            }
            for (images.items) |img| {
                for (img.segs.items) |*sg| {
                    if (!sg.kept) continue;
                    var sj: u32 = 0;
                    while (sj < sg.nsects and 72 + sj * 80 + 80 <= sg.orig_cmd.len) : (sj += 1) {
                        const sn_raw = sg.orig_cmd[72 + sj * 80 ..][0..16];
                        const sn_z = std.mem.indexOfScalar(u8, sn_raw, 0) orelse 16;
                        if (!std.mem.eql(u8, sn_raw[0..sn_z], "__objc_classlist")) continue;
                        const old_sec = readU64(sg.orig_cmd, 72 + sj * 80 + 32);
                        const sec_sz = readU64(sg.orig_cmd, 72 + sj * 80 + 40);
                        const list_new = mapVaFn(&pages, old_sec) orelse continue;
                        var ci: u64 = 0;
                        while (ci + 8 <= sec_sz) : (ci += 8) {
                            const cls_va = readNewU64(&by_new, list_new + ci) orelse continue;
                            const meta_va = readNewU64(&by_new, cls_va) orelse 0;
                            const pair = [2]u64{ cls_va, meta_va };
                            for (pair, 0..) |cur, pi| {
                                if (cur < SHARED_BASE) continue;
                                // Clear _originalPreoptCache (cls[24]): preopt buckets carry
                                // old-cache selector offsets & relative IMP deltas, and on miss
                                // objc_msgSend jumps via fallback_class_offset straight to
                                // NSObject, skipping OS_xpc_object/OS_object method lists.
                                // Since maxSlide == 0, clearing cls[24] keeps cache_t empty
                                // so libobjc populates dynamic caches from our relocated lists.
                                if ((readNewU64(&by_new, cur + 24) orelse 0) != 0) {
                                    writeNewU64(&by_new, cur + 24, 0);
                                    preopt_cleared += 1;
                                }
                                const bits = readNewU64(&by_new, cur + 32) orelse continue;
                                const ro_va = bits & 0x00007ffffffffff8;
                                if (ro_va < SHARED_BASE) continue;
                                const bm_va = readNewU64(&by_new, ro_va + 32) orelse continue;
                                // Replace relative_list_list_t (bit 0 == 1) which references
                                // categories across the full cache with direct base method lists.
                                if ((bm_va & 1) != 0) {
                                    const replacement: u64 = if (std.mem.eql(u8, img.name, "libobjc.A.dylib"))
                                        (if (pi == 0) nsobject_cls_ml else nsobject_meta_ml)
                                    else
                                        0;
                                    writeNewU64(&by_new, ro_va + 32, replacement);
                                    rll_fixed += 1;
                                }
                            }
                        }
                    }
                }
            }
            std.debug.print("objc: rel_sel_base={x} rel_sel_patched={d} rel_sel_missing={d} preopt_cleared={d} rll_fixed={d}\n", .{ new_sel_base, sel_patched, sel_missing, preopt_cleared, rll_fixed });
        }
    }

    // 5. Build the file image: 4 mappings (header + shared data + RX + dylib data).
    const sig_off = align_up(total_cache_size, PAGE);
    const sign = adhocSignLayout(@intCast(sig_off / PAGE));

    if (std.fs.path.dirname(out_path)) |d| {
        if (d.len > 0) try Dir.cwd().createDirPath(io, d);
    }
    const out_file = try Dir.cwd().createFile(io, out_path, .{ .truncate = true, .read = true });
    defer out_file.close(io);

    // Stream all page contents to the file at (new_va - SHARED_BASE).
    var itp2 = pages.valueIterator();
    while (itp2.next()) |pp| {
        const p = pp.*;
        if (p.new_va < SHARED_BASE) continue;
        try out_file.writePositionalAll(io, &p.data, p.new_va - SHARED_BASE);
    }

    // Build and write per-image Mach-O headers into __TEXT start.
    // Also record image table info (unslid __TEXT vmaddr, text size, install path).
    var infos = try alloc.alloc(ImgInfo, images.items.len);

    for (images.items, 0..) |img, ii| {
        var cmds: std.ArrayList(u8) = .empty;
        defer cmds.deinit(scratch);
        // Segments (kept, in original order with new addresses).
        for (img.segs.items) |*sg| {
            if (!sg.kept) continue;
            const base = cmds.items.len;
            try cmds.appendSlice(scratch, sg.orig_cmd);
            const cb = cmds.items[base .. base + sg.orig_cmd.len];
            // Trim if segment command was extended? Keep original cmdsize (section table included).
            writeU64(cb, 24, sg.new_vmaddr);
            writeU64(cb, 32, sg.new_vmsize);
            writeU64(cb, 40, sg.new_fileoff);
            writeU64(cb, 48, align_up(sg.new_vmsize, PAGE));
            writeU32(cb, 56, sg.maxprot);
            writeU32(cb, 60, sg.initprot);
            writeU32(cb, 68, sg.flags);
            var sj: u32 = 0;
            while (sj < sg.nsects and 72 + sj * 80 + 80 <= cb.len) : (sj += 1) {
                const sec_off = 72 + sj * 80;
                const so_pos = sec_off + 32;
                const old_sec_addr = readU64(cb, so_pos);
                const sec_old_off = readU32(cb, sec_off + 48);
                const sec_flags = readU32(cb, sec_off + 64);
                const new_sec_addr = (mapVaFn(&pages, old_sec_addr) orelse (old_sec_addr + (sg.new_vmaddr -% sg.vmaddr)));
                writeU64(cb, so_pos, new_sec_addr);
                if (isZerofillFlags(sec_flags) or sec_old_off == 0) {
                    writeU32(cb, sec_off + 48, 0);
                } else {
                    writeU32(cb, sec_off + 48, @truncate(new_sec_addr -% SHARED_BASE));
                }
                // Without datapages.bin, shared-cache ObjC string pool pages
                // (__objc_methname/__objc_classname) are absent, so clear ObjC
                // registration section sizes to avoid faulting in _read_images.
                if (n_data == 0) {
                    const sn_raw = cb[sec_off .. sec_off + 16];
                    const sn_z = std.mem.indexOfScalar(u8, sn_raw, 0) orelse 16;
                    const sn = sn_raw[0..sn_z];
                    if (std.mem.eql(u8, sn, "__objc_selrefs") or
                        std.mem.eql(u8, sn, "__objc_classlist") or
                        std.mem.eql(u8, sn, "__objc_nlclslist") or
                        std.mem.eql(u8, sn, "__objc_protolist") or
                        std.mem.eql(u8, sn, "__objc_catlist") or
                        std.mem.eql(u8, sn, "__objc_nlcatlist") or
                        std.mem.eql(u8, sn, "__objc_superrefs") or
                        std.mem.eql(u8, sn, "__objc_classrefs") or
                        std.mem.eql(u8, sn, "__objc_protorefs"))
                    {
                        writeU64(cb, sec_off + 40, 0);
                    }
                }
            }
        }
        if (img.extra_got_seg) {
            var lc: [72]u8 = @splat(0);
            writeU32(&lc, 0, 0x19);
            writeU32(&lc, 4, 72);
            @memcpy(lc[8..16], "__DSCGOT");
            writeU64(&lc, 24, shared_start);
            writeU64(&lc, 32, shared_size);
            writeU64(&lc, 40, shared_start - SHARED_BASE);
            writeU64(&lc, 48, shared_size);
            writeU32(&lc, 56, 3);
            writeU32(&lc, 60, 3);
            try cmds.appendSlice(scratch, &lc);
        }
        for (img.other_cmds.items) |cb| try cmds.appendSlice(scratch, cb);
        if (img.trie_cmd.len >= 16 or img.trie.len > 0) {
            var tc: [16]u8 = @splat(0);
            writeU32(&tc, 0, 0x80000033);
            writeU32(&tc, 4, 16);
            writeU32(&tc, 8, @intCast(img.link_new_fileoff + img.link_trie_off_in_seg));
            writeU32(&tc, 12, @intCast(img.trie.len));
            try cmds.appendSlice(scratch, &tc);
        }
        {
            var di: [48]u8 = @splat(0);
            writeU32(&di, 0, 0x80000022);
            writeU32(&di, 4, 48);
            writeU32(&di, 8, @intCast(img.rebase_new_fileoff));
            writeU32(&di, 12, img.rebase_new_size);
            if (img.trie.len > 0) {
                writeU32(&di, 40, @intCast(img.link_new_fileoff + img.link_trie_off_in_seg));
                writeU32(&di, 44, @intCast(img.trie.len));
            }
            try cmds.appendSlice(scratch, &di);
        }
        const hdr_size = 32 + cmds.items.len;
        if (hdr_size > img.first_text_sec_off) {
            std.debug.print("{s}: header size {d} exceeds first __TEXT section offset {d}\n", .{ img.name, hdr_size, img.first_text_sec_off });
            return 1;
        }
        const hdr = try scratch.alloc(u8, hdr_size);
        defer scratch.free(hdr);
        @memset(hdr, 0);
        writeU32(hdr, 0, 0xfeedfacf);
        writeU32(hdr, 4, img.cpu);
        writeU32(hdr, 8, img.sub);
        writeU32(hdr, 12, 6); // MH_DYLIB
        const seg_other_counts = @as(u32, @intCast(try countNcmds(img)));
        writeU32(hdr, 16, seg_other_counts);
        writeU32(hdr, 20, @intCast(cmds.items.len));
        writeU32(hdr, 24, img.flags);
        @memcpy(hdr[32..], cmds.items);

        try out_file.writePositionalAll(io, hdr, img.new_text_vmaddr - SHARED_BASE);

        const text_size: u32 = @intCast(img.segs.items[img.text_seg_idx].new_vmsize);
        infos[ii] = .{ .text_va = img.new_text_vmaddr, .text_size = text_size, .path = if (img.install_name.len > 0) img.install_name else img.name };
    }

    // Write header block (header + mapping info + images info + strings).
    const ms = [4]MapDesc{
        .{ .va = SHARED_BASE, .sz = map0_sz, .maxp = 5, .initp = 5 },
        .{ .va = shared_start, .sz = shared_size, .maxp = 3, .initp = 3 },
        .{ .va = data_start, .sz = data_size, .maxp = 3, .initp = 3 },
        .{ .va = ro_tail_start, .sz = ro_tail_size, .maxp = 1, .initp = 1 },
    };
    var header_buf: [0x10000]u8 = @splat(0);
    try writeCacheHeader(alloc, &header_buf, SHARED_BASE, total_cache_size, infos, ms, objc_hi_rw_va - SHARED_BASE);
    writeU64(&header_buf, 40, sig_off); // codeSignatureOffset
    writeU64(&header_buf, 48, @intCast(sign.super_len)); // codeSignatureSize
    try out_file.writePositionalAll(io, &header_buf, 0);

    // Initialize objc_headeropt_rw_t header (count=8192, entsize=8) in RW mapping.
    var hi_rw_hdr: [8]u8 = @splat(0);
    writeU32(&hi_rw_hdr, 0, 8192);
    writeU32(&hi_rw_hdr, 4, 8);
    try out_file.writePositionalAll(io, &hi_rw_hdr, objc_hi_rw_va - SHARED_BASE);

    // Reserve the signature region (including zero padding after the cache).
    const final_len = sig_off + sign.super_len;
    try out_file.setLength(io, final_len);

    // Append an ad-hoc SHA-256 CodeDirectory SuperBlob covering every page up
    // to codeSignatureOffset. XNU's F_ADDFILESIGS_RETURN (used by dyld to load
    // the cache) parses this blob at fs_blob_start = codeSignatureOffset, and
    // dyld checks codeSignatureOffset + codeSignatureSize == st_size.
    try writeAdhocSignature(io, out_file, sig_off, sign);

    std.debug.print("wrote {s}: {d} bytes ({d:.1} MiB), {d} images\n", .{ out_path, final_len, @as(f64, @floatFromInt(final_len)) / (1024.0 * 1024.0), images.items.len });
    return 0;
}

const MapDesc = struct { va: u64, sz: u64, maxp: u32, initp: u32 };

fn be32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .big);
}

const AdhocSignLayout = struct { cd_len: usize, super_len: usize };

fn adhocSignLayout(nslots: usize) AdhocSignLayout {
    const ident_len: usize = "xnu-dsc\x00".len;
    const hdr_size: usize = 44;
    const pad = (4 - ((hdr_size + ident_len) % 4)) % 4;
    const hash_off = hdr_size + ident_len + pad;
    const cd_len = hash_off + nslots * 32;
    return .{ .cd_len = cd_len, .super_len = 20 + cd_len };
}

fn writeAdhocSignature(io: Io, file: Io.File, sig_off_u64: u64, layout: AdhocSignLayout) !void {
    const scratch = std.heap.page_allocator;
    const page: usize = 0x1000;
    const sig_off: usize = @intCast(sig_off_u64);
    const nslots = sig_off / page;
    const ident = "xnu-dsc\x00";
    const hdr_size: usize = 44;
    const ident_off: usize = hdr_size;
    const pad = (4 - ((hdr_size + ident.len) % 4)) % 4;
    const hash_off = hdr_size + ident.len + pad;

    const final = try scratch.alloc(u8, layout.super_len);
    defer scratch.free(final);
    @memset(final, 0);

    const cd = final[20 .. 20 + layout.cd_len];
    be32(cd, 0, 0xfade0c02); // CSMAGIC_CODEDIRECTORY
    be32(cd, 4, @intCast(layout.cd_len));
    be32(cd, 8, 0x20000); // version
    be32(cd, 12, 0x2); // CS_ADHOC
    be32(cd, 16, @intCast(hash_off));
    be32(cd, 20, @intCast(ident_off));
    be32(cd, 24, 0); // nSpecialSlots
    be32(cd, 28, @intCast(nslots));
    be32(cd, 32, @intCast(sig_off)); // codeLimit
    cd[36] = 32; // hashSize
    cd[37] = 2; // hashType = SHA256
    cd[38] = 0; // platform
    cd[39] = 12; // pageSize log2
    be32(cd, 40, 0); // spare2
    @memcpy(cd[ident_off .. ident_off + ident.len], ident);

    var page_buf: [4096]u8 = undefined;
    for (0..nslots) |i| {
        const off: u64 = @intCast(i * page);
        const got = try file.readPositionalAll(io, &page_buf, off);
        if (got != page_buf.len) return error.UnexpectedEndOfFile;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&page_buf, &digest, .{});
        @memcpy(cd[hash_off + i * 32 .. hash_off + (i + 1) * 32], &digest);
    }

    const sb = final;
    be32(sb, 0, 0xfade0cc0); // CSMAGIC_EMBEDDED_SIGNATURE
    be32(sb, 4, @intCast(layout.super_len));
    be32(sb, 8, 1); // count
    be32(sb, 12, 0); // type CSSLOT_CODEDIRECTORY
    be32(sb, 16, 20); // offset to CD from start of SuperBlob

    try file.writePositionalAll(io, final, sig_off_u64);
}

fn sumOtherCmdSizes(img: *const Image) usize {
    var s: usize = 0;
    for (img.other_cmds.items) |cb| s += cb.len;
    return s;
}

fn countNcmds(img: *const Image) !usize {
    var n: usize = 0;
    for (img.segs.items) |sg| {
        if (sg.kept) n += 1;
    }
    if (img.extra_got_seg) n += 1;
    n += img.other_cmds.items.len;
    if (img.trie_cmd.len >= 16 or img.trie.len > 0) n += 1;
    n += 1; // LC_DYLD_INFO_ONLY
    return n;
}

fn writeCacheHeader(
    alloc: Allocator,
    out: []u8,
    shared_base: u64,
    total_size: u64,
    infos: []const ImgInfo,
    ms: [4]MapDesc,
    objc_hi_rw_off: u64,
) !void {
    const MAPS: usize = 4;
    // Layout inside first 0x10000 bytes:
    //   [0, 568) header
    //   [568, 568+128) dyld_cache_mapping_info[4]
    //   [568+128, ...+224) dyld_cache_mapping_and_slide_info[4]
    //   [.., ..+N*32) dyld_cache_image_text_info[N]
    //   [.., ..+N*32) dyld_cache_image_info[N] (classic)
    //   [.., ..) NUL-terminated path strings
    var pos: usize = 568;
    std.debug.assert(pos < 65536);
    const map_off: u32 = @intCast(pos);
    pos += MAPS * 32;
    const mws_off: u32 = @intCast(pos);
    pos += MAPS * 56;
    pos = align_up(@as(usize, pos), 8);
    const it_off: u32 = @intCast(pos);
    pos += infos.len * 32;
    pos = align_up(@as(usize, pos), 8);
    const ii_off: u32 = @intCast(pos);
    pos += infos.len * 32;
    pos = align_up(@as(usize, pos), 8);

    // Place path strings first into string pool area to get offsets, then arrays.
    var path_offsets = try alloc.alloc(u32, infos.len);
    for (infos, 0..) |inf, idx| {
        path_offsets[idx] = @intCast(pos);
        if (pos + inf.path.len + 1 > out.len) return error.HeaderTooLarge;
        @memcpy(out[pos .. pos + inf.path.len], inf.path);
        pos += inf.path.len;
        out[pos] = 0;
        pos += 1;
    }
    // pathOffset for ImagesText is VM offset from cache header base == file offset
    // (mapping 0 maps file offset 0 at SharedRegionStart).

    // Emit a flat PathToIntTrie (GenericTrie) mapping each image install name to
    // its index in images[] so DyldSharedCache::hasImagePath finds cached dylibs.
    // Root node has 0 terminal bytes and infos.len edges; each leaf node encodes
    // uleb128(len) + uleb128(idx) + 0x00 (no children).
    pos = align_up(@as(usize, pos), 8);
    const trie_off: usize = pos;
    var leaf_buf: std.ArrayList(u8) = .empty;
    var leaf_offs = try alloc.alloc(u32, infos.len);
    var root_edges_len: usize = 0;
    for (infos) |inf| {
        var tmp_off: std.ArrayList(u8) = .empty;
        try putUleb(&tmp_off, alloc, 16384); // upper bound for child offset size
        root_edges_len += inf.path.len + 1 + tmp_off.items.len;
    }
    // Root header: 1 byte terminal_size (0) + 1 byte child_count (<= 255).
    // Two-pass exact offset calculation:
    var root_buf: std.ArrayList(u8) = .empty;
    if (infos.len > 255) return error.TooManyImagesForFlatTrie;
    // Build leaf payloads first.
    for (0..infos.len) |idx| {
        leaf_offs[idx] = @intCast(leaf_buf.items.len);
        var idx_bytes: std.ArrayList(u8) = .empty;
        try putUleb(&idx_bytes, alloc, idx);
        try putUleb(&leaf_buf, alloc, idx_bytes.items.len);
        try leaf_buf.appendSlice(alloc, idx_bytes.items);
        try leaf_buf.append(alloc, 0); // 0 children
    }
    // Iteratively converge root node size so child offsets are exact.
    var est_root_size: usize = 2 + root_edges_len;
    var iter: usize = 0;
    while (iter < 8) : (iter += 1) {
        root_buf.clearRetainingCapacity();
        try root_buf.append(alloc, 0); // terminal_size = 0
        try root_buf.append(alloc, @intCast(infos.len)); // child_count
        for (infos, 0..) |inf, idx| {
            try root_buf.appendSlice(alloc, inf.path);
            try root_buf.append(alloc, 0);
            try putUleb(&root_buf, alloc, est_root_size + leaf_offs[idx]);
        }
        if (root_buf.items.len == est_root_size) break;
        est_root_size = root_buf.items.len;
    }
    const trie_len: u64 = root_buf.items.len + leaf_buf.items.len;
    if (trie_off + trie_len > out.len) return error.HeaderTooLarge;
    @memcpy(out[trie_off .. trie_off + root_buf.items.len], root_buf.items);
    @memcpy(out[trie_off + root_buf.items.len .. trie_off + trie_len], leaf_buf.items);
    pos = trie_off + trie_len;
    // Reserve a block for objc_optimization_t (referenced by header[0x1d0])
    // with version=0, zero hash table offsets, and headerInfoRWOffset pointing
    // to a zeroed objc_headeropt_rw_t table in the RW mapping so libobjc's
    // header_info_rw lookup doesn't dereference NULL.
    pos = align_up(@as(usize, pos), 16);
    const objc_opts_off: u64 = @intCast(pos);
    const objc_opts_size: u64 = 256;
    pos += objc_opts_size;
    if (pos > out.len) return error.HeaderTooLarge;
    writeU64(out, objc_opts_off + 0x10, objc_hi_rw_off);

    // Write mappings (all satisfy Address - FileOffset == SharedRegionStart).
    for (ms, 0..) |m, idx| {
        const mo = @as(usize, map_off) + idx * 32;
        writeU64(out, mo + 0, m.va);
        writeU64(out, mo + 8, m.sz);
        writeU64(out, mo + 16, m.va - shared_base);
        writeU32(out, mo + 24, m.maxp);
        writeU32(out, mo + 28, m.initp);

        const so = @as(usize, mws_off) + idx * 56;
        writeU64(out, so + 0, m.va);
        writeU64(out, so + 8, m.sz);
        writeU64(out, so + 16, m.va - shared_base);
        writeU64(out, so + 24, 0); // slideInfoOffset
        writeU64(out, so + 32, 0); // slideInfoSize
        writeU64(out, so + 40, 0); // flags
        writeU32(out, so + 48, m.maxp);
        writeU32(out, so + 52, m.initp);
    }

    for (infos, 0..) |inf, idx| {
        const io_off = @as(usize, it_off) + idx * 32;
        // uuid[16] at 0..16: leave deterministic nonzero tag or copy from header? Write zero uuid is acceptable if unique not checked; write per-image uuid handled below if nonzero? Keep derived bytes:
        out[io_off + 0] = 0xd5;
        out[io_off + 1] = 0xc;
        writeU64(out, io_off + 16, inf.text_va);
        writeU32(out, io_off + 24, inf.text_size);
        writeU32(out, io_off + 28, path_offsets[idx]);

        const iio = @as(usize, ii_off) + idx * 32;
        writeU64(out, iio + 0, inf.text_va);
        writeU64(out, iio + 8, 0);
        writeU64(out, iio + 16, @intCast(1000 + idx));
        writeU32(out, iio + 24, path_offsets[idx]); // pathFileOffset (file offset == VM offset from base here)
        writeU32(out, iio + 28, 0);
    }

    // Cache header fields.
    @memcpy(out[0..15], "dyld_v1  arm64e");
    out[15] = 0;
    writeU32(out, 16, map_off); // mappingOffset
    writeU32(out, 20, MAPS); // mappingCount
    writeU32(out, 24, 0);
    writeU32(out, 28, 0);
    writeU64(out, 32, 0); // dyldBaseAddress
    writeU64(out, 40, 0); // codeSignatureOffset
    writeU64(out, 48, 0); // codeSignatureSize
    writeU64(out, 56, 0);
    writeU64(out, 64, 0);
    writeU64(out, 72, 0);
    writeU64(out, 80, 0);
    // UUID (88..104) deterministic non-zero from total size + infos len
    var h: u64 = 0x9e3779b97f4a7c15 ^ (total_size *% 0x100000001b3);
    for (infos) |inf| h = (h ^ inf.text_va) *% 0x100000001b3;
    writeU64(out, 88, h);
    writeU64(out, 96, ~h);
    writeU64(out, 104, 0); // cacheType = 0 development
    writeU32(out, 112, 0);
    writeU32(out, 116, 0);
    writeU64(out, 120, 0);
    writeU64(out, 128, 0);
    writeU64(out, 136, it_off); // imagesTextOffset (VM offset from header base)
    writeU64(out, 144, infos.len); // imagesTextCount
    writeU64(out, 152, 0); // patchInfoAddr
    writeU64(out, 160, 0); // patchInfoSize
    writeU64(out, 168, 0);
    writeU64(out, 176, 0);
    writeU64(out, 184, 0);
    writeU64(out, 192, 0);
    writeU64(out, 200, 0);
    writeU64(out, 208, 0);
    writeU32(out, 216, 2); // platform = PLATFORM_IOS (2)
    writeU32(out, 220, 0x400); // formatVersion: locallyBuiltCache (bit 10), dylibsExpectedOnDisk clear
    writeU64(out, 224, shared_base); // sharedRegionStart
    writeU64(out, 232, total_size); // sharedRegionSize
    writeU64(out, 240, 0); // maxSlide = 0 -> only slide 0 allowed
    // 264 (0x108): dylibsTrieAddr, 272 (0x110): dylibsTrieSize
    writeU64(out, 0x108, shared_base + trie_off);
    writeU64(out, 0x110, trie_len);
    writeU32(out, 312, mws_off); // mappingWithSlideOffset (56-byte dyld_cache_mapping_and_slide_info[]; required when mappingOffset > 0x138)
    writeU32(out, 316, MAPS); // mappingWithSlideCount
    // 320..392 zeros (PBL/prebuilt loader sets omitted).
    // Point dylibsPBLSetAddr (0x148) at shared_base (valid mapped memory whose
    // magic != "d4ps") so initializeClosureMode skips prebuilt loaders instead
    // of dereferencing 0x0.
    writeU64(out, 0x148, shared_base);
    writeU32(out, 364, 27 << 16); // osVersion major 27
    writeU32(out, 368, 0);
    writeU32(out, 372, 0);
    writeU32(out, 392, 0); // subCacheArrayOffset = 0 (monolithic cache)
    writeU32(out, 396, 0); // subCacheArrayCount = 0
    // 400 SymbolFileUUID zeros
    // 416..448 Rosetta fields zero
    writeU32(out, 448, ii_off); // imagesOffset (classic dyld_cache_image_info array)
    writeU32(out, 452, @intCast(infos.len)); // imagesCount
    writeU32(out, 456, 0); // cacheSubType
    // DynamicRegion file offset relative to sharedRegionStart: dyld's preflightCacheFile
    // computes DynamicRegion address as header[0x1f0] + sharedRegionStart. It must not
    // collide with mapping 0 at sharedRegionStart.
    writeU64(out, 0x1f0, align_up(total_size, 0x4000) + 0x4000);
    // Point functionVariantInfoAddr (0x208) at shared_base with size 0 (0x210)
    // so forEachFunctionVariantPatchLocation skips cleanly instead of faulting at 0x4.
    writeU64(out, 0x208, shared_base);
    writeU64(out, 0x210, 0);
    writeU64(out, 464, objc_opts_off);
    writeU64(out, 472, objc_opts_size);
    writeU32(out, 512, 0); // tproMappingsOffset
    writeU32(out, 516, 0); // tproMappingsCount
    writeU32(out, 552, 0x0100000c); // CPU_TYPE_ARM64
    writeU32(out, 556, 0); // subtype ARM64_ALL
    writeU64(out, 560, 0);
    std.debug.print("header str pool end={d} (must be < 65536)\n", .{pos});
}
