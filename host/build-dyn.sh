#!/usr/bin/env bash
# SPDX-License-Identifier: APSL-2.0
# Build host/guest/dyn_test.c as a static aarch64 Mach-O for testing real
# libSystem code under the wasm XNU kernel.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/vendor/build/dyn_test.macho}"
SRC="${XNU_GUEST_BLD:-$ROOT/vendor/build/guest}"
ZIG="${ZIG_EXE:-zig}"
mkdir -p "$SRC" "$(dirname "$OUT")"
"$ZIG" cc -target aarch64-macos -O2 -ffreestanding -fno-builtin -fno-common \
    -Wno-implicit-function-declaration -Wno-unused-value -Wno-empty-body \
    -I"$ROOT/host/guest" -c "$ROOT/host/guest/dyn_test.c" -o "$SRC/dyn_test.o"
ld64.lld -arch arm64 -platform_version macos 15.0 15.0 -static -e _start \
    -o "$OUT" "$SRC/crt1.o" "$SRC/dyn_test.o" "$SRC/libsystem.o"
file "$OUT"
