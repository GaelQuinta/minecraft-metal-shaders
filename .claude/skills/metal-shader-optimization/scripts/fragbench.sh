#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
# GPU time of full-screen test fragments (every pixel pays, 3024x1964, 200 frames back to back) outside the game.
# Usage: sh fragbench.sh <tests.metal> <fragment name>...
#   tests.metal: fragments with the dimstime signature, e.g.
#     fragment half4 t_x(ShadeFsOut in [[stage_in]], constant ShadeFrame &f [[buffer(16)]],
#                        constant ShadeLook &L [[buffer(17)]], texture2d<half> mw [[texture(0)]]) { ... }
#   (tools/shade/dimstime/dimstime.metal is a working example). Always include a t_empty baseline and subtract it: one
#   that returns in.uv, not a constant, since identical frames can be short-circuited (see fragbench.m).
# Prelude: the newest validate.sh dump (variants/aurora_pass.metal = prelude + shade_post + aurora.metal), so run
# tools/shade/validate.sh after editing the .metal sources. When several worktrees validate, name the dump:
# FRAGBENCH_DUMP=<the directory validate.sh printed>. Buffers: ShadeLook night.z (aurora) = 1, the real noise bake;
# other fields are mostly zero: set what your function needs in fragbench.m (byte offsets: ShadeLook.java / ShadeFrame.java).
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
TESTS="$1"; shift
V="${FRAGBENCH_DUMP:-$(ls -dt "${TMPDIR:-/tmp}"/mcopt-shade-validate.* 2>/dev/null | head -1)}"
[ -f "$V/variants/aurora_pass.metal" ] || { echo "no validate.sh dump: run tools/shade/validate.sh first"; exit 1; }
echo "prelude: $V/variants/aurora_pass.metal"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/fragbench.XXXXXX")"
cat "$V/variants/aurora_pass.metal" "$TESTS" > "$OUT/lib.metal"
clang -fobjc-arc -O1 -framework Foundation -framework Metal "$HERE/fragbench.m" -o "$OUT/fragbench"
"$OUT/fragbench" "$OUT/lib.metal" "$@"
