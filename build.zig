// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
const std = @import("std");
const xnu = @import("vendor/src/xnu/build.zig");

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

    // ---- guest initrd (zstd-compressed newc cpio packed by the native build tool) --
    const initrd_stage = b.graph.environ_map.get("XNU_ROOTFS_STAGE") orelse "/tmp/xnu-rootfs";
    const initrd_out = b.option([]const u8, "initrd-out", "Path for the generated zstd-compressed initrd cpio") orelse "vendor/build/rootfs.cpio.zst";
    const initrd_run = b.addRunArtifact(xnu_full.tool_exe);
    initrd_run.addArgs(&.{ "initrd", "--stage", initrd_stage, "--out", initrd_out });
    initrd_run.addArgs(&.{
        "--test-launchd", b.graph.environ_map.get("XNU_TEST_LAUNCHD") orelse "",
        "--dsc-dir",      b.graph.environ_map.get("XNU_DSC_DIR") orelse "",
        "--dyld",         b.graph.environ_map.get("XNU_DYLD_BIN") orelse "",
    });
    b.step("initrd", "Pack the guest root filesystem into a zstd-compressed newc cpio initrd").dependOn(&initrd_run.step);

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
    const dsc_in = b.option([]const u8, "dsc-in", "Directory with minimal-export .dylib files and page blobs") orelse "";
    if (dsc_in.len > 0) dsc_run.addArgs(&.{ "--in", dsc_in });
    const dsc_out = b.option([]const u8, "dsc-out", "Output path for dyld_shared_cache_arm64e") orelse "";
    if (dsc_out.len > 0) dsc_run.addArgs(&.{ "--out", dsc_out });
    b.step("dsc", "Build a monolithic dyld shared cache from minimal-export dylibs").dependOn(&dsc_run.step);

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
}
