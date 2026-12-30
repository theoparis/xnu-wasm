#!/usr/bin/env bash
# SPDX-License-Identifier: APSL-2.0
# Copyright (C) 2026 xnu-wasm contributors
#
# Build a static aarch64 Mach-O zsh linked against ncurses, using zig cc
# (zero external SDK or toolchain).
#
#   zig build guest               builds zsh + ncurses into vendor/build/zsh.macho
#   host/build-zsh.sh             same, standalone (uses zig-pkg sources if present)
#
# Inputs provided by `zig build guest`:
#   ZSH_SRC      - zsh-5.9.3 source tree (from build.zig.zon dependency)
#   NCURSES_SRC  - ncurses-6.5 source tree (from build.zig.zon dependency)
#   ZIG_EXE      - zinc compiler (zig cc)
#
# Output: vendor/build/zsh.macho (static arm64 Mach-O executable,
#         linked with host/guest/libsystem.c as its libSystem).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${XNU_GUEST_BLD:-$ROOT/vendor/build/guest}"
OUT="${XNU_GUEST_OUT:-$ROOT/vendor/build}"
JOBS="${JOBS:-$(nproc)}"

ZIG="${ZIG_EXE:-zig}"
TARGET="aarch64-macos"
PREFIX="$SRC/prefix"
PREFIX_NC="$SRC/prefix-ncurses"
CC="$ZIG cc -target $TARGET"
AR="$ZIG ar"
RANLIB="$ZIG ranlib"

mkdir -p "$SRC" "$OUT"

# Resolve source trees: prefer the ones passed by `zig build guest`, then
# the zig-pkg cache, then fetch into $SRC as a last resort.
find_src() {
    local envvar=$1 name=$2 url=$3 sha=$4 file=$5
    local val="${!envvar:-}"
    if [ -n "$val" ] && [ -d "$val" ]; then (cd "$val" && pwd); return; fi
    local cached
    cached="$(ls -d "$ROOT"/zig-pkg/*/"$name" "$ROOT"/zig-pkg/*/"$name"-* 2>/dev/null | head -1 || true)"
    if [ -n "$cached" ] && [ -d "$cached" ]; then (cd "$cached" && pwd); return; fi
    if [ ! -f "$SRC/$file" ] || ! echo "$sha  $SRC/$file" | sha256sum -c - >/dev/null 2>&1; then
        echo "fetching $url" >&2
        curl -sL --max-time 600 -o "$SRC/$file" "$url"
        echo "$sha  $SRC/$file" | sha256sum -c - >&2
    fi
    rm -rf "$SRC/$name"
    tar xf "$SRC/$file" -C "$SRC"
    (cd "$SRC/$name" && pwd)
}
ZSH_TREE="$(find_src ZSH_SRC zsh-5.9.3 https://www.zsh.org/pub/zsh-5.9.3.tar.xz 460a07591097aab196da8befad6941e9495bd8412d1470e2fc3fac6b74d40c26 zsh-5.9.3.tar.xz)"
NC_TREE="$(find_src NCURSES_SRC ncurses-6.5 https://invisible-island.net/archives/ncurses/ncurses-6.5.tar.gz 136d91bc269a9a5785e5f9e980bc76ab57428f604ce3e5a5a90cebc767971cc6 ncurses-6.5.tar.gz)"

# Cross-configuring ncurses/zsh against a minimal libc needs a stub
# sys/ttydev.h with classic baud constants, and a native compiler for
# configure's build-time helpers.
OVERLAY="$SRC/overlay"
mkdir -p "$OVERLAY/sys"
cat > "$OVERLAY/sys/ttydev.h" <<'TTYDEV'
/* Minimal sys/ttydev.h overlay for cross-configuring ncurses. */
#ifndef _SYS_TTYDEV_H_
#define _SYS_TTYDEV_H_
#define B0 0
#define B50 50
#define B75 75
#define B110 110
#define B134 134
#define B150 150
#define B200 200
#define B300 300
#define B600 600
#define B1200 1200
#define B1800 1800
#define B2400 2400
#define B4800 4800
#define B9600 9600
#define B19200 19200
#define B38400 38400
#define EXTA B19200
#define EXTB B38400
#endif
TTYDEV

# Disable auto-vectorization: the clean-room interpreter implements scalar
# instructions plus the AdvSIMD subset used by the build; clang's autovectorized
# NEON (ld1/tbl/ushll...) is out of scope.
OPT_FLAGS="-O2 -fno-common -fno-vectorize -fno-slp-vectorize"

# ---------------------------------------------------------------------------
# 1. ncurses (static, no wide chars; terminfo fallbacks compiled in)
# ---------------------------------------------------------------------------
if [ ! -f "$PREFIX/lib/libncurses.a" ]; then
    BUILD="$SRC/ncurses-build"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    (
        cd "$BUILD"
        BUILD_CC=gcc "$NC_TREE/configure" \
            --host=aarch64-apple-darwin \
            --prefix="$PREFIX" \
            --enable-static --disable-shared \
            --without-cxx --without-cxx-binding --without-ada \
            --without-manpages --without-progs --without-tests \
            --disable-widec --without-pc-files \
            --with-termlib --with-fallbacks=xterm-256color,xterm,dumb \
            CC="$CC" AR="$AR" RANLIB="$RANLIB" \
            CPPFLAGS="-I$OVERLAY" \
            CFLAGS="$OPT_FLAGS"
        make -j"$JOBS"
        make install
    )
fi

# ---------------------------------------------------------------------------
# 2. zsh (static object set, linked against the ncurses above)
# ---------------------------------------------------------------------------
BUILD="$SRC/zsh-build"
rm -rf "$BUILD"
mkdir -p "$BUILD"
(
    cd "$BUILD"
    "$ZSH_TREE/configure" \
        --host=aarch64-apple-darwin \
        --prefix="$PREFIX" \
        --disable-gdbm \
        --disable-dynamic \
        --disable-locale \
        --disable-multibyte \
        --with-term-lib="ncurses tinfo" \
        CC="$CC" AR="$AR" RANLIB="$RANLIB" \
        CPPFLAGS="-I$PREFIX/include -I$PREFIX/include/ncurses -I$OVERLAY" \
        LDFLAGS="-L$PREFIX/lib" \
        CFLAGS="$OPT_FLAGS" \
        LIBS="-ltinfo"
    make -j"$JOBS"
)

# 3. Build the guest libSystem shim and link the static Mach-O.
"$ZIG" cc -target "$TARGET" $OPT_FLAGS \
    -ffreestanding -fno-builtin \
    -Wno-implicit-function-declaration -Wno-unused-value -Wno-empty-body \
    -c "$ROOT/host/guest/libsystem.c" -o "$SRC/libsystem.o"

LD64_LLD="${LD64_LLD:-ld64.lld}"
(
    cd "$BUILD/Src"
    "$LD64_LLD" -arch arm64 -platform_version macos 15.0 15.0 -static \
        -e _main -o "$OUT/zsh.macho" \
        main.o \
        $(tr '\n' ' ' < stamp-modobjs | tr -s ' ') \
        "$SRC/libsystem.o" \
        "$PREFIX/lib/libncurses.a" "$PREFIX/lib/libtinfo.a"
)

file "$OUT/zsh.macho"
