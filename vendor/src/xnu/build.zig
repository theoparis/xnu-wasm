// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Native Zig build for real XNU sources:
//!   - the curated C subset linked into xnu-wasm (wasm64/wasm32 objects)
//!   - host migcom built from the vendored bootstrap_cmds sources
//!   - generated MIG/IIG/syscall sources and the full wasm64 XNU link
//!
//! Build all steps from the repository root with `zig build xnu`.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("build/config.zig");

const Allocator = std.mem.Allocator;
const LazyPath = std.Build.LazyPath;
const Compile = std.Build.Step.Compile;

/// Path prefixes relative to the Zig build root. The defaults are for the
/// repository's top-level build.zig; the standalone vendor build sets
/// repo_prefix="../../.." and xnu_prefix=".".
pub const Options = struct {
    repo_prefix: []const u8 = "",
    xnu_prefix: []const u8 = "vendor/src/xnu",
};

pub fn wasmTarget(b: *std.Build, arch: std.Target.Cpu.Arch) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = arch,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .sign_ext, .nontrapping_fptoint, .mutable_globals }),
    });
}

const Paths = struct {
    opts: Options,
    b: *std.Build,

    fn join(self: Paths, prefix: []const u8, sub: []const u8) []const u8 {
        if (prefix.len == 0) return sub;
        if (sub.len == 0) return prefix;
        if (std.mem.eql(u8, prefix, ".")) return self.b.fmt("./{s}", .{sub});
        return self.b.fmt("{s}/{s}", .{ prefix, sub });
    }
    fn xnu(self: Paths, sub: []const u8) []const u8 {
        return self.join(self.opts.xnu_prefix, sub);
    }
    fn repo(self: Paths, sub: []const u8) []const u8 {
        return self.join(self.opts.repo_prefix, sub);
    }
    fn configRoot(self: Paths) []const u8 {
        return self.repo("build/ku");
    }
};

fn exists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}

fn addString(alloc: Allocator, list: *std.ArrayList([]const u8), s: []const u8) !void {
    try list.append(alloc, s);
}

const curated_sources = [_][]const u8{
    "libkern/OSKextVersion.c",
    "libkern/mkext.c",
    "libkern/stack_protector.c",
    "bsd/libkern/bcd.c",
    "bsd/libkern/crc32.c",
    "bsd/libkern/memchr.c",
    "bsd/libkern/random.c",
    "bsd/libkern/scanc.c",
    "bsd/libkern/strsep.c",
    "bsd/libkern/url_encode.c",
    "osfmk/kern/build_config.c",
    "osfmk/kern/compact_id.c",
    "osfmk/kern/counter_common.c",
    "osfmk/kern/ext_paniclog.c",
    "osfmk/kern/kpc_common.c",
    "osfmk/kern/memset_s.c",
    "osfmk/kern/mpsc_ring.c",
    "osfmk/kern/remote_time.c",
    "osfmk/kern/sched_common.c",
    "osfmk/kern/timer.c",
    "bsd/kern/hvg_sysctl.c",
    "bsd/kern/kern_clock.c",
    "bsd/kern/kern_cpc.c",
    "bsd/kern/kern_ecc.c",
    "bsd/kern/kern_malloc.c",
    "bsd/kern/kern_persona.c",
    "bsd/kern/kern_physio.c",
    "bsd/kern/kern_priv.c",
    "bsd/kern/lockdown_mode.c",
    "bsd/kern/mach_fat.c",
    "bsd/kern/policy_check.c",
    "bsd/kern/qsort.c",
    "bsd/kern/subr_log_stream.c",
    "bsd/kern/sysv_ipc.c",
    "bsd/kern/tty_conf.c",
    "bsd/kern/tty_subr.c",
    "osfmk/vm/lz4.c",
};

pub const Curated = struct {
    obj64: LazyPath,
    obj32: LazyPath,
};

const curated_common_flags = [_][]const u8{
    "-std=gnu11",
    "-ffreestanding",
    "-fblocks",
    "-O2",
    "-Wno-visibility",
    "-Wno-invalid-noreturn",
    "-DAPPLE",
    "-DKERNEL",
    "-DKERNEL_PRIVATE",
    "-DXNU_KERNEL_PRIVATE",
    "-DPRIVATE",
    "-D__MACHO__=1",
    "-D__arm64__=1",
    "-D__ARM64_ARCH_8__",
    "-D__arm64e__=0",
    "-DARM64_BOARD_CONFIG_VMAPPLE=1",
    "-DSOC_IS_VIRTUALIZED=1",
    "-D__APPLE_API_PRIVATE",
    "-DXNU_PLATFORM_iPHONEOS",
    "-DXNU_WASM=1",
};

fn addCuratedLib(b: *std.Build, p: Paths, arch: std.Target.Cpu.Arch, obj_basename: []const u8) LazyPath {
    const target = wasmTarget(b, arch);
    const shim = p.repo("kernel/arch/wasm/shim");
    const prelude = p.repo("kernel/arch/wasm/shim/xnu_wasm_prelude.h");
    const alloc = b.allocator;

    var objects: std.ArrayList(LazyPath) = .empty;
    for (curated_sources, 0..) |src, idx| {
        const mod = b.createModule(.{
            .target = target,
            .optimize = .ReleaseFast,
            .single_threaded = true,
            .stack_protector = false,
            .strip = true,
        });
        mod.addIncludePath(b.path(shim));
        mod.addIncludePath(b.path(p.xnu("")));
        mod.addIncludePath(b.path(p.xnu("EXTERNAL_HEADERS")));
        mod.addIncludePath(b.path(p.xnu("osfmk")));
        mod.addIncludePath(b.path(p.xnu("bsd")));
        mod.addIncludePath(b.path(p.xnu("iokit")));
        mod.addIncludePath(b.path(p.xnu("libkern")));
        mod.addIncludePath(b.path(p.xnu("osfmk/machine")));
        mod.addIncludePath(b.path(p.xnu("pexpert")));
        mod.addIncludePath(b.path(p.xnu("config")));
        mod.addIncludePath(b.path(p.xnu("san/coverage")));

        var flags: std.ArrayList([]const u8) = .empty;
        flags.appendSlice(alloc, &curated_common_flags) catch @panic("OOM");
        if (arch == .wasm32) {
            addString(alloc, &flags, "-D__LP64__=1") catch @panic("OOM");
            addString(alloc, &flags, "-D__AARCH64_STP__=1") catch @panic("OOM");
        }
        addString(alloc, &flags, "-include") catch @panic("OOM");
        addString(alloc, &flags, prelude) catch @panic("OOM");

        mod.addCSourceFile(.{
            .file = b.path(p.xnu(src)),
            .flags = flags.items,
        });
        const obj = b.addObject(.{
            .name = b.fmt("{s}-{d}", .{ obj_basename, idx }),
            .root_module = mod,
        });
        objects.append(alloc, obj.getEmittedBin()) catch @panic("OOM");
    }

    const link = b.addSystemCommand(&.{ "wasm-ld", "-flavor", "wasm", "-r", if (arch == .wasm64) "-mwasm64" else "-mwasm32" });
    link.addArg("-o");
    const out = link.addOutputFileArg(obj_basename);
    for (objects.items) |o| link.addFileArg(o);
    return out;
}

/// Build the curated XNU C sources into relocatable wasm objects.
pub fn addCurated(b: *std.Build, opts: Options) Curated {
    const p = Paths{ .opts = opts, .b = b };
    return .{
        .obj64 = addCuratedLib(b, p, .wasm64, "xnu-c.o"),
        .obj32 = addCuratedLib(b, p, .wasm32, "xnu-c32.o"),
    };
}

fn addMigcom(b: *std.Build, p: Paths) *Compile {
    const alloc = b.allocator;
    const mig_dir = p.repo("vendor/src/bootstrap_cmds/migcom.tproj");
    const compat_dir = p.repo("tools/xnu/mig-linux");
    const parser_y = b.path(b.fmt("{s}/parser.y", .{mig_dir}));
    const lexxer_l = b.path(b.fmt("{s}/lexxer.l", .{mig_dir}));

    const bison = b.addSystemCommand(&.{ "bison", "-y", "-d" });
    const ytab_c = bison.addOutputFileArg2("y.tab.c", .{ .prefix = "-o" });
    const ytab_h = bison.addOutputFileArg2("y.tab.h", .{ .prefix = "--defines=" });
    bison.addFileArg(parser_y);

    const flex = b.addSystemCommand(&.{"flex"});
    const lexxer_c = flex.addOutputFileArg2("lexxer.c", .{ .prefix = "--outfile=" });
    flex.addFileArg(lexxer_l);

    var flags: std.ArrayList([]const u8) = .empty;
    addString(alloc, &flags, "-O1") catch @panic("OOM");
    addString(alloc, &flags, "-w") catch @panic("OOM");
    addString(alloc, &flags, "-D_DEFAULT_SOURCE") catch @panic("OOM");
    addString(alloc, &flags, "-include") catch @panic("OOM");
    addString(alloc, &flags, b.fmt("{s}/compat.h", .{compat_dir})) catch @panic("OOM");
    addString(alloc, &flags, "-DMIG_VERSION=\"migcom (bootstrap_cmds)\"") catch @panic("OOM");
    if (builtin.os.tag == .linux and builtin.cpu.arch == .aarch64) {
        addString(alloc, &flags, "-D__arm64__") catch @panic("OOM");
    }

    const mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .ReleaseFast,
        .link_libc = true,
        .single_threaded = true,
    });
    mod.addIncludePath(b.path(mig_dir));
    mod.addIncludePath(b.path(compat_dir));
    mod.addIncludePath(ytab_h.dirname());
    mod.addAfterIncludePath(b.path(p.xnu("osfmk")));
    mod.addAfterIncludePath(b.path(p.xnu("EXTERNAL_HEADERS")));
    mod.addAfterIncludePath(b.path(p.xnu("bsd")));
    mod.addAfterIncludePath(b.path(p.xnu("libkern")));

    const sources = [_][]const u8{
        "error.c",     "global.c", "header.c", "mig.c",  "routine.c", "server.c",
        "statement.c", "string.c", "type.c",   "user.c", "utils.c",
    };
    mod.addCSourceFiles(.{
        .root = b.path(mig_dir),
        .files = &sources,
        .flags = flags.items,
    });
    mod.addCSourceFile(.{ .file = ytab_c, .flags = flags.items });
    mod.addCSourceFile(.{ .file = lexxer_c, .flags = flags.items });

    return b.addExecutable(.{
        .name = "migcom",
        .root_module = mod,
    });
}

fn addGenTool(b: *std.Build, p: Paths) *Compile {
    const mod = b.createModule(.{
        .root_source_file = b.path(p.xnu("build/gen.zig")),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
    });
    mod.addImport("zstd", b.dependency("zstd", .{ .optimize = .ReleaseFast }).module("zstd"));
    return b.addExecutable(.{
        .name = "xnu-gen",
        .root_module = mod,
    });
}

fn sourceLazy(b: *std.Build, p: Paths, gen_dir: LazyPath, src: []const u8) LazyPath {
    if (std.mem.startsWith(u8, src, "libpthread/")) {
        const rest = src["libpthread/".len..];
        return b.path(b.fmt("{s}/{s}", .{ p.repo("tools/xnu/libpthread"), rest }));
    }
    const src_file = p.xnu(src);
    if (exists(b, src_file)) return b.path(src_file);
    if (std.mem.startsWith(u8, src, "osfmk/")) {
        return gen_dir.path(b, b.fmt("kmig/{s}", .{src}));
    }
    if (std.mem.startsWith(u8, src, "iokit/") or std.mem.startsWith(u8, src, "bsd/") or std.mem.startsWith(u8, src, "libkern/")) {
        return gen_dir.path(b, src);
    }
    return b.path(src_file);
}

fn addComponentIncludes(
    b: *std.Build,
    p: Paths,
    mod: *std.Build.Module,
    gen_dir: LazyPath,
    config_root: []const u8,
    inc_comp: []const u8,
) void {
    mod.addIncludePath(b.path(b.fmt("{s}/{s}", .{ config_root, inc_comp })));
    mod.addIncludePath(gen_dir.path(b, b.fmt("kmig/{s}", .{inc_comp})));
    mod.addIncludePath(gen_dir.path(b, inc_comp));
    mod.addIncludePath(b.path(p.xnu(inc_comp)));
    for ([_][]const u8{ "osfmk", "bsd", "libkern", "iokit", "pexpert", "libsa", "san" }) |c| {
        mod.addIncludePath(gen_dir.path(b, c));
        mod.addIncludePath(b.path(p.xnu(c)));
    }
    mod.addIncludePath(gen_dir.path(b, "export"));
    mod.addIncludePath(b.path(p.xnu("osfmk/wasm/sdk")));
    mod.addIncludePath(b.path(p.xnu("osfmk/libsa")));
    mod.addIncludePath(b.path(p.xnu("EXTERNAL_HEADERS")));
    mod.addIncludePath(b.path(p.xnu("")));
}

fn buildCompFlags(
    alloc: Allocator,
    p: Paths,
    state: *const config.State,
    config_root: []const u8,
    comp_name: []const u8,
) ![]const []const u8 {
    var base: std.ArrayList([]const u8) = .empty;
    const is_pthread = std.mem.eql(u8, comp_name, "pthread");
    if (is_pthread) {
        for (config.common_flags) |f| {
            if (!std.mem.eql(u8, f, "-DXNU_KERNEL_PRIVATE")) try base.append(alloc, f);
        }
        try base.appendSlice(alloc, &config.pthread_extra_flags);
        try base.appendSlice(alloc, try config.optionDefines(alloc, state));
    } else {
        try base.appendSlice(alloc, &config.common_flags);
        try base.appendSlice(alloc, try config.optionDefines(alloc, state));
        try base.appendSlice(alloc, config.compFlags(comp_name));
    }
    const meta_comp = if (is_pthread) "bsd" else comp_name;
    try base.appendSlice(alloc, &.{
        "-include", p.xnu("osfmk/wasm/wasm_platform.h"),
        "-include", try std.fmt.allocPrint(alloc, "{s}/{s}/meta_features.h", .{ config_root, meta_comp }),
    });
    return base.items;
}

fn addComponentLibrary(
    b: *std.Build,
    p: Paths,
    state: *const config.State,
    gen_dir: LazyPath,
    config_root: []const u8,
    comp: *const config.Comp,
    target: std.Build.ResolvedTarget,
) ?*Compile {
    const alloc = b.allocator;
    const is_pthread = std.mem.eql(u8, comp.name, "pthread");
    if (is_pthread and !exists(b, p.repo("tools/xnu/libpthread/kern"))) return null;

    var seen: std.StringHashMap(void) = .empty;
    var sources: std.ArrayList([]const u8) = .empty;
    for (comp.sources.items) |s| {
        if (std.mem.endsWith(u8, s, ".s")) continue;
        if (seen.contains(s)) continue;
        seen.put(alloc, s, {}) catch @panic("OOM");
        sources.append(alloc, s) catch @panic("OOM");
    }
    if (sources.items.len == 0) return null;

    const mod = b.createModule(.{
        .target = target,
        .optimize = .ReleaseFast,
        .strip = true,
        .single_threaded = true,
        .stack_protector = false,
    });
    if (is_pthread) {
        mod.addIncludePath(b.path(p.repo("tools/xnu/libpthread")));
        mod.addIncludePath(b.path(p.repo("tools/xnu/libpthread/private")));
        mod.addIncludePath(b.path(p.repo("tools/xnu/libpthread/include")));
    }
    addComponentIncludes(b, p, mod, gen_dir, config_root, if (is_pthread) "bsd" else comp.name);

    const base_flags = buildCompFlags(alloc, p, state, config_root, comp.name) catch @panic("OOM");
    for (sources.items) |src| {
        var flags: std.ArrayList([]const u8) = .empty;
        flags.appendSlice(alloc, base_flags) catch @panic("OOM");
        if (std.mem.endsWith(u8, src, ".cpp")) {
            flags.appendSlice(alloc, &config.cxx_flags) catch @panic("OOM");
        }
        flags.appendSlice(alloc, config.fileFlags(alloc, src, p.xnu("")) catch @panic("OOM")) catch @panic("OOM");

        var final_flags: []const []const u8 = flags.items;
        if (std.mem.endsWith(u8, src, ".S")) {
            var filtered: std.ArrayList([]const u8) = .empty;
            for (flags.items) |f| {
                if (std.mem.startsWith(u8, f, "-W") or std.mem.startsWith(u8, f, "-f") or std.mem.startsWith(u8, f, "-std")) continue;
                filtered.append(alloc, f) catch @panic("OOM");
            }
            final_flags = filtered.items;
        }
        mod.addCSourceFile(.{
            .file = sourceLazy(b, p, gen_dir, src),
            .flags = final_flags,
        });
    }
    return b.addLibrary(.{
        .name = b.fmt("xnu_{s}", .{comp.name}),
        .linkage = .static,
        .root_module = mod,
    });
}

pub const Full = struct {
    wasm: LazyPath,
    gen_step: *std.Build.Step,
    tool_exe: *Compile,
};

pub fn addFull(b: *std.Build, opts: Options) Full {
    const p = Paths{ .opts = opts, .b = b };
    const io = b.graph.io;
    const alloc = b.allocator;
    const config_root = p.configRoot();
    const src_dir = p.xnu("");
    const tags = p.repo("tools/xnu/tags");

    var state = config.load(alloc, io, src_dir, tags) catch |err| {
        std.debug.print("xnu: config failed: {t}\n", .{err});
        @panic("xnu config failed");
    };
    config.writeHeaders(alloc, io, &state, config_root) catch |err| {
        std.debug.print("xnu: writing config headers failed: {t}\n", .{err});
        @panic("xnu config write failed");
    };

    const migcom = addMigcom(b, p);
    const tool = addGenTool(b, p);

    const gen_run = b.addRunArtifact(tool);
    gen_run.addArgs(&.{ "gen", "--src" });
    gen_run.addDirectoryArg2(b.path(src_dir), .{ .make_absolute = true });
    gen_run.addArg("--out");
    const gen_dir = gen_run.addOutputDirectoryArg("gen");
    gen_run.addArgs(&.{"--config-dir"});
    gen_run.addArg(config_root);
    gen_run.addArgs(&.{"--tags"});
    gen_run.addFileArg2(b.path(tags), .{ .make_absolute = true });
    gen_run.addArgs(&.{"--migcom"});
    gen_run.addFileArg(migcom.getEmittedBin());
    gen_run.addArgs(&.{ "--zig", b.graph.zig_exe });
    for (state.comps.items) |comp| {
        if (std.mem.eql(u8, comp.name, "pthread")) continue;
        gen_run.addFileInput(b.path(b.fmt("{s}/{s}/meta_features.h", .{ config_root, comp.name })));
    }

    const target = wasmTarget(b, .wasm64);
    var libs: std.ArrayList(LazyPath) = .empty;
    for (state.comps.items) |*comp| {
        if (addComponentLibrary(b, p, &state, gen_dir, config_root, comp, target)) |lib| {
            libs.append(alloc, lib.getEmittedBin()) catch @panic("OOM");
        }
    }

    const bridge = b.addObject(.{
        .name = "xnu_bridge",
        .root_module = b.createModule(.{
            .root_source_file = b.path(p.repo("src/kw_emu.zig")),
            .target = target,
            .optimize = .ReleaseFast,
            .strip = true,
        }),
    });

    const zstd_dec = b.addObject(.{
        .name = "xnu_zstd_dec",
        .root_module = b.createModule(.{
            .root_source_file = b.path(p.repo("src/zstd_dec.zig")),
            .target = target,
            .optimize = .ReleaseFast,
            .strip = true,
        }),
    });

    const link = b.addSystemCommand(&.{
        "wasm-ld",    "-m",            "wasm64", "--import-memory",  "--allow-undefined",
        "--no-entry", "--stack-first", "-z",     "stack-size=65536", "--error-limit=0",
    });
    for ([_][]const u8{ "_start", "ret_from_fork", "wasm_host_irqs", "__heap_base", "_end", "version", "doprnt_hide_pointers", "kw_dbg_icount", "kw_dbg_pc", "kw_dbg_sample", "kw_dbg_buf" }) |e| {
        link.addArg(b.fmt("--export-if-defined={s}", .{e}));
    }
    link.addArg("--whole-archive");
    for (libs.items) |lib| link.addFileArg(lib);
    link.addArg("--no-whole-archive");
    link.addFileArg(bridge.getEmittedBin());
    link.addFileArg(zstd_dec.getEmittedBin());
    link.addArg("-o");
    const linked = link.addOutputFileArg("xnu.linked.wasm");

    const wasm_opt_exe = b.option([]const u8, "wasm-opt", "wasm-opt binary") orelse "wasm-opt";
    const wopt = b.addSystemCommand(&.{
        wasm_opt_exe,               "--enable-bulk-memory",              "--enable-sign-ext",
        "--enable-mutable-globals", "--enable-nontrapping-float-to-int", "--enable-memory64",
        "--fpcast-emu",             "--pass-arg=max-func-params@20",
    });
    wopt.addFileArg(linked);
    wopt.addArg("-o");
    const final = wopt.addOutputFileArg("xnu.wasm");

    return .{
        .wasm = final,
        .gen_step = &gen_run.step,
        .tool_exe = tool,
    };
}

pub fn addSymbolsStep(b: *std.Build, opts: Options, curated: Curated, tool: *Compile) *std.Build.Step {
    const p = Paths{ .opts = opts, .b = b };
    const run = b.addRunArtifact(tool);
    run.addArgs(&.{ "symbols", "--nm", "llvm-nm", "--obj" });
    run.addFileArg(curated.obj64);
    run.addArgs(&.{ "--out", p.repo("kernel/arch/wasm/shim/xnu_wasm_symbols.txt") });
    return &run.step;
}

fn detectOptions(b: *std.Build) Options {
    if (exists(b, "vendor/src/xnu/config/MASTER")) {
        return .{ .repo_prefix = "", .xnu_prefix = "vendor/src/xnu" };
    }
    if (exists(b, "config/MASTER")) {
        return .{ .repo_prefix = "../../..", .xnu_prefix = "." };
    }
    return .{};
}

/// Standalone build (run inside vendor/src/xnu or with --build-file).
pub fn build(b: *std.Build) void {
    const opts = detectOptions(b);
    const full = addFull(b, opts);
    const install_xnu = b.addInstallFile(full.wasm, "bin/xnu.wasm");
    b.getInstallStep().dependOn(&install_xnu.step);
    const xnu_step = b.step("xnu", "Build full XNU wasm kernel");
    xnu_step.dependOn(&install_xnu.step);
    const gen_step = b.step("xnu-gen", "Generate XNU MIG/IIG/syscall sources");
    gen_step.dependOn(full.gen_step);
    const curated = addCurated(b, opts);
    _ = curated;
}
