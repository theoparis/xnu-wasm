// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! XNU configuration parsing shared by build.zig and the build-time
//! generator tool. Evaluates config/MASTER and <comp>/conf/files{,.wasm}
//! against tools/xnu/tags for the wasm kernel.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const COMPONENTS = [_][]const u8{
    "osfmk", "bsd", "libkern", "iokit", "pexpert", "security", "san", "libsa",
};

pub const PTHREAD_SRCS = [_][]const u8{
    "kern/kern_init.c", "kern/kern_support.c", "kern/kern_synch.c",
};

pub const MACHINE = "wasm";

pub const Macro = struct {
    name: []const u8,
    value: i64,
};

pub const Header = struct {
    name: []const u8,
    macros: std.ArrayList(Macro) = .empty,

    fn set(self: *Header, alloc: Allocator, name: []const u8, value: i64) !void {
        for (self.macros.items) |*m| {
            if (std.mem.eql(u8, m.name, name)) {
                m.value = value;
                return;
            }
        }
        try self.macros.append(alloc, .{ .name = name, .value = value });
    }
};

pub const Comp = struct {
    name: []const u8,
    sources: std.ArrayList([]const u8) = .empty,
    headers: std.ArrayList(Header) = .empty,

    fn header(self: *Comp, alloc: Allocator, name: []const u8) !*Header {
        for (self.headers.items) |*h| {
            if (std.mem.eql(u8, h.name, name)) return h;
        }
        try self.headers.append(alloc, .{ .name = name });
        return &self.headers.items[self.headers.items.len - 1];
    }
};

pub const Pseudo = struct {
    count: usize,
    init: ?[]const u8,
};

pub const State = struct {
    options: std.StringHashMap(?[]const u8),
    pseudo: std.StringHashMap(Pseudo),
    pseudo_order: std.ArrayList([]const u8),
    comps: std.ArrayList(Comp),

    pub fn comp(self: *State, name: []const u8) ?*Comp {
        for (self.comps.items) |*c| {
            if (std.mem.eql(u8, c.name, name)) return c;
        }
        return null;
    }
};

fn readFile(io: Io, alloc: Allocator, path: []const u8) ![]u8 {
    return Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
}

fn readFileMaybe(io: Io, alloc: Allocator, path: []const u8) !?[]u8 {
    return readFile(io, alloc, path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
}

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r");
}

fn readTags(alloc: Allocator, io: Io, tags_path: []const u8) !std.StringHashMap(void) {
    var tags: std.StringHashMap(void) = .empty;
    const data = try readFile(io, alloc, tags_path);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = trimLine(raw);
        const before_comment = if (std.mem.indexOfScalar(u8, line, '#')) |i| line[0..i] else line;
        var it = std.mem.tokenizeAny(u8, before_comment, " \t\r");
        while (it.next()) |tok| {
            try tags.put(alloc, tok, {});
        }
    }
    return tags;
}

fn selected(line: []const u8, tags: *const std.StringHashMap(void)) bool {
    const trimmed = std.mem.trimEnd(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[trimmed.len - 1] != '>') return true;
    const lt = std.mem.lastIndexOfScalar(u8, trimmed, '<') orelse return true;
    const inner = trimmed[lt + 1 .. trimmed.len - 1];
    if (std.mem.indexOfAny(u8, inner, "<>") != null) return true;
    const spec = std.mem.trim(u8, inner, " \t");
    const neg = spec.len > 0 and spec[0] == '!';
    const names = if (neg) spec[1..] else spec;
    var hit = false;
    var it = std.mem.splitScalar(u8, names, ',');
    while (it.next()) |n| {
        if (n.len == 0) continue;
        if (tags.contains(n)) {
            hit = true;
            break;
        }
    }
    return if (neg) !hit else hit;
}

/// Approximation of Python's shlex.split for the MASTER grammar: whitespace
/// separates tokens, single/double quotes group, backslash escapes.
fn shlexSplit(alloc: Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var tok: std.ArrayList(u8) = .empty;
    var have = false;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (quote != 0) {
            if (ch == quote) {
                quote = 0;
                have = true;
            } else if (ch == '\\' and quote == '"' and i + 1 < line.len) {
                i += 1;
                try tok.append(alloc, line[i]);
                have = true;
            } else {
                try tok.append(alloc, ch);
                have = true;
            }
        } else if (ch == ' ' or ch == '\t' or ch == '\r') {
            if (have) {
                try out.append(alloc, try tok.toOwnedSlice(alloc));
                have = false;
            }
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
            have = true;
        } else if (ch == '\\' and i + 1 < line.len) {
            i += 1;
            try tok.append(alloc, line[i]);
            have = true;
        } else {
            try tok.append(alloc, ch);
            have = true;
        }
    }
    if (have) {
        try out.append(alloc, try tok.toOwnedSlice(alloc));
    } else {
        tok.deinit(alloc);
    }
    return out.items;
}

fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

fn parseMaster(
    alloc: Allocator,
    io: Io,
    src_dir: []const u8,
    tags: *const std.StringHashMap(void),
    options: *std.StringHashMap(?[]const u8),
    pseudo: *std.StringHashMap(Pseudo),
    pseudo_order: *std.ArrayList([]const u8),
) !void {
    const files = [_][]const u8{ "MASTER", "MASTER." ++ MACHINE };
    for (files) |fn_name| {
        const path = try std.fs.path.join(alloc, &.{ src_dir, "config", fn_name });
        const data = try readFile(io, alloc, path);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const raw = trimLine(raw_line);
            const ltrim = std.mem.trimStart(u8, raw, " \t\r");
            if (ltrim.len == 0 or ltrim[0] == '#') continue;
            if (!selected(raw, tags)) continue;
            const body_text = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            const body = try shlexSplit(alloc, body_text);
            if (body.len == 0) continue;
            const kw = body[0];
            if (std.mem.eql(u8, kw, "options")) {
                for (body[1..]) |opt| {
                    if (std.mem.indexOfScalar(u8, opt, '=')) |eq| {
                        try options.put(alloc, opt[0..eq], opt[eq + 1 ..]);
                    } else {
                        try options.put(alloc, opt, null);
                    }
                }
            } else if (std.mem.eql(u8, kw, "pseudo-device")) {
                if (body.len < 2) continue;
                var count: usize = 1;
                if (body.len > 2 and isDigits(body[2])) {
                    count = try std.fmt.parseInt(usize, body[2], 10);
                }
                var init: ?[]const u8 = null;
                for (body[1..], 0..) |w, idx| {
                    if (std.mem.eql(u8, w, "init") and idx + 2 < body.len) {
                        init = body[idx + 2];
                        break;
                    }
                }
                if (!pseudo.contains(body[1])) try pseudo_order.append(alloc, body[1]);
                try pseudo.put(alloc, body[1], .{ .count = count, .init = init });
            } else if (std.mem.eql(u8, kw, "makeoptions")) {
                // Evaluated for completeness; the wasm build does not use them.
                if (body.len >= 4) {}
            }
        }
    }
}

fn parseFiles(
    alloc: Allocator,
    io: Io,
    src_dir: []const u8,
    comp: *Comp,
    options: *const std.StringHashMap(?[]const u8),
    pseudo: *const std.StringHashMap(Pseudo),
) !void {
    var present: std.StringHashMap(void) = .empty;
    var it_opts = options.iterator();
    while (it_opts.next()) |e| {
        if (e.value_ptr.* == null) {
            const lower = try asciiLower(alloc, e.key_ptr.*);
            try present.put(alloc, lower, {});
        }
    }

    const files = [_][]const u8{ "files", "files." ++ MACHINE };
    for (files) |fn_name| {
        const path = try std.fs.path.join(alloc, &.{ src_dir, comp.name, "conf", fn_name });
        const data = (try readFileMaybe(io, alloc, path)) orelse continue;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const raw = trimLine(raw_line);
            const before_comment = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var toks: std.ArrayList([]const u8) = .empty;
            var wit = std.mem.tokenizeAny(u8, before_comment, " \t\r");
            while (wit.next()) |t| try toks.append(alloc, t);
            if (toks.items.len < 2) continue;
            const name = toks.items[0];
            const kind = toks.items[1];
            const words = toks.items[2..];

            var ok = true;
            var needs: ?[]const u8 = null;
            if (std.mem.eql(u8, kind, "optional")) {
                var neg = false;
                var nreq: usize = 0;
                for (words) |w| {
                    if (std.mem.eql(u8, w, "not")) {
                        neg = !neg;
                        continue;
                    }
                    if (std.mem.eql(u8, w, "xnu-library") or std.mem.startsWith(u8, w, "bound-checks")) continue;
                    if (std.mem.eql(u8, w, "device-driver") or std.mem.eql(u8, w, "profiling-routine")) continue;
                    nreq += 1;
                    if (nreq == 1) needs = w;
                    const have = present.contains(w) or pseudo.contains(w);
                    if (neg == have) ok = false;
                }
                const comp_options = try std.fmt.allocPrint(alloc, "{s}/OPTIONS/", .{comp.name});
                if (std.mem.startsWith(u8, name, "OPTIONS/") or std.mem.startsWith(u8, name, comp_options)) {
                    const slash = std.mem.lastIndexOfScalar(u8, name, '/').?;
                    const hname = name[slash + 1 ..];
                    var n: i64 = if (present.contains(hname) or pseudo.contains(hname)) 1 else 0;
                    if (pseudo.get(hname)) |p| n = @intCast(p.count);
                    const up = try asciiUpper(alloc, hname);
                    const h = try comp.header(alloc, hname);
                    try h.set(alloc, up, n);
                    continue;
                }
                if (needs) |need| {
                    var n: i64 = 0;
                    if (pseudo.get(need)) |p| n = @intCast(if (p.count != 0) p.count else 1);
                    const macro = try std.fmt.allocPrint(alloc, "N{s}", .{try asciiUpper(alloc, need)});
                    const h = try comp.header(alloc, need);
                    try h.set(alloc, macro, n);
                }
            }
            if (ok and !std.mem.startsWith(u8, name, "OPTIONS/")) {
                try comp.sources.append(alloc, name);
            }
        }
    }
}

fn asciiLower(alloc: Allocator, s: []const u8) ![]const u8 {
    const out = try alloc.alloc(u8, s.len);
    for (s, 0..) |ch, i| {
        out[i] = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
    }
    return out;
}

fn asciiUpper(alloc: Allocator, s: []const u8) ![]const u8 {
    const out = try alloc.alloc(u8, s.len);
    for (s, 0..) |ch, i| {
        out[i] = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
    }
    return out;
}

/// Parse tags + MASTER* + conf/files* and return the complete config state.
pub fn load(alloc: Allocator, io: Io, src_dir: []const u8, tags_path: []const u8) !State {
    const tags = try readTags(alloc, io, tags_path);
    var options: std.StringHashMap(?[]const u8) = .empty;
    var pseudo: std.StringHashMap(Pseudo) = .empty;
    var pseudo_order: std.ArrayList([]const u8) = .empty;
    try parseMaster(alloc, io, src_dir, &tags, &options, &pseudo, &pseudo_order);

    var state = State{
        .options = options,
        .pseudo = pseudo,
        .pseudo_order = pseudo_order,
        .comps = .empty,
    };
    for (COMPONENTS) |comp_name| {
        var comp = Comp{ .name = comp_name };
        try parseFiles(alloc, io, src_dir, &comp, &options, &pseudo);
        if (std.mem.eql(u8, comp_name, "libkern")) {
            try comp.sources.append(alloc, "libkern/version.c");
        }
        var fixed: std.ArrayList([]const u8) = .empty;
        for (comp.sources.items) |s| {
            if (std.mem.startsWith(u8, s, "./")) {
                try fixed.append(alloc, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ comp.name, s[2..] }));
            } else {
                try fixed.append(alloc, s);
            }
        }
        comp.sources = fixed;
        try state.comps.append(alloc, comp);
    }
    // pthread is built from tools/xnu/libpthread (presence checked by caller).
    var pthread = Comp{ .name = "pthread" };
    for (PTHREAD_SRCS) |s| {
        try pthread.sources.append(alloc, try std.fmt.allocPrint(alloc, "libpthread/{s}", .{s}));
    }
    try state.comps.append(alloc, pthread);
    return state;
}

/// Write the generated option headers and meta_features.h for every component.
pub fn writeHeaders(alloc: Allocator, io: Io, state: *State, out_dir: []const u8) !void {
    for (state.comps.items) |*comp| {
        if (std.mem.eql(u8, comp.name, "pthread")) continue;
        const cdir = try std.fs.path.join(alloc, &.{ out_dir, comp.name });
        try Dir.cwd().createDirPath(io, cdir);

        std.sort.pdq(Header, comp.headers.items, {}, struct {
            fn less(_: void, a: Header, b: Header) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);

        var meta: std.ArrayList(u8) = .empty;
        for (comp.headers.items) |*h| {
            std.sort.pdq(Macro, h.macros.items, {}, struct {
                fn less(_: void, a: Macro, b: Macro) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.less);
            var buf: std.ArrayList(u8) = .empty;
            for (h.macros.items) |m| {
                try buf.print(alloc, "#define {s} {d}\n", .{ m.name, m.value });
            }
            const hname = try std.fmt.allocPrint(alloc, "{s}.h", .{h.name});
            const hpath = try std.fs.path.join(alloc, &.{ cdir, hname });
            try Dir.cwd().writeFile(io, .{ .sub_path = hpath, .data = buf.items });
            try meta.print(alloc, "#include <{s}>\n", .{hname});
        }
        const mfpath = try std.fs.path.join(alloc, &.{ cdir, "meta_features.h" });
        try Dir.cwd().writeFile(io, .{ .sub_path = mfpath, .data = meta.items });
    }
}

/// Sorted -D flags derived from the evaluated options.
pub fn optionDefines(alloc: Allocator, state: *const State) ![]const []const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    var it = state.options.iterator();
    while (it.next()) |e| try keys.append(alloc, e.key_ptr.*);
    std.sort.pdq([]const u8, keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var out: std.ArrayList([]const u8) = .empty;
    for (keys.items) |k| {
        const v = state.options.get(k).?;
        if (v) |val| {
            try out.append(alloc, try std.fmt.allocPrint(alloc, "-D{s}={s}", .{ k, val }));
        } else {
            try out.append(alloc, try std.fmt.allocPrint(alloc, "-D{s}=1", .{k}));
        }
    }
    return out.items;
}

pub const common_flags = [_][]const u8{
    "-ffreestanding",
    "-nostdlibinc",
    "-mbulk-memory",
    "-msign-ext",
    "-mnontrapping-fptoint",
    "-mmutable-globals",
    "-O2",
    "-fno-builtin",
    "-fno-common",
    "-ftrivial-auto-var-init=zero",
    "-fsigned-bitfields",
    "-fno-strict-aliasing",
    "-fno-c++-static-destructors",
    "-ferror-limit=20",
    "-w",
    "-fblocks",
    "-DAPPLE",
    "-DKERNEL",
    "-DKERNEL_PRIVATE",
    "-DXNU_KERNEL_PRIVATE",
    "-DPRIVATE",
    "-D__MACHO__=1",
    "-Dvolatile=__volatile",
    "-DXNU_KERN_EVENT_DATA_IS_VLA",
    "-DCURRENT_MACHINE_CONFIG_LC=wasm",
    "-DOS_FIREHOSE_SPI=1",
    "-D__APPLE__",
    "-D__ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__=260000",
    "-DLP64",
    "-DPAGE_SIZE_FIXED",
    "-Dwasm",
    "-DWASM",
    "-D__WASM__",
    "-DXNU_PLATFORM_iPhoneOS",
    "-DXNU_TARGET_OS_IPHONE",
};

pub const pthread_extra_flags = [_][]const u8{
    "-Dpthread_kern=pthread_kext_kern",
    "-Dcurrent_uthread=pthread_kext_current_uthread",
    "-Dvm_fault=vm_fault_external",
    "-Dmach_vm_allocate=mach_vm_allocate_external",
    "-Dmach_vm_deallocate=mach_vm_deallocate_external",
    "-Dmach_vm_map=mach_vm_map_external",
    "-Wno-int-conversion",
    "-Wno-incompatible-function-pointer-types",
    "-Wno-incompatible-pointer-types",
    "-D__PTHREAD_EXPOSE_INTERNALS__",
    "-DABSOLUTETIME_SCALAR_TYPE",
    "-DNEEDS_SCHED_CALL_T",
};

pub const cxx_flags = [_][]const u8{
    "-std=gnu++2b",
    "-fno-exceptions",
    "-fno-rtti",
    "-fsized-deallocation",
    "-fno-threadsafe-statics",
};

pub fn compFlags(comp: []const u8) []const []const u8 {
    if (std.mem.eql(u8, comp, "osfmk")) return &.{ "-DMACH_KERNEL_PRIVATE", "-DMACH_KERNEL" };
    if (std.mem.eql(u8, comp, "bsd")) return &.{ "-DDRIVER_PRIVATE", "-D_KERNEL_BUILD", "-DKERNEL_BUILD", "-DMACH_KERNEL", "-DBSD_BUILD", "-DBSD_KERNEL_PRIVATE", "-DLP64_DEBUG=0", "-DNFSCLIENT" };
    if (std.mem.eql(u8, comp, "libkern")) return &.{ "-DLIBKERN_KERNEL_PRIVATE", "-DOSALLOCDEBUG=1" };
    if (std.mem.eql(u8, comp, "iokit")) return &.{ "-DDRIVER_PRIVATE", "-DIOKIT_KERNEL_PRIVATE", "-DDRIVERKIT_PRIVATE=1", "-DIOMATCHDEBUG=1", "-DIOALLOCDEBUG=1", "-DPRIVATE_WIFI_ONLY=1", "-DIOASSERT=0" };
    if (std.mem.eql(u8, comp, "pexpert")) return &.{"-DPEXPERT_KERNEL_PRIVATE"};
    if (std.mem.eql(u8, comp, "security")) return &.{"-DBSD_KERNEL_PRIVATE"};
    if (std.mem.eql(u8, comp, "libsa")) return &.{"-DLIBSA_KERNEL_PRIVATE"};
    if (std.mem.eql(u8, comp, "san")) return &.{};
    return &.{};
}

/// Include directories in the exact order the original build used, as
/// relative-to-src subdirectories (with "gen:" prefix for generated dirs).
pub const include_dirs = [_][]const u8{
    "gen:kmig/{comp}",
    "gen:{comp}",
    "src:{comp}",
    "gen:osfmk",
    "src:osfmk",
    "gen:bsd",
    "src:bsd",
    "gen:libkern",
    "src:libkern",
    "gen:iokit",
    "src:iokit",
    "gen:pexpert",
    "src:pexpert",
    "gen:libsa",
    "src:libsa",
    "gen:san",
    "src:san",
    "gen:export",
    "src:osfmk/wasm/sdk",
    "src:osfmk/libsa",
    "src:EXTERNAL_HEADERS",
    "src:",
};

pub fn fileFlags(alloc: Allocator, src: []const u8, src_dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const dir = std.fs.path.dirname(src) orelse "";
    if (std.mem.eql(u8, dir, "osfmk/vm") or std.mem.eql(u8, dir, "bsd/vm") or
        std.mem.eql(u8, src, "bsd/kern/kern_mman.c"))
    {
        try out.append(alloc, "-DVM_UNSAFE_TYPES");
    }
    if (std.mem.startsWith(u8, dir, "osfmk/corecrypto")) {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "-I{s}/EXTERNAL_HEADERS/corecrypto", .{src_dir}));
    }
    return out.items;
}
