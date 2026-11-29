#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../../.."
OUT="${1:-$(mktemp -d "${TMPDIR:-/tmp}/mcopt-gipixel.XXXXXX")}"
mkdir -p "$OUT"
clang -fno-objc-arc -mmacosx-version-min=15.0 -O2 -framework Foundation -framework Metal -framework MetalFX "$HERE/check.m" -o "$OUT/check"
"$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" "${GI_WIDTH:-320}" "${GI_FILTER:-denoise}" "${GI_DIVISOR:-2}"
