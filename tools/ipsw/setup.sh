#!/usr/bin/env bash
# SPDX-License-Identifier: APSL-2.0
# Install and build the ranged dyld-shared-cache helper inside a checkout of
# github.com/blacktop/ipsw, using HTTP Range requests only.
#
#   tools/ipsw/setup.sh [output]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IPSW_DIR="$(cd "${IPSW_DIR:-$ROOT/../ipsw}" && pwd)"
OUT="${1:-$ROOT/vendor/build/xnu-dsc-helper}"
HERE="$(cd "$(dirname "$0")" && pwd)"
PATCH="$HERE/0001-dyld-NewFileWithMembers.patch"
HELPER="$HERE/xnu-dsc-helper/main.go"

if ! git -C "$IPSW_DIR" apply --reverse --check "$PATCH" >/dev/null 2>&1; then
    git -C "$IPSW_DIR" apply "$PATCH"
fi

mkdir -p "$IPSW_DIR/cmd/xnu-dsc-helper" "$(dirname "$OUT")"
cp "$HELPER" "$IPSW_DIR/cmd/xnu-dsc-helper/main.go"
(cd "$IPSW_DIR" && go build -o "$OUT" ./cmd/xnu-dsc-helper)
echo "$OUT"
