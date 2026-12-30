#!/usr/bin/env bash
# SPDX-License-Identifier: APSL-2.0
# Copyright (C) 2026 xnu-wasm contributors
# Build /sbin/launchd (init) and /bin/zsh as static aarch64 Mach-O guests
# linked against host/guest/libsystem.c, and pack them into an initrd cpio.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/vendor/build"
SRC="${XNU_GUEST_BLD:-$ROOT/vendor/build/guest}"
ZIG="${ZIG_EXE:-zig}"
TARGET="aarch64-macos"
mkdir -p "$OUT" "$SRC"
"$ZIG" cc -target "$TARGET" -O2 -ffreestanding -fno-builtin -fno-common \
    -Wno-implicit-function-declaration -Wno-unused-value -Wno-empty-body \
    -c "$ROOT/host/guest/libsystem.c" -o "$SRC/libsystem.o"
"$ZIG" cc -target "$TARGET" -O2 -ffreestanding -fno-builtin -fno-common \
    -Wno-implicit-function-declaration -Wno-unused-value -Wno-empty-body \
    -I"$ROOT/host/guest" -c "$ROOT/host/guest/init.c" -o "$SRC/init.o"
"$ZIG" cc -target "$TARGET" -c "$ROOT/host/guest/crt1.S" -o "$SRC/crt1.o"
ld64.lld -arch arm64 -platform_version macos 15.0 15.0 -static -e _start \
    -o "$OUT/init.macho" "$SRC/crt1.o" "$SRC/init.o" "$SRC/libsystem.o"
file "$OUT/init.macho"
