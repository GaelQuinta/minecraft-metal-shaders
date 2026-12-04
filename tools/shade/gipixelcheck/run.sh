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
    # Background preparation hands over the pipelines that the first traced frame uses,
    # and a non-finite path sample stores no light.
    GI_PREPARE_ONLY=1 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade"
    for divisor in 4 3 2.5 2 1; do
        GI_RAILS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute "$divisor"
    done
    for first in 16382 65534; do
        GI_RAILS_ONLY=1 GI_RAIL_FIRST="$first" GI_RAIL_CLOSE=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute 4
    done
    GI_RAIL_SEAMS=1 GI_RAILS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 denoise 4
    GI_ALTERNATE_MODEL_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 2
    GI_STEADY_LIGHT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 2
    GI_TEXTURE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=96 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 160 compute 2
    GI_FRAME_EDGE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=96 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 160 compute 2
    GI_CUT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 1
    GI_REUSE_EDITS=1 GI_TIMING_ONLY=1 GI_HEIGHT=96 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 144 raw 1
    for divisor in 4 3 2.5 2 1; do
        GI_ACTOR_COVERAGE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 100 compute "$divisor"
    done
    build exterior
    "$OUT/exterior" "$ROOT/metal/src/main/resources/mcopt/shade"
    build conductor
    "$OUT/conductor" "$ROOT/metal/src/main/resources/mcopt/shade"
    build geometry
    "$OUT/geometry" "$ROOT/metal/src/main/resources/mcopt/shade"
    build entities
    "$OUT/entities" "$ROOT/metal/src/main/resources/mcopt/shade"
fi
