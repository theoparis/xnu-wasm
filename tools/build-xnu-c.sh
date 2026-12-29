#!/usr/bin/env bash
# SPDX-License-Identifier: APSL-2.0
# Copyright (C) 2026 xnu-wasm contributors
#
# Compile a curated set of real XNU C sources to wasm64-unknown-unknown objects
# using the arch/wasm shim headers, then merge them into vendor/build/xnu-c.o.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
X="$ROOT/vendor/src/xnu"
SHIM="$ROOT/kernel/arch/wasm/shim"
OUT="$ROOT/vendor/build"
OBJDIR="$OUT/xnu-c-obj"
SYMBOLS="$SHIM/xnu_wasm_symbols.txt"

CC="${CC:-clang}"
LD="${LD:-lld}"
NM="${NM:-llvm-nm}"

# XNU arm64 headers use <machine/...>, <pexpert/arm64/...>, <san/...> etc.;
# the shim directory must come first so it overrides arm64 inline-asm headers.
DEFS=(
  -DAPPLE -DKERNEL -DKERNEL_PRIVATE -DXNU_KERNEL_PRIVATE -DPRIVATE
  -D__MACHO__=1 -D__arm64__=1 -D__ARM64_ARCH_8__ -D__arm64e__=0
  -DARM64_BOARD_CONFIG_VMAPPLE=1 -DSOC_IS_VIRTUALIZED=1
  -D__APPLE_API_PRIVATE -DXNU_PLATFORM_iPHONEOS -DXNU_WASM=1
)
INCLUDES=(
  -I"$SHIM" -I"$X" -I"$X/EXTERNAL_HEADERS" -I"$X/osfmk" -I"$X/bsd"
  -I"$X/iokit" -I"$X/libkern" -I"$X/osfmk/machine" -I"$X/pexpert"
  -I"$X/config" -I"$X/san/coverage"
)
COMMON_FLAGS=(
  -std=gnu11 -ffreestanding -fblocks -O2
  -Wno-visibility -Wno-invalid-noreturn
  -include "$SHIM/xnu_wasm_prelude.h"
  "${DEFS[@]}" "${INCLUDES[@]}"
)

# Portable XNU C sources that need no target-specific assembly.
SOURCES=(
  libkern/OSKextVersion.c
  libkern/mkext.c
  libkern/stack_protector.c
  bsd/libkern/bcd.c
  bsd/libkern/crc32.c
  bsd/libkern/memchr.c
  bsd/libkern/random.c
  bsd/libkern/scanc.c
  bsd/libkern/strsep.c
  bsd/libkern/url_encode.c
  osfmk/kern/build_config.c
  osfmk/kern/compact_id.c
  osfmk/kern/counter_common.c
  osfmk/kern/ext_paniclog.c
  osfmk/kern/kpc_common.c
  osfmk/kern/memset_s.c
  osfmk/kern/mpsc_ring.c
  osfmk/kern/remote_time.c
  osfmk/kern/sched_common.c
  osfmk/kern/timer.c
  bsd/kern/hvg_sysctl.c
  bsd/kern/kern_clock.c
  bsd/kern/kern_cpc.c
  bsd/kern/kern_ecc.c
  bsd/kern/kern_malloc.c
  bsd/kern/kern_persona.c
  bsd/kern/kern_physio.c
  bsd/kern/kern_priv.c
  bsd/kern/lockdown_mode.c
  bsd/kern/mach_fat.c
  bsd/kern/policy_check.c
  bsd/kern/qsort.c
  bsd/kern/subr_log_stream.c
  bsd/kern/sysv_ipc.c
  bsd/kern/tty_conf.c
  bsd/kern/tty_subr.c
  osfmk/vm/lz4.c
)

rm -rf "$OBJDIR"
mkdir -p "$OBJDIR"

echo "Compiling ${#SOURCES[@]} XNU C sources to wasm64 and wasm32:"
for target in wasm64 wasm32; do
  objects=()
  extra=()
  if [ "$target" = wasm32 ]; then
    # XNU arm64 kernel code assumes LP64 (e.g. VM_KERNEL_POINTER_SIGNIFICANT_BITS).
    extra=(-D__LP64__=1 -D__AARCH64_STP__=1)
  fi
  for src in "${SOURCES[@]}"; do
    obj="$OBJDIR/${target}_$(echo "$src" | tr / _).o"
    "$CC" --target="${target}-unknown-unknown" "${COMMON_FLAGS[@]}" "${extra[@]}" -c "$X/$src" -o "$obj"
    objects+=("$obj")
    echo "  $src ($target)"
  done
  if [ "$target" = wasm64 ]; then
    "$LD" -flavor wasm -r -mwasm64 -o "$OUT/xnu-c.o" "${objects[@]}"
  else
    "$LD" -flavor wasm -r -mwasm32 -o "$OUT/xnu-c32.o" "${objects[@]}"
  fi
done

echo "Undefined symbols ($NM -u $OUT/xnu-c.o):"
"$NM" -u "$OUT/xnu-c.o" | awk '{print $NF}' | sort -u
echo "Kernel symbols required ($SYMBOLS):"
{
  echo "# SPDX-License-Identifier: APSL-2.0"
  echo "# Copyright (C) 2026 xnu-wasm contributors"
  echo "# Undefined kernel symbols required by vendor/build/xnu-c.o (one per line)."
  "$NM" -u "$OUT/xnu-c.o" | awk '{print $NF}' \
    | grep -Ev '^(__dso_handle|__indirect_function_table|__stack_pointer|__data_end|__heap_base)$' \
    | sort -u
} | tee "$SYMBOLS"

echo "Wrote $OUT/xnu-c.o and $SYMBOLS"
