// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Single wasm64 module: real XNU C objects + clean-room AArch64 interpreter
//! + wasm kernel glue. The host calls xnu_init, xnu_load_guest, xnu_run.

pub const kernel = @import("kernel.zig");
pub const cpu = @import("cpu.zig");
pub const mmu = @import("mmu.zig");

comptime {
    _ = kernel;
    _ = @import("xnu_glue.zig");
}

pub const panic = std.debug.no_panic;
const std = @import("std");
