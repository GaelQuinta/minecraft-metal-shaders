#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
# Probe lighting bench (issue #200): what would a grid of light probes cost on a Mac without hardware ray tracing, and how
# close must the probes be? Nothing of the mod runs here and nothing here is in the mod: probebench.metal walks rays through
# a bitmap of blocks laid out as mcopt.metal.shade.light.Occupancy lays out its own (one bit a block, 128^3 blocks), on
# blocks probebench.m makes up (hills over caves; a room on flat ground). It prints
#   OK lines:   the GPU's walk finds the cells and the light a plain C walk finds; a closed room gets no light; open ground
#               gets the sky's;
#   GPU lines:  ms for about 250,000, 500,000 and 1,000,000 probe rays that go 16, 32 or 64 blocks, alone, with the hit
#               block's colour, and with a second walk toward the sun; the fold of the rays into the probes; and the short
#               walks a surface needs to know which of its probes it sees;
#   LEAK lines: the light a room's inner faces read from probes 4, 2 and 1 blocks apart against what reaches them, for four
#               ways of choosing the probes: all 8 around, those not inside a block, those weighted by how they face the
#               surface, those the surface sees (a walk to each).
# A pass (last line "probebench: ALL OK") proves the three OK lines only. The timings are this Mac's GPU with nothing else
# on it: close the game first. They say nothing about the cost of keeping the bitmap and the colours up to date on the CPU,
# nor about a real world's blocks: the "cells a ray" column is what to scale by.
# No build needed. Usage: tools/shade/probebench/run.sh [rounds]   (timing rounds, default 15, medians are printed)
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/mcopt-probebench.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
clang -fobjc-arc -O2 -framework Foundation -framework Metal "$HERE/probebench.m" -o "$OUT/probebench"
"$OUT/probebench" "$HERE/probebench.metal" "$@"
