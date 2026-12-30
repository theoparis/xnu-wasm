// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
const std = @import("std");
const xnu = @import("vendor/src/xnu/build.zig");

fn pathExists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}

pub fn build(b: *std.Build) void {
    const optimize = b.option(std.lang.Optimize, "optimize", "Optimization mode") orelse .fast;
    const native = b.standardTargetOptions(.{});
    // Primary wasm64 module (browser / V8 hosts) and a 32-bit fallback for
    // engines without memory64.
    const wasm64 = b.resolveTargetQuery(.{
        .cpu_arch = .wasm64,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .sign_ext, .nontrapping_fptoint, .mutable_globals }),
    });
    const wasm32 = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .sign_ext, .nontrapping_fptoint, .mutable_globals }),
    });

    const curated = xnu.addCurated(b, .{});
    const xnu_full = xnu.addFull(b, .{});

    inline for (.{ .{ "xnu-wasm", wasm64, true }, .{ "xnu-wasm32", wasm32, false } }) |variant| {
        const kernel_mod = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = variant[1],
            .optimize = optimize,
            .single_threaded = true,
            .stack_protector = false,
            .strip = optimize != .debug,
        });
        const wasm_exe = b.addExecutable(.{
            .name = variant[0],
            .root_module = kernel_mod,
        });
        wasm_exe.entry = .disabled;
        wasm_exe.rdynamic = true;
        wasm_exe.initial_memory = if (variant[2]) 1536 * 1024 * 1024 else 512 * 1024 * 1024;
        // Real XNU C objects (built by vendor/src/xnu/build.zig) are linked
        // into the primary wasm64 module (the browser target). The wasm32
        // fallback is pure Zig for engines without memory64.
        if (variant[2]) {
            wasm_exe.root_module.addObjectFile(curated.obj64);
        }
        b.installArtifact(wasm_exe);
        b.getInstallStep().dependOn(&b.addInstallBinFile(wasm_exe.getEmittedBin(), b.fmt("{s}.wasm", .{variant[0]})).step);
    }

    // ---- full XNU build (config/gen/compile/link) --------------------------------
    const xnu_install = b.addInstallFile(xnu_full.wasm, "bin/xnu.wasm");
    const xnu_step = b.step("xnu", "Build the full XNU wasm64 kernel");
    xnu_step.dependOn(&xnu_install.step);
    const xnu_gen_step = b.step("xnu-gen", "Generate XNU MIG/IIG/syscall sources");
    xnu_gen_step.dependOn(xnu_full.gen_step);
    const xnu_symbols_step = b.step("xnu-symbols", "Update undefined symbol list for xnu-c.o");
    xnu_symbols_step.dependOn(xnu.addSymbolsStep(b, .{}, curated, xnu_full.tool_exe));
    const xnu_c32_step = b.step("xnu-c32", "Build the wasm32 curated XNU C object");
    xnu_c32_step.dependOn(&b.addInstallFile(curated.obj32, "lib/xnu-c32.o").step);

    // ---- monolithic dyld_shared_cache builder (native host tool) ----
    const dsc_tool = b.addExecutable(.{
        .name = "xnu-dsc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dsc/main.zig"),
            .target = native,
            .optimize = .ReleaseFast,
        }),
    });
    const dsc_run = b.addRunArtifact(dsc_tool);
    const dsc_in = b.option([]const u8, "dsc-in", "Directory with minimal-export .dylib files and page blobs") orelse "vendor/build/dsc";
    const dsc_out = b.option([]const u8, "dsc-out", "Output path for dyld_shared_cache_arm64e") orelse b.fmt("{s}/dyld_shared_cache_arm64e", .{dsc_in});
    dsc_run.addArgs(&.{ "--in", dsc_in, "--out", dsc_out });
    const dsc_step = b.step("dsc", "Build a monolithic dyld shared cache from minimal-export dylibs");
    dsc_step.dependOn(&dsc_run.step);

    // ---- guest initrd (zstd-compressed newc cpio packed by the native build tool) --
    const initrd_stage = b.option([]const u8, "initrd-stage", "Staging directory for initrd packing") orelse
        b.graph.environ_map.get("XNU_ROOTFS_STAGE") orelse "vendor/build/rootfs-stage";
    const initrd_out = b.option([]const u8, "initrd-out", "Path for the generated zstd-compressed initrd cpio") orelse "vendor/build/rootfs.cpio.zst";
    const dsc_cache_default = "vendor/build/dsc/dyld_shared_cache_arm64e";
    const dyld_default = "vendor/build/dyld";
    const zsh_dyn_default = "vendor/build/zsh-dyn.macho";
    const has_dyld_inputs = pathExists(b, "vendor/build/dsc/libSystem.B.dylib") and pathExists(b, dyld_default) and pathExists(b, zsh_dyn_default);
    const has_dyld_artifacts = (pathExists(b, dsc_cache_default) or has_dyld_inputs) and pathExists(b, dyld_default) and pathExists(b, zsh_dyn_default);
    const use_dyld = b.option(bool, "dyld", "Pack the real dyld + dyld_shared_cache + dynamic zsh rootfs (auto-detected when omitted)") orelse has_dyld_artifacts;
    const zstd_level = b.option([]const u8, "zstd-level", "Zstd compression level for initrd (default: 19)");
    const dsc_cache_opt = b.option([]const u8, "dsc-cache", "Path to dyld_shared_cache_arm64e");
    const dsc_dir_opt = b.option([]const u8, "dsc-dir", "Directory of loose dylibs (used when no dsc-cache is set)");
    const dyld_bin_opt = b.option([]const u8, "dyld-bin", "Path to /usr/lib/dyld binary");
    const zsh_bin_opt = b.option([]const u8, "zsh-bin", "Path to /bin/zsh binary");
    const coreutils_dir_default = "vendor/build/coreutils-bin";
    const has_coreutils = pathExists(b, "vendor/build/coreutils-bin/coreutils");
    const use_coreutils = b.option(bool, "coreutils", "Include GNU coreutils in /usr/bin (auto-detected when omitted)") orelse has_coreutils;
    const coreutils_dir_opt = b.option([]const u8, "coreutils-dir", "Directory with coreutils binary and symlinks");
    const test_launchd_opt = b.option([]const u8, "test-launchd", "Override /sbin/launchd (e.g. dyn_test)");

    const dsc_cache = dsc_cache_opt orelse b.graph.environ_map.get("XNU_DSC_CACHE") orelse (if (use_dyld) dsc_cache_default else "");
    const dsc_dir = dsc_dir_opt orelse b.graph.environ_map.get("XNU_DSC_DIR") orelse "";
    const dyld_bin = dyld_bin_opt orelse b.graph.environ_map.get("XNU_DYLD_BIN") orelse (if (use_dyld) dyld_default else "");
    const zsh_bin = zsh_bin_opt orelse b.graph.environ_map.get("XNU_ZSH_BIN") orelse (if (use_dyld) zsh_dyn_default else "vendor/build/zsh.macho");
    const coreutils_dir = coreutils_dir_opt orelse b.graph.environ_map.get("XNU_COREUTILS_DIR") orelse (if (use_coreutils and use_dyld) coreutils_dir_default else "");
    const test_launchd = test_launchd_opt orelse b.graph.environ_map.get("XNU_TEST_LAUNCHD") orelse "";

    const initrd_run = b.addRunArtifact(xnu_full.tool_exe);
    initrd_run.addArgs(&.{
        "initrd",
        "--stage",
        initrd_stage,
        "--out",
        initrd_out,
        "--zsh",
        zsh_bin,
        "--test-launchd",
        test_launchd,
        "--dsc-dir",
        dsc_dir,
        "--dsc-cache",
        dsc_cache,
        "--dyld",
        dyld_bin,
        "--coreutils-dir",
        coreutils_dir,
    });
    if (zstd_level) |lvl| initrd_run.addArgs(&.{ "--zstd-level", lvl });
    if (use_dyld and std.mem.eql(u8, dsc_cache, dsc_cache_default) and !pathExists(b, dsc_cache_default) and has_dyld_inputs) {
        initrd_run.step.dependOn(&dsc_run.step);
    }
    const initrd_step = b.step("initrd", "Pack the guest root filesystem into a zstd-compressed newc cpio initrd");
    initrd_step.dependOn(&initrd_run.step);

    // ---- web demo server & CLI boot ----------------------------------------------
    const bun_exe = b.graph.environ_map.get("BUN") orelse "bun";
    const web_run = b.addSystemCommand(&.{ bun_exe, "host/web/serve.mjs" });
    web_run.setEnvironmentVariable("BUN_JSC_useWasmMemory64", "1");
    b.step("web", "Serve the browser demo (host/web/serve.mjs)").dependOn(&web_run.step);

    const boot_run = b.addSystemCommand(&.{ bun_exe, "tools/boot.mjs" });
    boot_run.setEnvironmentVariable("BUN_JSC_useWasmMemory64", "1");
    b.step("boot", "Boot xnu.wasm with vendor/build/rootfs.cpio.zst under Bun").dependOn(&boot_run.step);

    // ---- native unit tests for the interpreter ----------------------------------
    const unit = b.addTest(.{
        .name = "xnu-unit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = native,
            .optimize = .safe,
        }),
    });
    b.step("test", "Run interpreter and kernel unit tests").dependOn(&b.addRunArtifact(unit).step);

    // ---- zsh + ncurses guest (aarch64 Mach-O, built with zig cc) -----------------
    const zsh_dep = b.dependency("zsh", .{});
    const ncurses_dep = b.dependency("ncurses", .{});
    const zsh_root = zsh_dep.package.root.joinString(b.allocator, "") catch @panic("OOM");
    const ncurses_root = ncurses_dep.package.root.joinString(b.allocator, "") catch @panic("OOM");
    const guest_step = b.step("guest", "Build the zsh + ncurses aarch64 Mach-O guest");
    const zsh_build = b.addSystemCommand(&.{
        "bash", "host/build-zsh.sh",
    });
    zsh_build.setEnvironmentVariable("ZSH_SRC", zsh_root);
    zsh_build.setEnvironmentVariable("NCURSES_SRC", ncurses_root);
    zsh_build.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    guest_step.dependOn(&zsh_build.step);

    // ---- GNU coreutils (dynamic aarch64-ios single-binary, zig cc + ld64.lld) ----
    const coreutils_step = b.step("coreutils", "Build GNU coreutils (dynamic aarch64-ios multicall binary)");
    const coreutils_build = b.addSystemCommand(&.{ "bash", "host/build-coreutils.sh" });
    coreutils_build.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    coreutils_step.dependOn(&coreutils_build.step);
}
