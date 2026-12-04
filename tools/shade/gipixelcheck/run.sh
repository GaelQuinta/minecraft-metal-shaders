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
    # The timing readout's stage stamps leave the image unchanged and fit inside the frame's GPU time.
    for filter in compute denoise; do
        GI_STAGE_TIMES=1 GI_TIMING_ONLY=1 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 "$filter" 2
    done
    for divisor in 4 3 2.5 2 1; do
        GI_RAILS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute "$divisor"
    done
    for first in 16382 65534; do
        GI_RAILS_ONLY=1 GI_RAIL_FIRST="$first" GI_RAIL_CLOSE=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute 4
    done
    GI_RAIL_SEAMS=1 GI_RAILS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 denoise 4
    GI_ALTERNATE_MODEL_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 2
    GI_STEADY_LIGHT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 2
    # Remembered emitters (GI_TRY_LIGHT_MEMORY) return the same light as ordinary sampling:
    # over a long run, in the first frames after a reset, and while slots still change hands.
    GI_MEMORY_MEAN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    GI_MEMORY_MEAN_ONLY=1 GI_MEAN_RESTARTS=1 GI_MEAN_PATHS=1 GI_MEAN_FRAMES=32 GI_MEAN_BATCHES=96 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    GI_MEMORY_MEAN_ONLY=1 GI_MEAN_RESTARTS=1 GI_MEAN_PATHS=8 GI_MEAN_FRAMES=32 GI_MEAN_BATCHES=96 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    # The GI flicker meter equals flashWindow and a CPU replica, reads zero when static, changes nothing.
    GI_FLICKER_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute 2
    # No test switch adds bright specks to a held view: the porch, the flash scenes and random scenes
    # at the game's trace grid, each switch against none over the same seeds.
    GI_SPECKS=1 GI_SPECK_SEEDS=3 GI_SPECK_FRAMES=256 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    # The filter trial (GI_TRY_FILTER) restarts no history of a held view by chance: under the stricter rule it adds no
    # specks to the porch, nor flicker at thin columns, and it still follows moving lights.
    GI_SPECKS=1 GI_SPECK_STRICT=1 GI_SPECK_TRY=32 GI_SPECK_SCENE=porch GI_SPECK_SEEDS=4 GI_SPECK_FRAMES=256 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    GI_ROBUST_ONLY=1 GI_ROBUST_CASES=tl GI_ROBUST_ASSERT=1 GI_TRY=32 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 2
    # The per-texel steady history limit: under a held sky the frames are the same bit for bit with it on and off; while
    # the sky rises, a lamp-lit room keeps its specks and sky-lit texels follow the sky as closely as before.
    GI_STEADY_SKY=1 GI_TIMING_ONLY=1 GI_HEIGHT=400 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 640 compute 2
    # A redstone clock hidden behind a lit wall republishes the scene every few frames without changing its light: the
    # wall keeps its history and stillness, while a visible edit still restarts it.
    GI_HIDDEN_EDITS=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # A window filled with joined fences passes the sky and sun its gaps allow, lone posts more, a solid wall none.
    GI_FENCE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # Remembered bounces (GI_TRY_BOUNCE_REUSE) return the same light, alone and beside the light
    # memory, in every scene and in the same three regimes.
    for mask in 8 9; do
        GI_MEAN_TRY=$mask GI_MEMORY_MEAN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
        GI_MEAN_TRY=$mask GI_MEMORY_MEAN_ONLY=1 GI_MEAN_RESTARTS=1 GI_MEAN_PATHS=1 GI_MEAN_FRAMES=32 GI_MEAN_BATCHES=96 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
        GI_MEAN_TRY=$mask GI_MEMORY_MEAN_ONLY=1 GI_MEAN_RESTARTS=1 GI_MEAN_PATHS=8 GI_MEAN_FRAMES=32 GI_MEAN_BATCHES=96 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
        # With the deep-bounce cache on they stay off (together the two brighten a bounce-lit ceiling).
        GI_MEAN_REUSE=1 GI_MEAN_TRY=$mask GI_MEMORY_MEAN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    done
    # A frame number traced again, or stepped back into an epoch already traced, starts the bounce memory empty.
    GI_MEAN_EPOCH=1 GI_MEMORY_MEAN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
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
    # The shared absorption march returns the inlined march's frames in every scene and ray-pipeline variant.
    build fasttrace
    "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade"
    # Two replays of one published scene give identical frames; two that each build the scene are judged by their
    # statistics, since rebuilt acceleration structures may pick the other of two coincident triangles (README).
    GI_CHECK_TRY= "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "$HERE/captures/models" check
    # that hold no usable capture (no manifest, an unfinished or older capture) are passed over with a SKIP line.
                # The steady history limits: lamp-lit texels keep their histories under a rising sky, the per-texel
                # limit adds no specks over the global one, and a sky stepped once a tick keeps the smooth rise's.
                "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "${capture%/}" steady
fi
