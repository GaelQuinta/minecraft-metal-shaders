#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../../.."
OUT="${1:-$(mktemp -d "${TMPDIR:-/tmp}/mcopt-gipixel.XXXXXX")}"
mkdir -p "$OUT"
build() {
    clang -fno-objc-arc -mmacosx-version-min=15.0 -O2 \
        -framework Foundation -framework Metal -weak_framework MetalFX "$HERE/$1.m" -o "$OUT/$1"
}
build check
"$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" "${GI_WIDTH:-320}" "${GI_FILTER:-denoise}" "${GI_DIVISOR:-2}"
if [ -z "${GI_TIMING_ONLY:-}" ]; then
    GI_REUSE_EDITS=1 GI_TIMING_ONLY=1 GI_HEIGHT=96 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 144 raw 1
    build exterior
    "$OUT/exterior" "$ROOT/metal/src/main/resources/mcopt/shade"
    build conductor
    "$OUT/conductor" "$ROOT/metal/src/main/resources/mcopt/shade"
    build geometry
    "$OUT/geometry" "$ROOT/metal/src/main/resources/mcopt/shade"
    build entities
    "$OUT/entities" "$ROOT/metal/src/main/resources/mcopt/shade"
fi
