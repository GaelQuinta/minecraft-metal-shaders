#!/bin/zsh
# Copyright 2026 mcopt-shade contributors. Apache-2.0. Dev tool, not part of the mod.
# Trace grid and denoiser against quality and cost on real captures (README, "Replaying": grid). For each capture: converged
# references of its last frame at the render size and at the half grid (4096 frames each, kept in <out>), then `replay ...
# grid` for every configuration below, held and under a fake pan of half a degree a frame, then `stages` for each
# configuration, all configurations taking turns, <rounds> times. Tables: gridtable.py <out>/*.log.
#   tools/shade/gipixelcheck/gridscale.sh <replay binary> <out dir> <rounds> <capture dir> [<capture dir> ...]
# GPU work runs through $GI_GPU_RUN when set (a wrapper that waits for a free GPU, taking one argument "--alone" for timing).
# Time the stages on an otherwise idle GPU: other work on it inflates them.
set -u
REPLAY=$1 OUT=$2 ROUNDS=$3
shift 3
SHADERS="$(cd "$(dirname "$0")/../../.." && pwd)/metal/src/main/resources/mcopt/shade"
RUN=(${=GI_GPU_RUN:-})
mkdir -p "$OUT"
configs=(
	"GI_GRID=1/2"
	"GI_GRID=5/12"
	"GI_GRID=3/8"
	"GI_GRID=1/3"
	"GI_GRID=1/4"
	"GI_GRID=1/2 GI_FILTER=metalfx"
	"GI_GRID=1/2 GI_FILTER=metalfx GI_METALFX_ENERGY=0"
	"GI_GRID=1/2 GI_FILTER=metalfx GI_METALFX_UPSCALE=2"
	"GI_GRID=1/2 GI_FILTER=metalfx GI_METALFX_UPSCALE=2 GI_METALFX_ENERGY=0"
	"GI_GRID=5/12 GI_FILTER=metalfx GI_METALFX_UPSCALE=2"
	"GI_GRID=3/8 GI_FILTER=metalfx GI_METALFX_UPSCALE=2"
	"GI_GRID=1/3 GI_FILTER=metalfx GI_METALFX_UPSCALE=2"
	"GI_GRID=1/2 GI_FILTER=metalfx GI_METALFX_UPSCALE=1"
	"GI_GRID=1/3 GI_FILTER=metalfx GI_METALFX_UPSCALE=1"
)
for capture in "$@"; do
	name=${capture:t}
	for grid in 1/1 1/2; do
		tag=$([ $grid = 1/1 ] && echo full || echo half)
		ls "$OUT/$tag/$name"-f*-n4096-composed.pfm > /dev/null 2>&1 ||
			$RUN env GI_GRID=$grid GI_REFERENCE_SAMPLES=4096 GI_REFERENCE_OUT="$OUT/$tag" "$REPLAY" "$SHADERS" "$capture" reference |
			grep REFERENCE >> "$OUT/references.log"
	done
	references="$(ls "$OUT/full/$name"-f*-n4096-composed.pfm),$(ls "$OUT/half/$name"-f*-n4096-composed.pfm)"
	for pan in 0 0.5; do
		for cfg in $configs; do
			motion=()
			[ $pan = 0 ] || motion=(GI_FAKE_PAN=$pan)
			$RUN env ${=cfg} $motion GI_GRID_REFERENCE="$references" "$REPLAY" "$SHADERS" "$capture" grid |
				grep -E '^GRID|FAIL' >> "$OUT/grid-$name.log"
		done
	done
done
for round in $(seq 1 "$ROUNDS"); do
	for capture in "$@"; do
		for cfg in $configs; do
			case "$cfg" in *ENERGY=0*) continue ;; esac
			alone=()
			[ -n "$RUN" ] && alone=(--alone)
			line=$($RUN $alone env ${=cfg} GI_FRAMES=80 GI_WARMUP=16 "$REPLAY" "$SHADERS" "$capture" stages | grep STAGE_MEDIANS)
			echo "TIMING round=$round capture=${capture:t} cfg=[$cfg] others=[] ${line#*:}" >> "$OUT/timing.log"
		done
	done
done
