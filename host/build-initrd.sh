#!/usr/bin/env bash
# SPDX-License-Identifier: APSL-2.0
# Copyright (C) 2026 xnu-wasm contributors
# Pack the guest root filesystem into vendor/build/rootfs.cpio.zst
# (zstd-compressed newc cpio), which real XNU's kwramfs mounts as the root
# filesystem.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/vendor/build/rootfs.cpio.zst}"
case "$OUT" in
    /*) ;;
    *) OUT="$PWD/$OUT" ;;
esac
cd "$ROOT"
exec zig build initrd -Dinitrd-out="$OUT"
