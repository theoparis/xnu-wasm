#!/usr/bin/env bash
# SPDX-License-Identifier: APSL-2.0
# Copyright (C) 2026 xnu-wasm contributors
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p vendor/build
clang --target=arm64-apple-ios -nostdlib -static -O2 \
    -Wl,-e,__start -o vendor/build/hello.macho host/guest/hello.c
file vendor/build/hello.macho
