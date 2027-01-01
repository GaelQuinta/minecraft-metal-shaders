#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
#
# Offline preview of the black hole (mcopt.shade.blackHole; docs/dev/BLACKHOLE.md), no game: runs shade_m2.metal's own
# shadeBlackHole (its hash and black-hole sections, cut out between their markers) on the GPU over a test star field and writes
# PNGs over a stand-in End sky: small and large, a frame turned off the hole (the strong/weak field seam at the edge of the
# traced region), and a later clock (the disk's streaks orbit). With "time", the kernel's GPU ms at 3024x1964 with the hole in the middle of the view.
# What it proves: the shader compiles on its own and draws the shadow, the lensed disk, the Einstein ring and no seam. What
# not: the game's End sky and exposure (stand-ins here), or the sky pass's cost in the game.
#   tools/shade/blackhole/run.sh [png|time]   -> $OUT/*.png
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
M2="$HERE/../../../metal/src/main/resources/mcopt/shade/shade_m2.metal"
OUT="${BH_OUT:-${TMPDIR:-/tmp}/mcopt-blackhole-preview}"
mkdir -p "$OUT"
SRC="$OUT/preview_full.metal"
{
	printf '#include <metal_stdlib>\nusing namespace metal;\n'
	sed -n '/^static inline uint shadeHash(uint x)/,/^}/p' "$M2"
	grep '^static inline float shadeHash01(' "$M2"
	sed -n '/^static inline uint shadeHash3(/,/^}/p' "$M2"
	sed -n '/^\/\/ ---- (black hole)/,/^\/\/ ---- end black hole/p' "$M2"
	cat "$HERE/preview.metal"
} > "$SRC"
grep -q 'shadeBlackHole' "$SRC" || { echo "no black hole section in $M2"; exit 1; }
BIN="$OUT/preview"
clang -fobjc-arc -O2 -framework Foundation -framework Metal -framework ImageIO -framework CoreGraphics "$HERE/preview.m" -o "$BIN"
# args: OUT W H shadowR gain time fovDeg exposure aimDeg
if [ "${1:-png}" = time ]; then
	TIME=1 "$BIN" "$SRC" "$OUT/time_small.png" 3024 1964 0.0349 1 0 70 1.5 0
	TIME=1 "$BIN" "$SRC" "$OUT/time_large.png" 3024 1964 0.0698 1 0 70 1.5 0
	exit 0
fi
"$BIN" "$SRC" "$OUT/small.png" 1600 900 0.0349 1 0 40 6 0
"$BIN" "$SRC" "$OUT/large.png" 1600 900 0.0698 1 0 60 6 0
"$BIN" "$SRC" "$OUT/large_later.png" 1600 900 0.0698 1 300 60 6 0
"$BIN" "$SRC" "$OUT/large_offaxis.png" 1600 900 0.0698 1 0 70 6 30
"$BIN" "$SRC" "$OUT/small_wide.png" 1600 900 0.0349 1 0 70 6 0
echo "black hole preview: $OUT"
