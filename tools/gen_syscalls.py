#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 xnu-wasm contributors
"""Generate kernel/xnu_syscalls.zig from XNU's bsd/kern/syscalls.master."""

import re
import sys
from pathlib import Path

master = Path(
    sys.argv[1] if len(sys.argv) > 1 else "vendor/src/xnu/bsd/kern/syscalls.master"
)
out = Path(sys.argv[2] if len(sys.argv) > 2 else "src/xnu_syscalls.zig")
pat = re.compile(r"^(\d+)\s+AUE_\w+\s+ALL\s+\{\s*[^;{]*?\b([A-Za-z_]\w*)\s*\(")

seen = {}
for line in master.read_text().splitlines():
    m = pat.match(line)
    if m:
        num, name = int(m.group(1)), m.group(2)
        # Mach traps occupy 0..-100 (encoded as large numbers in syscalls.master);
        # ignore duplicates and keep the BSD syscall name.
        seen.setdefault(name, num)

lines = [
    "// SPDX-License-Identifier: GPL-2.0-or-later",
    "// Copyright (C) 2026 xnu-wasm contributors",
    "// Generated from vendor/src/xnu/bsd/kern/syscalls.master by tools/gen_syscalls.py.",
    "pub const SYS = struct {",
]
for name in sorted(seen):
    lines.append(f"    pub const {name}: u32 = {seen[name]};")
lines.append("};")
lines.append("")
out.write_text("\n".join(lines))
print(f"wrote {len(seen)} syscall numbers to {out}")
