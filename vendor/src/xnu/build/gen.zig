// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Build-time generator for the wasm XNU tree: exported headers, version
//! files, BSD syscall tables, ioconf, MIG stubs (through the vendored
//! migcom), and DriverKit IIG output.

const std = @import("std");
const config = @import("config.zig");
const iig = @import("iig.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

fn absPath(alloc: Allocator, io: Io, p: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(p)) return alloc.dupe(u8, p);
    const cwd = try std.process.currentPathAlloc(io, alloc);
    return std.fs.path.join(alloc, &.{ cwd, p });
}

fn readFile(alloc: Allocator, io: Io, path: []const u8) ![]u8 {
    return Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
}

fn writeFile(alloc: Allocator, io: Io, path: []const u8, data: []const u8) !void {
    _ = alloc;
    if (std.fs.path.dirname(path)) |d| {
        if (d.len > 0) try Dir.cwd().createDirPath(io, d);
    }
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn existsFile(io: Io, path: []const u8) bool {
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn existsDir(io: Io, path: []const u8) bool {
    var d = Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

const Entry = struct {
    name: []const u8,
    is_dir: bool,
    is_file: bool,
};

fn listDir(alloc: Allocator, io: Io, path: []const u8) ![]Entry {
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var entries: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        try entries.append(alloc, .{
            .name = try alloc.dupe(u8, e.name),
            .is_dir = e.kind == .directory,
            .is_file = e.kind == .file,
        });
    }
    std.sort.pdq(Entry, entries.items, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    return entries.items;
}

fn runCapture(alloc: Allocator, io: Io, argv: []const []const u8, cwd: ?[]const u8) ![]const u8 {
    const res = try std.process.run(alloc, io, .{
        .argv = argv,
        .cwd = if (cwd) |c| .{ .path = c } else .inherit,
    });
    if (!res.term.eql(.success)) {
        const err_tail = if (res.stderr.len > 4000) res.stderr[res.stderr.len - 4000 ..] else res.stderr;
        const out_tail = if (res.stdout.len > 1000) res.stdout[res.stdout.len - 1000 ..] else res.stdout;
        std.debug.print("command failed: {s}\n{s}{s}\n", .{ argv[0], out_tail, err_tail });
        return error.CommandFailed;
    }
    return res.stdout;
}

fn runStdin(io: Io, argv: []const []const u8, cwd: []const u8, input: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    defer child.kill(io);
    const stdin_file = child.stdin.?;
    var wbuf: [16384]u8 = undefined;
    var w = stdin_file.writerStreaming(io, &wbuf);
    try w.interface.writeAll(input);
    try w.interface.flush();
    stdin_file.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    if (!term.eql(.success)) return error.MigcomFailed;
}

fn makeLineTokens(alloc: Allocator, line: []const u8, name: []const u8) !?[]const []const u8 {
    if (!std.mem.startsWith(u8, line, name)) return null;
    var i = name.len;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i >= line.len or line[i] != '=') return null;
    if (i != name.len and line[i - 1] != ' ' and line[i - 1] != '\t') return null;
    var toks: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, line[i + 1 ..], " \t\r");
    while (it.next()) |t| try toks.append(alloc, t);
    return toks.items;
}

const MakeVars = struct {
    uuhdrs: []const []const u8 = &.{},
    ushdrs: []const []const u8 = &.{},
    kssrc: []const []const u8 = &.{},
    device_files: []const []const u8 = &.{},
    kusrc: []const []const u8 = &.{},
};

fn readMakeVars(alloc: Allocator, io: Io, makefile: []const u8) !MakeVars {
    var out: MakeVars = .{};
    const raw = readFile(alloc, io, makefile) catch return out;
    const text = try std.mem.replaceOwned(u8, alloc, raw, "\\\n", " ");
    var found: [5]bool = @splat(false);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        for ([_][]const u8{ "MIG_UUHDRS", "MIG_USHDRS", "MIG_KSSRC", "DEVICE_FILES", "MIG_KUSRC" }, 0..) |name, vi| {
            if (found[vi]) continue;
            if (try makeLineTokens(alloc, line, name)) |toks| {
                found[vi] = true;
                switch (vi) {
                    0 => out.uuhdrs = toks,
                    1 => out.ushdrs = toks,
                    2 => out.kssrc = toks,
                    3 => out.device_files = toks,
                    else => out.kusrc = toks,
                }
            }
        }
    }
    return out;
}

fn replaceTokens(alloc: Allocator, input: []const u8, pairs: []const [2][]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '#') {
            var matched = false;
            for (pairs) |p| {
                if (std.mem.startsWith(u8, input[i..], p[0])) {
                    try out.appendSlice(alloc, p[1]);
                    i += p[0].len;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
        }
        try out.append(alloc, input[i]);
        i += 1;
    }
    return out.items;
}

fn utcBuildDate(alloc: Allocator, io: Io, environ: *const std.process.Environ.Map) ![]const u8 {
    var secs: u64 = undefined;
    if (environ.get("SOURCE_DATE_EPOCH")) |s| {
        secs = std.fmt.parseInt(u64, s, 10) catch 0;
    } else {
        const ts = Io.Clock.real.now(io);
        secs = if (ts.nanoseconds < 0) 0 else @intCast(@divTrunc(ts.nanoseconds, 1_000_000_000));
    }
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const wd = weekdays[@intCast((day.day + 4) % 7)];
    const mon = months[@backingInt(md.month) - 1];
    return std.fmt.allocPrint(alloc, "{s} {s} {d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC {d}", .{
        wd, mon, md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), yd.year,
    });
}

fn genExports(alloc: Allocator, io: Io, src_abs: []const u8, out_abs: []const u8) !void {
    const outdir = try std.fs.path.join(alloc, &.{ out_abs, "export", "san" });
    try Dir.cwd().createDirPath(io, outdir);
    for ([_][]const u8{ "memory", "coverage", "tools" }) |sub| {
        const sd = try std.fs.path.join(alloc, &.{ src_abs, "san", sub });
        for (try listDir(alloc, io, sd)) |e| {
            if (!e.is_file or !std.mem.endsWith(u8, e.name, ".h")) continue;
            const target = try std.fs.path.join(alloc, &.{ sd, e.name });
            const dst = try std.fs.path.join(alloc, &.{ outdir, e.name });
            const content = try std.fmt.allocPrint(alloc, "#include \"{s}\"\n", .{target});
            try writeFile(alloc, io, dst, content);
        }
    }
}

fn genExportsSkywalk(alloc: Allocator, io: Io, src_abs: []const u8, out_abs: []const u8) !void {
    const outdir = try std.fs.path.join(alloc, &.{ out_abs, "export", "skywalk" });
    try Dir.cwd().createDirPath(io, outdir);
    const sk = try std.fs.path.join(alloc, &.{ src_abs, "bsd", "skywalk" });
    for (try listDir(alloc, io, sk)) |sub_e| {
        if (!sub_e.is_dir) continue;
        const sd = try std.fs.path.join(alloc, &.{ sk, sub_e.name });
        for (try listDir(alloc, io, sd)) |e| {
            if (!e.is_file or !std.mem.endsWith(u8, e.name, ".h")) continue;
            const top = try std.fs.path.join(alloc, &.{ sk, e.name });
            if (existsFile(io, top)) continue;
            const target = try std.fs.path.join(alloc, &.{ sd, e.name });
            const dst = try std.fs.path.join(alloc, &.{ outdir, e.name });
            const content = try std.fmt.allocPrint(alloc, "#include \"{s}\"\n", .{target});
            try writeFile(alloc, io, dst, content);
        }
    }
}

fn genMisc(alloc: Allocator, io: Io, src_abs: []const u8, out_abs: []const u8, environ: *const std.process.Environ.Map) !void {
    const ver_in = environ.get("XNU_DARWIN_VERSION") orelse "25.4.0";
    var parts: [3][]const u8 = .{ "0", "0", "0" };
    var it = std.mem.splitScalar(u8, ver_in, '.');
    var idx: usize = 0;
    while (it.next()) |p| {
        if (idx < 3) parts[idx] = p;
        idx += 1;
    }
    const short_ver = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ parts[0], parts[1] });
    const stage = "VERSION_STAGE_RELEASE";

    const tpl_path = try std.fs.path.join(alloc, &.{ src_abs, "libkern", "libkern", "version.h.template" });
    var tpl: []const u8 = try readFile(alloc, io, tpl_path);
    const h_pairs = [_][2][]const u8{
        .{ "###KERNEL_VERSION_LONG###", ver_in },
        .{ "###KERNEL_VERSION_SHORT###", short_ver },
        .{ "###KERNEL_VERSION_MAJOR###", parts[0] },
        .{ "###KERNEL_VERSION_MINOR###", parts[1] },
        .{ "###KERNEL_VERSION_VARIANT###", parts[2] },
        .{ "###KERNEL_VERSION_REVISION###", parts[2] },
        .{ "###KERNEL_VERSION_STAGE###", stage },
        .{ "###KERNEL_VERSION_PRERELEASE_LEVEL###", "0" },
        .{ "###KERNEL_BUILD_CONFIG###", "release" },
        .{ "###KERNEL_BUILDER###", "unkernel" },
        .{ "###KERNEL_BUILD_OBJROOT###", "xnu-wasm" },
        .{ "###KERNEL_BUILD_DATE###", "" },
        .{ "###KERNEL_BUILD_STAMP###", "" },
    };
    tpl = try replaceTokens(alloc, tpl, &h_pairs);
    const vh_path = try std.fs.path.join(alloc, &.{ out_abs, "libkern", "libkern", "version.h" });
    try writeFile(alloc, io, vh_path, tpl);

    const build_date = try utcBuildDate(alloc, io, environ);
    const vc_path = try std.fs.path.join(alloc, &.{ src_abs, "config", "version.c.template" });
    var vc: []const u8 = try readFile(alloc, io, vc_path);
    const c_pairs = [_][2][]const u8{
        .{ "###KERNEL_VERSION_LONG###", ver_in },
        .{ "###KERNEL_VERSION_SHORT###", short_ver },
        .{ "###KERNEL_VERSION_MAJOR###", parts[0] },
        .{ "###KERNEL_VERSION_MINOR###", parts[1] },
        .{ "###KERNEL_VERSION_VARIANT###", parts[2] },
        .{ "###KERNEL_VERSION_REVISION###", parts[2] },
        .{ "###KERNEL_VERSION_STAGE###", stage },
        .{ "###KERNEL_VERSION_PRERELEASE_LEVEL###", "0" },
        .{ "###KERNEL_BUILD_CONFIG###", "release" },
        .{ "###KERNEL_BUILDER###", "unkernel" },
        .{ "###KERNEL_BUILD_DATE###", build_date },
        .{ "###KERNEL_BUILD_OBJROOT###", "xnu-12377.121.6~1/RELEASE_WASM" },
    };
    vc = try replaceTokens(alloc, vc, &c_pairs);
    const vc_out = try std.fs.path.join(alloc, &.{ out_abs, "libkern", "version.c" });
    try writeFile(alloc, io, vc_out, vc);

    const sysd = try std.fs.path.join(alloc, &.{ out_abs, "bsd", "sys" });
    try Dir.cwd().createDirPath(io, sysd);
    const script = try std.fs.path.join(alloc, &.{ src_abs, "bsd", "sys", "make_posix_availability.sh" });
    const posix_out = try std.fs.path.join(alloc, &.{ sysd, "_posix_availability.h" });
    _ = try runCapture(alloc, io, &.{ "sh", script, posix_out }, null);
    const alias_out = try std.fs.path.join(alloc, &.{ sysd, "_symbol_aliasing.h" });
    try writeFile(alloc, io, alias_out, "#ifndef _CDEFS_H_\n# error \"Never use <sys/_symbol_aliasing.h> directly.\"\n#endif\n");
}

fn genSyscalls(alloc: Allocator, io: Io, src_abs: []const u8, out_abs: []const u8) !void {
    const work = try std.fs.path.join(alloc, &.{ out_abs, "bsd" });
    const sysdir = try std.fs.path.join(alloc, &.{ work, "sys" });
    try Dir.cwd().createDirPath(io, sysdir);
    const master_src = try std.fs.path.join(alloc, &.{ src_abs, "bsd", "kern", "syscalls.master" });
    const master_dst = try std.fs.path.join(alloc, &.{ work, "bsd.syscalls.master" });
    try writeFile(alloc, io, master_dst, try readFile(alloc, io, master_src));
    const ms = try std.fs.path.join(alloc, &.{ src_abs, "bsd", "kern", "makesyscalls.sh" });
    const kinds = [_]struct { kind: []const u8, dest: []const u8 }{
        .{ .kind = "table", .dest = "" },
        .{ .kind = "names", .dest = "" },
        .{ .kind = "audit", .dest = "" },
        .{ .kind = "header", .dest = "sys" },
        .{ .kind = "proto", .dest = "sys" },
    };
    for (kinds) |k| {
        const cwd = if (k.dest.len > 0)
            try std.fs.path.join(alloc, &.{ work, k.dest })
        else
            work;
        _ = try runCapture(alloc, io, &.{ "sh", ms, master_dst, k.kind }, cwd);
    }
    for ([_][]const u8{ "init_sysent.c", "syscalls.c", "audit_kevents.c" }) |f| {
        const p = try std.fs.path.join(alloc, &.{ sysdir, f });
        Dir.cwd().deleteFile(io, p) catch {};
    }
}

fn genIoconf(alloc: Allocator, io: Io, state: *const config.State, out_abs: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(alloc, "#include <dev/busvar.h>\n\n");
    for (state.pseudo_order.items) |n| {
        const p = state.pseudo.get(n).?;
        if (p.init) |init| {
            try buf.print(alloc, "extern int {s}(int);\n", .{init});
        }
    }
    try buf.appendSlice(alloc, "\nstruct pseudo_init pseudo_inits[] = {\n");
    for (state.pseudo_order.items) |n| {
        const p = state.pseudo.get(n).?;
        if (p.init) |init| {
            const cnt = if (p.count > 1) p.count else 1;
            try buf.print(alloc, "\t{{{d},\t{s}}},\n", .{ cnt, init });
        }
    }
    try buf.appendSlice(alloc, "\t{0,\t0},\n};\n");
    const dst = try std.fs.path.join(alloc, &.{ out_abs, "bsd", "ioconf.c" });
    try writeFile(alloc, io, dst, buf.items);
}

const MigJob = struct {
    defs: []const u8,
    out_dir: []const u8,
    extra_cpp: []const []const u8,
    migargs: []const []const u8,
    copy_header_src: ?[]const u8 = null,
    copy_header_dst: ?[]const u8 = null,
};

const MigCtx = struct {
    io: Io,
    zig_exe: ?[]const u8,
    clang: []const u8,
    migcom: []const u8,
    cflags: []const []const u8,
    work_dir: []const u8,
    counter: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn runOne(self: *MigCtx, a: Allocator, job: MigJob) !void {
        const defs_content = try readFile(a, self.io, job.defs);
        try Dir.cwd().createDirPath(self.io, job.out_dir);
        const n = self.counter.fetchAdd(1, .monotonic);
        const tmp_c = try std.fmt.allocPrint(a, "{s}/{d}.c", .{ self.work_dir, n });
        const wrapper = try std.fmt.allocPrint(a, "#line 1 \"{s}\"\n{s}", .{ job.defs, defs_content });
        try writeFile(a, self.io, tmp_c, wrapper);

        var cpp_argv: std.ArrayList([]const u8) = .empty;
        if (self.zig_exe) |zig| {
            try cpp_argv.appendSlice(a, &.{ zig, "cc" });
        } else {
            try cpp_argv.append(a, self.clang);
        }
        try cpp_argv.append(a, "-E");
        try cpp_argv.appendSlice(a, self.cflags);
        try cpp_argv.appendSlice(a, job.extra_cpp);
        try cpp_argv.appendSlice(a, &.{ "-I", std.fs.path.dirname(job.defs) orelse ".", tmp_c });
        const cpp = try runCapture(a, self.io, cpp_argv.items, null);
        Dir.cwd().deleteFile(self.io, tmp_c) catch {};

        var mig_argv: std.ArrayList([]const u8) = .empty;
        try mig_argv.append(a, self.migcom);
        try mig_argv.appendSlice(a, job.migargs);
        try runStdin(self.io, mig_argv.items, job.out_dir, cpp);

        if (job.copy_header_src) |src_h| {
            const dst_h = job.copy_header_dst.?;
            if (std.fs.path.dirname(dst_h)) |d| try Dir.cwd().createDirPath(self.io, d);
            try writeFile(a, self.io, dst_h, try readFile(a, self.io, src_h));
        }
    }

    fn runBatch(self: *MigCtx, jobs: []const MigJob) !void {
        if (jobs.len == 0) return;
        try Dir.cwd().createDirPath(self.io, self.work_dir);
        const max_threads = @min(jobs.len, @max(1, std.Thread.getCpuCount() catch 4));
        if (max_threads <= 1) {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            for (jobs) |job| {
                _ = arena.reset(.retain_capacity);
                try self.runOne(arena.allocator(), job);
            }
            return;
        }
        var next_idx = std.atomic.Value(usize).init(0);
        var failed = std.atomic.Value(bool).init(false);
        const Worker = struct {
            ctx: *MigCtx,
            jobs: []const MigJob,
            next_idx: *std.atomic.Value(usize),
            failed: *std.atomic.Value(bool),

            fn run(w: @This()) void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                while (!w.failed.load(.monotonic)) {
                    const idx = w.next_idx.fetchAdd(1, .monotonic);
                    if (idx >= w.jobs.len) break;
                    _ = arena.reset(.retain_capacity);
                    w.ctx.runOne(arena.allocator(), w.jobs[idx]) catch |err| {
                        std.debug.print("mig job failed ({s}): {t}\n", .{ w.jobs[idx].defs, err });
                        w.failed.store(true, .monotonic);
                        return;
                    };
                }
            }
        };
        var threads_buf: [64]std.Thread = undefined;
        const nthreads = @min(max_threads, threads_buf.len);
        for (0..nthreads) |ti| {
            threads_buf[ti] = try std.Thread.spawn(.{}, Worker.run, .{Worker{
                .ctx = self,
                .jobs = jobs,
                .next_idx = &next_idx,
                .failed = &failed,
            }});
        }
        for (threads_buf[0..nthreads]) |t| t.join();
        if (failed.load(.monotonic)) return error.MigcomFailed;
    }
};

fn genMig(io: Io, src_abs: []const u8, out_abs: []const u8, config_abs: []const u8, zig_exe: ?[]const u8, clang: []const u8, migcom: []const u8, state: *const config.State) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var cflags: std.ArrayList([]const u8) = .empty;
    const target_arg = if (zig_exe != null) "--target=wasm64-freestanding" else "--target=wasm64-unknown-unknown";
    try cflags.appendSlice(a, &.{ target_arg, "-ffreestanding", "-nostdlibinc", "-mbulk-memory", "-msign-ext", "-mnontrapping-fptoint", "-mmutable-globals", "-O2", "-fno-builtin", "-fno-common", "-ftrivial-auto-var-init=zero", "-fsigned-bitfields", "-fno-strict-aliasing", "-fno-c++-static-destructors", "-ferror-limit=20", "-w", "-fblocks", "-DAPPLE", "-DKERNEL", "-DKERNEL_PRIVATE", "-DXNU_KERNEL_PRIVATE", "-DPRIVATE", "-D__MACHO__=1", "-Dvolatile=__volatile", "-DXNU_KERN_EVENT_DATA_IS_VLA", "-DCURRENT_MACHINE_CONFIG_LC=wasm", "-DOS_FIREHOSE_SPI=1", "-D__APPLE__", "-D__ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__=260000", "-DLP64", "-DPAGE_SIZE_FIXED", "-Dwasm", "-DWASM", "-D__WASM__", "-DXNU_PLATFORM_iPhoneOS", "-DXNU_TARGET_OS_IPHONE" });
    try cflags.appendSlice(a, try config.optionDefines(a, state));
    try cflags.appendSlice(a, config.compFlags("osfmk"));
    try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/libsa", .{src_abs}));
    try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/osfmk", .{config_abs}));
    try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/kmig/osfmk", .{out_abs}));
    try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/osfmk", .{src_abs}));
    const comps = [_][]const u8{ "osfmk", "bsd", "libkern", "iokit", "pexpert", "libsa", "san" };
    for (comps) |c| {
        try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/{s}", .{ out_abs, c }));
        try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/{s}", .{ src_abs, c }));
    }
    try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/export", .{out_abs}));
    try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/osfmk/wasm/sdk", .{src_abs}));
    try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/osfmk/libsa", .{src_abs}));
    try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}/EXTERNAL_HEADERS", .{src_abs}));
    try cflags.append(a, try std.fmt.allocPrint(a, "-I{s}", .{src_abs}));
    try cflags.appendSlice(a, &.{ "-include", try std.fmt.allocPrint(a, "{s}/osfmk/meta_features.h", .{config_abs}) });

    const work_dir = try std.fs.path.join(a, &.{ out_abs, ".mig-work" });
    var ctx = MigCtx{
        .io = io,
        .zig_exe = zig_exe,
        .clang = clang,
        .migcom = migcom,
        .cflags = cflags.items,
        .work_dir = work_dir,
    };

    const KS = [_][]const u8{ "-DMACH_KERNEL_PRIVATE", "-DKERNEL_SERVER=1" };
    const KU = [_][]const u8{ "-DMACH_KERNEL_PRIVATE", "-DKERNEL_USER=1", "-DEXC_SERVER_AUDITTOKEN=1", "-DMACH_EXC_SERVER_AUDITTOKEN=1" };
    const devnull = "/dev/null";

    const osfmk = try std.fs.path.join(a, &.{ src_abs, "osfmk" });
    const entries = try listDir(a, io, osfmk);

    const SubMake = struct { sub: []const u8, sd: []const u8, od: []const u8, mv: MakeVars };
    var subs: std.ArrayList(SubMake) = .empty;
    for (entries) |ent| {
        if (!ent.is_dir) continue;
        const sd = try std.fs.path.join(a, &.{ osfmk, ent.name });
        try subs.append(a, .{
            .sub = ent.name,
            .sd = sd,
            .od = try std.fs.path.join(a, &.{ out_abs, "osfmk", ent.name }),
            .mv = try readMakeVars(a, io, try std.fs.path.join(a, &.{ sd, "Makefile" })),
        });
    }

    // 1. Exported (user-visible) MIG headers every component sees.
    var phase1: std.ArrayList(MigJob) = .empty;
    for (subs.items) |s| {
        for (s.mv.uuhdrs) |h| {
            if (!std.mem.endsWith(u8, h, ".h")) continue;
            const defs_name = try std.fmt.allocPrint(a, "{s}.defs", .{h[0 .. h.len - 2]});
            const defs = try std.fs.path.join(a, &.{ s.sd, defs_name });
            if (!existsFile(io, defs)) continue;
            try phase1.append(a, .{
                .defs = defs,
                .out_dir = s.od,
                .extra_cpp = &.{},
                .migargs = try a.dupe([]const u8, &.{ "-novouchers", "-server", devnull, "-user", devnull, "-header", h }),
            });
        }
        for (s.mv.ushdrs) |h| {
            const suffix = "_server.h";
            if (!std.mem.endsWith(u8, h, suffix)) continue;
            const defs_name = try std.fmt.allocPrint(a, "{s}.defs", .{h[0 .. h.len - suffix.len]});
            const defs = try std.fs.path.join(a, &.{ s.sd, defs_name });
            if (!existsFile(io, defs)) continue;
            try phase1.append(a, .{
                .defs = defs,
                .out_dir = s.od,
                .extra_cpp = &.{},
                .migargs = try a.dupe([]const u8, &.{ "-novouchers", "-server", devnull, "-user", devnull, "-header", devnull, "-sheader", h }),
            });
        }
    }
    try ctx.runBatch(phase1.items);

    // 2. Kernel-side stubs and headers (MIG_KSSRC / MIG_KUSRC).
    var phase2: std.ArrayList(MigJob) = .empty;
    for (subs.items) |s| {
        const od = try std.fs.path.join(a, &.{ out_abs, "kmig", "osfmk", s.sub });

        var ks: std.ArrayList([]const u8) = .empty;
        try ks.appendSlice(a, s.mv.kssrc);
        try ks.appendSlice(a, s.mv.device_files);
        for (ks.items) |base| {
            if (!std.mem.endsWith(u8, base, ".c")) continue;
            const stem = base[0 .. base.len - 2];
            var defs_name: ?[]const u8 = null;
            inline for (.{ "_server", "Server" }) |suf| {
                if (std.mem.endsWith(u8, stem, suf)) {
                    defs_name = try std.fmt.allocPrint(a, "{s}.defs", .{stem[0 .. stem.len - suf.len]});
                }
            }
            const dn = defs_name orelse continue;
            const defs = try std.fs.path.join(a, &.{ s.sd, dn });
            if (!existsFile(io, defs)) continue;
            const sheader = try std.fmt.allocPrint(a, "{s}.h", .{stem});
            try phase2.append(a, .{
                .defs = defs,
                .out_dir = od,
                .extra_cpp = &KS,
                .migargs = try a.dupe([]const u8, &.{
                    "-novouchers", "-mach_msg2", "-user", devnull, "-header", devnull, "-server", base, "-sheader", sheader,
                }),
            });
        }
        for (s.mv.kusrc) |base| {
            if (!std.mem.endsWith(u8, base, ".c")) continue;
            const stem = base[0 .. base.len - 2];
            const name = if (std.mem.endsWith(u8, stem, "_user")) stem[0 .. stem.len - 5] else stem;
            const defs_name = try std.fmt.allocPrint(a, "{s}.defs", .{name});
            const defs = try std.fs.path.join(a, &.{ s.sd, defs_name });
            if (!existsFile(io, defs)) continue;
            const header_name = try std.fmt.allocPrint(a, "{s}.h", .{name});
            const exp = try std.fs.path.join(a, &.{ out_abs, "export", s.sub });
            try phase2.append(a, .{
                .defs = defs,
                .out_dir = od,
                .extra_cpp = &KU,
                .migargs = try a.dupe([]const u8, &.{
                    "-novouchers", "-maxonstack", "1024", "-user", base, "-header", header_name, "-server", devnull, "-sheader", devnull,
                }),
                .copy_header_src = try std.fs.path.join(a, &.{ od, header_name }),
                .copy_header_dst = try std.fs.path.join(a, &.{ exp, header_name }),
            });
        }
    }
    try ctx.runBatch(phase2.items);
    Dir.cwd().deleteTree(io, work_dir) catch {};
}

fn genIig(alloc: Allocator, io: Io, src_abs: []const u8, out_abs: []const u8, zig_exe: ?[]const u8, clangxx: []const u8) !void {
    const dk = try std.fs.path.join(alloc, &.{ src_abs, "iokit", "DriverKit" });
    const inc = try std.fs.path.join(alloc, &.{ out_abs, "iig-inc" });
    try Dir.cwd().createDirPath(io, inc);
    const link = try std.fs.path.join(alloc, &.{ inc, "DriverKit" });
    Dir.cwd().symLink(io, dk, link, .{}) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const hdr = try std.fs.path.join(alloc, &.{ out_abs, "export", "DriverKit" });
    const imp = try std.fs.path.join(alloc, &.{ out_abs, "iokit", "DriverKit" });
    try Dir.cwd().createDirPath(io, hdr);
    try Dir.cwd().createDirPath(io, imp);

    for (try listDir(alloc, io, dk)) |e| {
        if (e.is_file and std.mem.endsWith(u8, e.name, ".h")) {
            const target = try std.fs.path.join(alloc, &.{ dk, e.name });
            const dst = try std.fs.path.join(alloc, &.{ hdr, e.name });
            try writeFile(alloc, io, dst, try std.fmt.allocPrint(alloc, "#include \"{s}\"\n", .{target}));
        }
    }

    const kdefs = try iig.kernelDefinitions(alloc, io, &.{
        try std.fs.path.join(alloc, &.{ src_abs, "iokit" }),
        try std.fs.path.join(alloc, &.{ src_abs, "libkern" }),
    });

    var cargs: std.ArrayList([]const u8) = .empty;
    const target_arg = if (zig_exe != null) "--target=wasm64-freestanding" else "--target=wasm64-unknown-unknown";
    try cargs.appendSlice(alloc, &.{
        target_arg,                                            "-ffreestanding",                                               "-fblocks",
        "-DDRIVERKIT_PRIVATE=1",                               "-DPRIVATE_WIFI_ONLY=1",                                        "-DXNU_PLATFORM_MacOSX",
        "-I",                                                  inc,                                                            "-I",
        try std.fs.path.join(alloc, &.{ out_abs, "bsd" }),     "-I",                                                           try std.fs.path.join(alloc, &.{ src_abs, "osfmk" }),
        "-I",                                                  try std.fs.path.join(alloc, &.{ src_abs, "bsd" }),              "-I",
        try std.fs.path.join(alloc, &.{ src_abs, "libkern" }), "-I",                                                           try std.fs.path.join(alloc, &.{ src_abs, "iokit" }),
        "-I",                                                  try std.fs.path.join(alloc, &.{ src_abs, "EXTERNAL_HEADERS" }),
    });

    var jobs: std.ArrayList(iig.Job) = .empty;
    for (try listDir(alloc, io, dk)) |e| {
        if (!e.is_file or !std.mem.endsWith(u8, e.name, ".iig")) continue;
        const stem = e.name[0 .. e.name.len - 4];
        const defn = try std.fs.path.join(alloc, &.{ dk, e.name });
        const header = try std.fs.path.join(alloc, &.{ hdr, try std.fmt.allocPrint(alloc, "{s}.h", .{stem}) });
        const impl = try std.fs.path.join(alloc, &.{ imp, try std.fmt.allocPrint(alloc, "{s}.iig.cpp", .{stem}) });
        try jobs.append(alloc, .{ .defn = defn, .header = header, .impl = impl });
    }

    const ts = try std.fs.path.join(alloc, &.{ src_abs, "iokit", "Tests", "TestServices" });
    if (existsDir(io, ts)) {
        const tso = try std.fs.path.join(alloc, &.{ out_abs, "iokit", "Tests", "TestServices" });
        try Dir.cwd().createDirPath(io, tso);
        for (try listDir(alloc, io, ts)) |e| {
            if (!e.is_file or !std.mem.endsWith(u8, e.name, ".iig")) continue;
            const stem = e.name[0 .. e.name.len - 4];
            const defn = try std.fs.path.join(alloc, &.{ ts, e.name });
            const header = try std.fs.path.join(alloc, &.{ tso, try std.fmt.allocPrint(alloc, "{s}.h", .{stem}) });
            const impl = try std.fs.path.join(alloc, &.{ tso, try std.fmt.allocPrint(alloc, "{s}.iig.cpp", .{stem}) });
            try jobs.append(alloc, .{
                .defn = defn,
                .header = header,
                .impl = impl,
                .guard_expr = "DEVELOPMENT || DEBUG",
            });
        }
    }

    if (jobs.items.len > 0) {
        const max_threads = @min(jobs.items.len, @max(1, std.Thread.getCpuCount() catch 4));
        var next_idx = std.atomic.Value(usize).init(0);
        var failed = std.atomic.Value(bool).init(false);
        const Worker = struct {
            io: Io,
            jobs: []const iig.Job,
            zig_exe: ?[]const u8,
            clangxx: []const u8,
            cargs: []const []const u8,
            kdefs: *const std.StringHashMap(void),
            next_idx: *std.atomic.Value(usize),
            failed: *std.atomic.Value(bool),

            fn run(w: @This()) void {
                var job_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer job_arena.deinit();
                while (!w.failed.load(.monotonic)) {
                    const idx = w.next_idx.fetchAdd(1, .monotonic);
                    if (idx >= w.jobs.len) break;
                    _ = job_arena.reset(.retain_capacity);
                    iig.generate(job_arena.allocator(), w.io, w.jobs[idx], w.zig_exe, w.clangxx, w.cargs, w.kdefs, "DriverKit") catch |err| {
                        std.debug.print("iig job failed ({s}): {t}\n", .{ w.jobs[idx].defn, err });
                        w.failed.store(true, .monotonic);
                        return;
                    };
                }
            }
        };
        if (max_threads <= 1) {
            for (jobs.items) |job| {
                var job_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer job_arena.deinit();
                try iig.generate(job_arena.allocator(), io, job, zig_exe, clangxx, cargs.items, &kdefs, "DriverKit");
            }
        } else {
            var threads_buf: [64]std.Thread = undefined;
            const nthreads = @min(max_threads, threads_buf.len);
            for (0..nthreads) |ti| {
                threads_buf[ti] = try std.Thread.spawn(.{}, Worker.run, .{Worker{
                    .io = io,
                    .jobs = jobs.items,
                    .zig_exe = zig_exe,
                    .clangxx = clangxx,
                    .cargs = cargs.items,
                    .kdefs = &kdefs,
                    .next_idx = &next_idx,
                    .failed = &failed,
                }});
            }
            for (threads_buf[0..nthreads]) |t| t.join();
            if (failed.load(.monotonic)) return error.ClangFailed;
        }
    }
}

pub fn runGen(
    alloc: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    args: []const []const u8,
) !void {
    var src: []const u8 = "vendor/src/xnu";
    var out: []const u8 = "build/ku/gen";
    var config_dir: []const u8 = "build/ku";
    var tags: []const u8 = "tools/xnu/tags";
    var migcom: []const u8 = "build/ku/migcom";
    var zig_exe: ?[]const u8 = null;
    var clang: []const u8 = "clang";
    var clangxx: []const u8 = "clang++";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.startsWith(u8, a, "--")) {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const key = if (eq) |e| a[0..e] else a;
            var val: ?[]const u8 = if (eq) |e| a[e + 1 ..] else null;
            if (val == null and i + 1 < args.len) {
                i += 1;
                val = args[i];
            }
            const v = val orelse return error.MissingValue;
            if (std.mem.eql(u8, key, "--src")) src = v else if (std.mem.eql(u8, key, "--out")) out = v else if (std.mem.eql(u8, key, "--config-dir")) config_dir = v else if (std.mem.eql(u8, key, "--tags")) tags = v else if (std.mem.eql(u8, key, "--migcom")) migcom = v else if (std.mem.eql(u8, key, "--zig")) zig_exe = v else if (std.mem.eql(u8, key, "--clang")) clang = v else if (std.mem.eql(u8, key, "--clangxx")) clangxx = v else return error.UnknownArg;
        } else return error.UnknownArg;
    }
    const src_abs = try absPath(alloc, io, src);
    const out_abs = try absPath(alloc, io, out);
    const config_abs = try absPath(alloc, io, config_dir);
    const migcom_abs = try absPath(alloc, io, migcom);
    const tags_abs = try absPath(alloc, io, tags);
    try Dir.cwd().createDirPath(io, out_abs);
    for ([_][]const u8{ "osfmk", "bsd", "libkern", "iokit", "pexpert", "libsa", "san" }) |c| {
        try Dir.cwd().createDirPath(io, try std.fs.path.join(alloc, &.{ out_abs, c }));
        try Dir.cwd().createDirPath(io, try std.fs.path.join(alloc, &.{ out_abs, "kmig", c }));
    }
    try Dir.cwd().createDirPath(io, try std.fs.path.join(alloc, &.{ out_abs, "export" }));

    const state = try config.load(alloc, io, src_abs, tags_abs);

    try genExports(alloc, io, src_abs, out_abs);
    try genExportsSkywalk(alloc, io, src_abs, out_abs);
    try genMisc(alloc, io, src_abs, out_abs, environ);
    try genSyscalls(alloc, io, src_abs, out_abs);
    try genIoconf(alloc, io, &state, out_abs);
    try genMig(io, src_abs, out_abs, config_abs, zig_exe, clang, migcom_abs, &state);
    try genIig(alloc, io, src_abs, out_abs, zig_exe, clangxx);
}

pub fn runSymbols(alloc: Allocator, io: Io, args: []const []const u8) !void {
    var nm: []const u8 = "llvm-nm";
    var obj: []const u8 = "";
    var out: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.startsWith(u8, a, "--")) {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const key = if (eq) |e| a[0..e] else a;
            var val: ?[]const u8 = if (eq) |e| a[e + 1 ..] else null;
            if (val == null and i + 1 < args.len) {
                i += 1;
                val = args[i];
            }
            const v = val orelse return error.MissingValue;
            if (std.mem.eql(u8, key, "--nm")) nm = v else if (std.mem.eql(u8, key, "--obj")) obj = v else if (std.mem.eql(u8, key, "--out")) out = v else return error.UnknownArg;
        } else return error.UnknownArg;
    }
    if (obj.len == 0) return error.MissingValue;
    const res = try std.process.run(alloc, io, .{ .argv = &.{ nm, "-u", obj } });
    if (!res.term.eql(.success)) {
        std.debug.print("nm failed: {s}\n", .{res.stderr});
        return error.CommandFailed;
    }
    var syms: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMap(void) = .empty;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const tok_start = std.mem.lastIndexOfScalar(u8, trimmed, ' ') orelse continue;
        const sym = std.mem.trim(u8, trimmed[tok_start + 1 ..], " \t");
        if (sym.len == 0) continue;
        const excluded = std.mem.eql(u8, sym, "__dso_handle") or
            std.mem.eql(u8, sym, "__indirect_function_table") or
            std.mem.eql(u8, sym, "__stack_pointer") or
            std.mem.eql(u8, sym, "__data_end") or
            std.mem.eql(u8, sym, "__heap_base") or
            std.mem.eql(u8, sym, "__memory_base") or
            std.mem.eql(u8, sym, "__table_base");
        if (excluded or seen.contains(sym)) continue;
        try seen.put(alloc, sym, {});
        try syms.append(alloc, sym);
    }
    std.sort.pdq([]const u8, syms.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(alloc, "# SPDX-License-Identifier: APSL-2.0\n# Copyright (C) 2026 xnu-wasm contributors\n# Undefined kernel symbols required by vendor/build/xnu-c.o (one per line).\n");
    for (syms.items) |sym| {
        try buf.appendSlice(alloc, sym);
        try buf.append(alloc, '\n');
    }
    if (out.len > 0) {
        try writeFile(alloc, io, out, buf.items);
    } else {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = "/dev/stdout", .data = buf.items });
    }
}

fn cpioHeaderBytes(ino: u32, mode: u32, nlink: u32, mtime: u32, rmaj: u32, rmin: u32, filesize: u32, namesize: u32) [110]u8 {
    const fields = [_]u32{ ino, mode, 0, 0, nlink, mtime, filesize, 0, 0, rmaj, rmin, namesize, 0 };
    const hex = "0123456789abcdef";
    var tmp: [110]u8 = undefined;
    @memcpy(tmp[0..6], "070701");
    for (fields, 0..) |f, fi| {
        var v = f;
        var k: usize = 8;
        while (k > 0) {
            k -= 1;
            tmp[6 + fi * 8 + k] = hex[v & 0xf];
            v >>= 4;
        }
    }
    return tmp;
}

fn pad4(n: u64) u64 {
    return (n + 3) & ~@as(u64, 3);
}

fn cpioEntrySize(name_len: u64, data_len: u64) u64 {
    return pad4(110 + name_len + 1) + pad4(data_len);
}

fn measureDirSize(io: Io, root: []const u8, rel: []const u8) !u64 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var total: u64 = 0;
    const abs = if (rel.len == 0) root else try std.fs.path.join(a, &.{ root, rel });
    if (rel.len > 0) {
        _ = Dir.cwd().statFile(io, abs, .{}) catch return 0;
        total += cpioEntrySize(rel.len, 0);
    }
    const entries = try listDir(a, io, abs);
    var dirs: std.ArrayList([]const u8) = .empty;
    for (entries) |ent| {
        const child_abs = try std.fs.path.join(a, &.{ abs, ent.name });
        const child_rel = if (rel.len == 0) ent.name else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, ent.name });
        if (ent.is_dir) {
            try dirs.append(a, child_rel);
            continue;
        }
        const st = Dir.cwd().statFile(io, child_abs, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .sym_link) {
            var lbuf: [4096]u8 = undefined;
            const n = Dir.cwd().readLink(io, child_abs, &lbuf) catch 0;
            total += cpioEntrySize(child_rel.len, n);
        } else {
            total += cpioEntrySize(child_rel.len, st.size);
        }
    }
    for (dirs.items) |d| total += try measureDirSize(io, root, d);
    return total;
}

const Packer = struct {
    io: Io,
    root: []const u8,
    out_w: *std.Io.Writer,
    read_buf: []u8,
    raw_bytes: u64 = 0,
    ino: u32 = 1,
    epoch: ?i64 = null,

    fn mtimeFromTs(self: *Packer, ts: Io.Timestamp) u32 {
        if (self.epoch) |e| return @truncate(@as(u64, @bitCast(e)));
        const s: i64 = @intCast(@divTrunc(ts.nanoseconds, 1_000_000_000));
        return @truncate(@as(u64, @bitCast(s)));
    }

    fn writeBytes(self: *Packer, bytes: []const u8) !void {
        self.raw_bytes += bytes.len;
        try self.out_w.writeAll(bytes);
    }

    fn writePad4(self: *Packer, unpadded_len: usize) !void {
        const pad = (4 - (unpadded_len % 4)) % 4;
        const zeros = [4]u8{ 0, 0, 0, 0 };
        if (pad > 0) try self.writeBytes(zeros[0..pad]);
    }

    fn putHeader(self: *Packer, name: []const u8, mode: u32, filesize: u32, mtime: u32, rmaj: u32, rmin: u32, nlink: u32) !void {
        const hdr = cpioHeaderBytes(self.ino, mode, nlink, mtime, rmaj, rmin, filesize, @intCast(name.len + 1));
        self.ino += 1;
        try self.writeBytes(&hdr);
        try self.writeBytes(name);
        try self.writeBytes(&.{0});
        try self.writePad4(110 + name.len + 1);
    }

    fn put(self: *Packer, name: []const u8, mode: u32, data: []const u8, mtime: u32, rmaj: u32, rmin: u32, nlink: u32) !void {
        try self.putHeader(name, mode, @intCast(data.len), mtime, rmaj, rmin, nlink);
        try self.writeBytes(data);
        try self.writePad4(data.len);
    }

    fn putFile(self: *Packer, name: []const u8, mode: u32, path: []const u8, st: Io.File.Stat, mtime: u32) !void {
        var f = Dir.cwd().openFile(self.io, path, .{}) catch {
            try self.put(name, mode, "", mtime, 0, 0, 1);
            return;
        };
        defer f.close(self.io);
        try self.putHeader(name, mode, @intCast(st.size), mtime, 0, 0, 1);
        const rbuf = self.read_buf;
        var offset: u64 = 0;
        while (offset < st.size) {
            const want: usize = @intCast(@min(@as(u64, rbuf.len), st.size - offset));
            const n = try f.readPositionalAll(self.io, rbuf[0..want], offset);
            if (n == 0) break;
            try self.writeBytes(rbuf[0..n]);
            offset += n;
        }
        try self.writePad4(@intCast(offset));
    }

    fn finish(self: *Packer) !void {
        try self.out_w.flush();
    }

    fn walkDir(self: *Packer, rel: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const abs = if (rel.len == 0) self.root else try std.fs.path.join(a, &.{ self.root, rel });
        if (rel.len > 0) {
            const st = Dir.cwd().statFile(self.io, abs, .{}) catch return;
            var mode: u32 = @intCast(st.permissions.toMode() & 0o7777);
            mode |= 0o040000;
            try self.put(rel, mode, "", self.mtimeFromTs(st.mtime), 0, 0, 2);
        }
        const entries = try listDir(a, self.io, abs);
        // Files and symlinks first (sorted), then real directories recursively.
        var dirs: std.ArrayList([]const u8) = .empty;
        for (entries) |ent| {
            const child_abs = try std.fs.path.join(a, &.{ abs, ent.name });
            const child_rel = if (rel.len == 0) ent.name else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, ent.name });
            if (ent.is_dir) {
                try dirs.append(a, child_rel);
                continue;
            }
            const st = Dir.cwd().statFile(self.io, child_abs, .{ .follow_symlinks = false }) catch continue;
            const mtime = self.mtimeFromTs(st.mtime);
            if (st.kind == .sym_link) {
                var lbuf: [4096]u8 = undefined;
                const n = Dir.cwd().readLink(self.io, child_abs, &lbuf) catch 0;
                var mode: u32 = @intCast(st.permissions.toMode() & 0o7777);
                mode |= 0o120000;
                try self.put(child_rel, mode, lbuf[0..n], mtime, 0, 0, 1);
            } else {
                var mode: u32 = @intCast(st.permissions.toMode() & 0o7777);
                mode |= 0o100000;
                try self.putFile(child_rel, mode, child_abs, st, mtime);
            }
        }
        for (dirs.items) |d| try self.walkDir(d);
    }
};

fn parseOctal(s: []const u8) !u32 {
    return std.fmt.parseInt(u32, s, 8);
}

// machoInstallName returns the dylib's LC_ID_DYLIB path (e.g.
// "/usr/lib/system/libsystem_c.dylib") so the initrd mirrors the paths that
// LC_LOAD_DYLIB commands in other images refer to.
fn machoInstallName(data: []const u8) ?[]const u8 {
    if (data.len < 32) return null;
    if (std.mem.readInt(u32, data[0..4], .little) != 0xfeedfacf) return null;
    const ncmds = std.mem.readInt(u32, data[16..20], .little);
    var off: usize = 32;
    var i: u32 = 0;
    while (i < ncmds and off + 8 <= data.len) : (i += 1) {
        const cmd = std.mem.readInt(u32, data[off..][0..4], .little);
        const size = std.mem.readInt(u32, data[off + 4 ..][0..4], .little);
        if (size < 8 or off + size > data.len) return null;
        if (cmd == 0xd) { // LC_ID_DYLIB
            const name_off = std.mem.readInt(u32, data[off + 8 ..][0..4], .little);
            if (name_off < size) {
                const s = data[off + name_off .. off + size];
                if (std.mem.indexOfScalar(u8, s, 0)) |z| return s[0..z];
            }
            return null;
        }
        off += size;
    }
    return null;
}

fn runInitrd(alloc: Allocator, io: Io, environ: *const std.process.Environ.Map, args: []const []const u8) !void {
    var stage: []const u8 = "vendor/build/rootfs-stage";
    var out: []const u8 = "vendor/build/rootfs.cpio.zst";
    var init_path: []const u8 = "vendor/build/init.macho";
    var zsh_path: []const u8 = environ.get("XNU_ZSH_BIN") orelse "vendor/build/zsh.macho";
    var dyn_path: []const u8 = "vendor/build/dyn_test.macho";
    var test_launchd: []const u8 = environ.get("XNU_TEST_LAUNCHD") orelse "";
    var dsc_dir: []const u8 = environ.get("XNU_DSC_DIR") orelse "";
    var cache_path: []const u8 = environ.get("XNU_DSC_CACHE") orelse "";
    var dyld_path: []const u8 = environ.get("XNU_DYLD_BIN") orelse "";
    var coreutils_dir: []const u8 = environ.get("XNU_COREUTILS_DIR") orelse "";
    var zstd_level: i32 = if (environ.get("XNU_ZSTD_LEVEL")) |s| std.fmt.parseInt(i32, s, 10) catch 19 else 19;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.startsWith(u8, a, "--")) {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const key = if (eq) |e| a[0..e] else a;
            var val: ?[]const u8 = if (eq) |e| a[e + 1 ..] else null;
            if (val == null and i + 1 < args.len) {
                i += 1;
                val = args[i];
            }
            const v = val orelse return error.MissingValue;
            if (std.mem.eql(u8, key, "--stage")) stage = v else if (std.mem.eql(u8, key, "--out")) out = v else if (std.mem.eql(u8, key, "--init")) init_path = v else if (std.mem.eql(u8, key, "--zsh")) zsh_path = v else if (std.mem.eql(u8, key, "--dyn-test")) dyn_path = v else if (std.mem.eql(u8, key, "--test-launchd")) test_launchd = v else if (std.mem.eql(u8, key, "--dsc-dir")) dsc_dir = v else if (std.mem.eql(u8, key, "--dsc-cache")) cache_path = v else if (std.mem.eql(u8, key, "--dyld")) dyld_path = v else if (std.mem.eql(u8, key, "--coreutils-dir")) coreutils_dir = v else if (std.mem.eql(u8, key, "--zstd-level")) zstd_level = try std.fmt.parseInt(i32, v, 10) else return error.UnknownArg;
        } else return error.UnknownArg;
    }
    const stage_abs = try absPath(alloc, io, stage);
    const out_abs = try absPath(alloc, io, out);
    Dir.cwd().deleteTree(io, stage_abs) catch {};
    const dirs = [_][]const u8{ "bin", "dev", "etc", "root", "sbin", "tmp", "usr/bin", "usr/lib", "usr/sbin", "var", "usr/lib/system" };
    for (dirs) |d| {
        const p = try std.fs.path.join(alloc, &.{ stage_abs, d });
        try Dir.cwd().createDirPath(io, p);
        var mode: u32 = 0o755;
        if (std.mem.eql(u8, d, "tmp")) mode = 0o1777;
        Dir.cwd().setFilePermissions(io, p, .fromMode(@intCast(mode)), .{}) catch {};
    }
    const copyFileMode = struct {
        fn copy(alloc2: Allocator, io2: Io, src: []const u8, dst: []const u8, mode: u32) !void {
            const data = try Dir.cwd().readFileAlloc(io2, src, alloc2, .unlimited);
            defer alloc2.free(data);
            try writeFile(alloc2, io2, dst, data);
            Dir.cwd().setFilePermissions(io2, dst, .fromMode(@intCast(mode)), .{}) catch {};
        }
    }.copy;
    const launchd = try std.fs.path.join(alloc, &.{ stage_abs, "sbin", "launchd" });
    try copyFileMode(alloc, io, init_path, launchd, 0o755);
    const zsh_dst = try std.fs.path.join(alloc, &.{ stage_abs, "bin", "zsh" });
    try copyFileMode(alloc, io, zsh_path, zsh_dst, 0o755);
    if (std.mem.eql(u8, test_launchd, "dyn_test")) {
        try copyFileMode(alloc, io, dyn_path, launchd, 0o755);
    }
    if (dsc_dir.len > 0 and cache_path.len == 0) {
        for (try listDir(alloc, io, dsc_dir)) |e| {
            if (!e.is_file or !std.mem.endsWith(u8, e.name, ".dylib")) continue;
            const src = try std.fs.path.join(alloc, &.{ dsc_dir, e.name });
            const fdata = Dir.cwd().readFileAlloc(io, src, alloc, .unlimited) catch continue;
            defer alloc.free(fdata);
            const rel: []const u8 = blk: {
                if (machoInstallName(fdata)) |idpath| {
                    if (idpath.len > 1 and idpath[0] == '/') break :blk idpath[1..];
                }
                const lib = std.mem.eql(u8, e.name, "libSystem.B.dylib") or std.mem.eql(u8, e.name, "libobjc.A.dylib");
                break :blk if (lib)
                    try std.fmt.allocPrint(alloc, "usr/lib/{s}", .{e.name})
                else
                    try std.fmt.allocPrint(alloc, "usr/lib/system/{s}", .{e.name});
            };
            const dst = try std.fs.path.join(alloc, &.{ stage_abs, rel });
            if (std.fs.path.dirname(dst)) |d| Dir.cwd().createDirPath(io, d) catch {};
            try writeFile(alloc, io, dst, fdata);
            Dir.cwd().setFilePermissions(io, dst, .fromMode(0o755), .{}) catch {};
        }
        for ([_][]const u8{ "gotpages.bin", "stubs.bin" }) |blob| {
            const src_blob = try std.fs.path.join(alloc, &.{ dsc_dir, blob });
            if (Dir.cwd().readFileAlloc(io, src_blob, alloc, .unlimited)) |gdata| {
                defer alloc.free(gdata);
                const dst_blob = try std.fs.path.join(alloc, &.{ stage_abs, "usr", "lib", blob });
                try writeFile(alloc, io, dst_blob, gdata);
                Dir.cwd().setFilePermissions(io, dst_blob, .fromMode(0o644), .{}) catch {};
            } else |_| {}
        }
    }
    if (dyld_path.len > 0) {
        const dyld_dst = try std.fs.path.join(alloc, &.{ stage_abs, "usr", "lib", "dyld" });
        try copyFileMode(alloc, io, dyld_path, dyld_dst, 0o755);
    }
    if (cache_path.len > 0) {
        const cache_dst = try std.fs.path.join(alloc, &.{ stage_abs, "System", "Library", "Caches", "com.apple.dyld", "dyld_shared_cache_arm64e" });
        if (std.fs.path.dirname(cache_dst)) |d| try Dir.cwd().createDirPath(io, d);
        try copyFileMode(alloc, io, cache_path, cache_dst, 0o644);
    }
    if (coreutils_dir.len > 0) {
        const usr_bin = try std.fs.path.join(alloc, &.{ stage_abs, "usr", "bin" });
        try Dir.cwd().createDirPath(io, usr_bin);
        for (try listDir(alloc, io, coreutils_dir)) |e| {
            const src = try std.fs.path.join(alloc, &.{ coreutils_dir, e.name });
            const dst = try std.fs.path.join(alloc, &.{ usr_bin, e.name });
            const st = Dir.cwd().statFile(io, src, .{ .follow_symlinks = false }) catch continue;
            if (st.kind == .sym_link) {
                var lbuf: [4096]u8 = undefined;
                const n = Dir.cwd().readLink(io, src, &lbuf) catch continue;
                Dir.cwd().symLink(io, lbuf[0..n], dst, .{}) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
            } else if (st.kind == .file) {
                try copyFileMode(alloc, io, src, dst, 0o755);
            }
        }
    }
    const sh_link = try std.fs.path.join(alloc, &.{ stage_abs, "bin", "sh" });
    Dir.cwd().symLink(io, "zsh", sh_link, .{}) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    try writeFile(alloc, io, try std.fs.path.join(alloc, &.{ stage_abs, "etc", "passwd" }), "root:x:0:0:root:/root:/bin/zsh\n");
    try writeFile(alloc, io, try std.fs.path.join(alloc, &.{ stage_abs, "etc", "group" }), "wheel:x:0:root\n");
    try writeFile(alloc, io, try std.fs.path.join(alloc, &.{ stage_abs, "etc", "passwd.bak" }), "root::0:0:root:/root:/bin/zsh\n");
    for ([_][]const u8{ "passwd", "group", "passwd.bak" }) |f| {
        if (std.fs.path.join(alloc, &.{ stage_abs, "etc", f })) |p| {
            Dir.cwd().setFilePermissions(io, p, .fromMode(0o644), .{}) catch {};
        } else |_| {}
    }

    const devs = [_]struct { name: []const u8, kind: u8, maj: u32, min: u32, mode: u32 }{
        .{ .name = "dev/console", .kind = 'c', .maj = 0, .min = 0, .mode = 0o600 },
        .{ .name = "dev/tty", .kind = 'c', .maj = 0, .min = 0, .mode = 0o666 },
        .{ .name = "dev/null", .kind = 'c', .maj = 3, .min = 2, .mode = 0o666 },
    };
    var pledged_size = try measureDirSize(io, stage_abs, "");
    for (devs) |d| pledged_size += cpioEntrySize(d.name.len, 0);
    pledged_size += cpioEntrySize("TRAILER!!!".len, 0);

    if (std.fs.path.dirname(out_abs)) |d| {
        if (d.len > 0) try Dir.cwd().createDirPath(io, d);
    }
    const level_arg = try std.fmt.allocPrint(alloc, "-{d}", .{zstd_level});
    const size_arg = try std.fmt.allocPrint(alloc, "--stream-size={d}", .{pledged_size});
    var zstd_argv: std.ArrayList([]const u8) = .empty;
    defer zstd_argv.deinit(alloc);
    try zstd_argv.append(alloc, "zstd");
    if (zstd_level >= 20) try zstd_argv.append(alloc, "--ultra");
    try zstd_argv.appendSlice(alloc, &.{ level_arg, "--threads=0", size_arg, "-f", "-q", "-o", out_abs });
    var child = try std.process.spawn(io, .{
        .argv = zstd_argv.items,
        .stdin = .pipe,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    defer child.kill(io);
    const stdin_file = child.stdin.?;
    var wbuf: [256 * 1024]u8 = undefined;
    var out_fw = stdin_file.writerStreaming(io, &wbuf);
    const read_buf = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(read_buf);

    var packer = Packer{
        .io = io,
        .root = stage_abs,
        .out_w = &out_fw.interface,
        .read_buf = read_buf,
    };
    if (environ.get("SOURCE_DATE_EPOCH")) |s| {
        packer.epoch = std.fmt.parseInt(i64, s, 10) catch null;
    }
    try packer.walkDir("");
    for (devs) |d| {
        const type_bits: u32 = if (d.kind == 'c') 0o020000 else 0o060000;
        try packer.put(d.name, type_bits | d.mode, "", 0, d.maj, d.min, 1);
    }
    try packer.put("TRAILER!!!", 0, "", 0, 0, 0, 1);
    try packer.finish();
    stdin_file.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    if (!term.eql(.success)) return error.ZstdFailed;

    const st = try Dir.cwd().statFile(io, out_abs, .{});
    std.debug.print("{s}: {d} entries, {d} KiB cpio, {d} KiB zstd (level {d})\n", .{ out, packer.ino - 1, packer.raw_bytes >> 10, st.size >> 10, zstd_level });
}

pub fn main(init: std.process.Init) !u8 {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = try std.process.Args.toSlice(init.minimal.args, alloc);
    if (args.len < 2) {
        std.debug.print("usage: xnu-gen gen [options]\n", .{});
        return 2;
    }
    if (std.mem.eql(u8, args[1], "gen")) {
        runGen(alloc, io, init.environ_map, args[2..]) catch |err| {
            std.debug.print("xnu-gen: {t}\n", .{err});
            return 1;
        };
        return 0;
    }
    if (std.mem.eql(u8, args[1], "symbols")) {
        runSymbols(alloc, io, args[2..]) catch |err| {
            std.debug.print("xnu-gen: {t}\n", .{err});
            return 1;
        };
        return 0;
    }
    if (std.mem.eql(u8, args[1], "initrd")) {
        runInitrd(std.heap.smp_allocator, io, init.environ_map, args[2..]) catch |err| {
            std.debug.print("xnu-gen: {t}\n", .{err});
            return 1;
        };
        return 0;
    }
    std.debug.print("xnu-gen: unknown subcommand {s}\n", .{args[1]});
    return 2;
}
