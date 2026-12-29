// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
const std = @import("std");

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

    const xnu_c_present = if (std.Io.Dir.cwd().access(b.graph.io, "vendor/build/xnu-c.o", .{})) |_| true else |_| false;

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
        // Real XNU C objects (built by tools/build-xnu-c.sh) are linked into
        // the primary wasm64 module (the browser target). The wasm32 fallback
        // is pure Zig for engines without memory64.
        if (xnu_c_present and variant[2]) {
            wasm_exe.root_module.addObjectFile(b.path("vendor/build/xnu-c.o"));
        }
        b.installArtifact(wasm_exe);
        b.getInstallStep().dependOn(&b.addInstallBinFile(wasm_exe.getEmittedBin(), b.fmt("{s}.wasm", .{variant[0]})).step);
    }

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
