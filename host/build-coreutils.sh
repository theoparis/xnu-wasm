#!/usr/bin/env bash
# SPDX-License-Identifier: APSL-2.0
# Copyright (C) 2026 xnu-wasm contributors
#
# Build GNU coreutils as a dynamic aarch64-ios single-binary multicall Mach-O
# linking against /usr/lib/libSystem.B.dylib via zig cc + ld64.lld.
#
#   zig build coreutils
#   host/build-coreutils.sh
#
# Output: vendor/build/coreutils-bin/{coreutils,<symlinks>}
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${COREUTILS_VERSION:-9.13}"
SRC_DIR="${XNU_GUEST_SRC:-$ROOT/vendor/build/src}"
BLD_ROOT="${XNU_GUEST_BLD:-$ROOT/vendor/build/guest}"
OUT_DIR="${XNU_COREUTILS_DIR:-$ROOT/vendor/build/coreutils-bin}"
JOBS="${JOBS:-$(nproc)}"

ZIG="${ZIG_EXE:-zig}"
ZIG_LIB="$(dirname "$(command -v "$ZIG")")/lib/libc"
DARWIN_INC="${DARWIN_INC:-$ZIG_LIB/include/any-darwin-any}"
DARWIN_TBD="${DARWIN_TBD:-$ZIG_LIB/darwin/libSystem.tbd}"
if [ ! -d "$DARWIN_INC" ] || [ ! -f "$DARWIN_TBD" ]; then
    ZIG_ENV_LIB="$("$ZIG" env | python3 -c 'import json,sys; print(json.load(sys.stdin)["lib_dir"])' 2>/dev/null || true)"
    DARWIN_INC="${ZIG_ENV_LIB}/libc/include/any-darwin-any"
    DARWIN_TBD="${ZIG_ENV_LIB}/libc/darwin/libSystem.tbd"
fi

SDK_DIR="$BLD_ROOT/ios-sdk"
mkdir -p "$SRC_DIR" "$BLD_ROOT" "$SDK_DIR"

# Locate or fetch coreutils source tree.
TREE="${COREUTILS_SRC:-$SRC_DIR/coreutils-$VERSION}"
if [ ! -f "$TREE/configure" ]; then
    TARBALL="$SRC_DIR/coreutils-$VERSION.tar.xz"
    if [ ! -f "$TARBALL" ]; then
        URL="https://ftp.gnu.org/gnu/coreutils/coreutils-$VERSION.tar.xz"
        echo "fetching $URL" >&2
        curl -fsSL -o "$TARBALL" "$URL"
    fi
    rm -rf "$TREE"
    tar xf "$TARBALL" -C "$SRC_DIR"
fi

# Generate iOS-compatible libSystem.tbd from Zig's bundled Darwin stub.
sed 's/arm64e-macos/arm64e-macos, arm64-ios/g' "$DARWIN_TBD" > "$SDK_DIR/libSystem.tbd"

# Compiler wrapper: compile with zig cc targeting aarch64-ios.15.0 using
# Darwin headers (or IOS_SDK if supplied), link with ld64.lld against libSystem.tbd.
if [ -n "${IOS_SDK:-}" ] && [ -d "$IOS_SDK/usr/include" ]; then
    INC_ARGS=(-isystem "$IOS_SDK/usr/include")
else
    INC_ARGS=(-isystem "$DARWIN_INC")
fi

cat > "$SDK_DIR/zig-ios-cc" << WRAP
#!/usr/bin/env bash
set -euo pipefail
SDK_DIR="\$(cd "\$(dirname "\$0")" && pwd)"
ZIG="${ZIG}"
INC_ARGS=(${INC_ARGS[*]@Q})
mode="link"
for arg in "\$@"; do
    case "\$arg" in
        -c|-S|-E|-M|-MM) mode="compile"; break ;;
    esac
done
if [ "\$mode" = "compile" ]; then
    exec "\$ZIG" cc -target aarch64-ios.15.0 "\${INC_ARGS[@]}" -fno-vectorize -fno-slp-vectorize "\$@"
fi
tmpdir="\$(mktemp -d "\$SDK_DIR/tmp.XXXXXX")"
trap 'rm -rf "\$tmpdir"' EXIT
out="a.out"
cflags=()
objs=()
lflags=()
idx=0
args=("\$@")
i=0
while [ \$i -lt \${#args[@]} ]; do
    a="\${args[\$i]}"
    case "\$a" in
        -o) out="\${args[\$((i+1))]}"; i=\$((i+2)); continue ;;
        -o*) out="\${a#-o}"; i=\$((i+1)); continue ;;
        -I|-isystem|-include|-D|-U|-x) cflags+=("\$a" "\${args[\$((i+1))]}"); i=\$((i+2)); continue ;;
        -I*|-isystem*|-D*|-U*|-O*|-g*|-W*|-w|-f*|-std=*|-pedantic*|-pipe|-m*) cflags+=("\$a"); i=\$((i+1)); continue ;;
        -L|-l|-e|-rpath|-install_name|-framework) lflags+=("\$a" "\${args[\$((i+1))]}"); i=\$((i+2)); continue ;;
        -L*|-l*|-Wl,*)
            if [[ "\$a" == -Wl,* ]]; then
                IFS=',' read -ra wl <<< "\${a#-Wl,}"
                lflags+=("\${wl[@]}")
            else
                lflags+=("\$a")
            fi
            i=\$((i+1)); continue ;;
        -dynamiclib|-bundle|-static|-s|-S)
            [ "\$a" = "-dynamiclib" ] && lflags+=("-dylib")
            i=\$((i+1)); continue ;;
        *.c|*.S|*.s)
            obj="\$tmpdir/obj\$idx.o"; idx=\$((idx+1))
            "\$ZIG" cc -target aarch64-ios.15.0 "\${INC_ARGS[@]}" -fno-vectorize -fno-slp-vectorize "\${cflags[@]}" -c "\$a" -o "\$obj"
            objs+=("\$obj")
            i=\$((i+1)); continue ;;
        *)
            objs+=("\$a")
            i=\$((i+1)); continue ;;
    esac
done
if [ \${#objs[@]} -eq 0 ]; then
    exec "\$ZIG" cc -target aarch64-ios.15.0 "\$@"
fi
exec ld64.lld -arch arm64 -platform_version ios 15.0 27.2 -o "\$out" "\${objs[@]}" "\${lflags[@]}" -L"\$SDK_DIR" -lSystem
WRAP
chmod +x "$SDK_DIR/zig-ios-cc"

BUILD="$BLD_ROOT/coreutils-build"
DEST="$BLD_ROOT/coreutils-dest"
rm -rf "$BUILD" "$DEST"
mkdir -p "$BUILD"
(
    cd "$BUILD"
    ac_cv_func_clock_settime=no \
    "$TREE/configure" \
        --host=aarch64-apple-darwin \
        --prefix=/usr \
        --enable-single-binary=symlinks \
        --disable-nls \
        --disable-acl \
        --disable-xattr \
        --disable-libcap \
        --without-selinux \
        --without-openssl \
        --disable-assert \
        CC="$SDK_DIR/zig-ios-cc" \
        AR="$ZIG ar" \
        RANLIB="$ZIG ranlib" \
        CFLAGS="-O2"
    make -j"$JOBS" SUBDIRS=.
    make DESTDIR="$DEST" SUBDIRS=. install-exec
)

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
cp -a "$DEST/usr/bin/." "$OUT_DIR/"
file "$OUT_DIR/coreutils"
echo "installed $(ls -1 "$OUT_DIR" | wc -l) entries into $OUT_DIR"
